use std::fs::{File, OpenOptions};
use std::io::{Cursor, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use symphonia::core::audio::SampleBuffer;
use symphonia::core::codecs::{CodecParameters, DecoderOptions};
use symphonia::core::formats::{FormatOptions, FormatReader, SeekMode, SeekTo};
use symphonia::core::io::{MediaSourceStream, ReadOnlySource};
use symphonia::core::meta::MetadataOptions;
use symphonia::core::probe::Hint;

use crate::peaks::WaveformPeaks;
use crate::PlaybackError;

#[derive(Debug, Default, Clone, PartialEq)]
pub struct AudioMetadata {
    pub description: Option<String>,
    pub originator: Option<String>,
    pub origination_date: Option<String>,
    pub origination_time: Option<String>,
    pub time_reference: Option<u64>,
}

pub struct DecodedAudio {
    pub interleaved: Vec<f32>,
    pub channels: u16,
    pub sample_rate: u32,
    pub metadata: AudioMetadata,
    /// True total duration of the source, even when only a preview was decoded.
    pub source_duration: Duration,
    /// Where in the source this buffer begins. 0 for a from-the-start preview;
    /// non-zero for an on-demand window decoded by [`decode_window`].
    pub window_start: Duration,
    /// True if only a bounded window of a longer source was decoded.
    pub truncated: bool,
}

const WAVE_FORMAT_OGG_VORBIS: u16 = 0x674f;

/// Files longer than this are decoded as a bounded preview by [`decode_file`]
/// (used for analysis, similarity, waveforms, and audition without an output
/// device) instead of loaded whole. `PREVIEW_WINDOW` is how much of the start
/// is decoded. Playback itself streams through [`StreamSource`] and plays the
/// whole source without this truncation while keeping memory bounded.
const PREVIEW_THRESHOLD: Duration = Duration::from_secs(120);
const PREVIEW_WINDOW: Duration = Duration::from_secs(120);

/// How many header bytes to read for classification + metadata. All chunks
/// before `data` (fmt, ds64, bext, …) live comfortably within this.
pub(crate) const HEADER_PREFIX_MAX: usize = 1 << 20; // 1 MiB

pub fn decode_file(path: &Path) -> Result<DecodedAudio, PlaybackError> {
    decode_inner(path, PREVIEW_THRESHOLD, PREVIEW_WINDOW)
}

fn decode_inner(
    path: &Path,
    threshold: Duration,
    window: Duration,
) -> Result<DecodedAudio, PlaybackError> {
    // Read a bounded header prefix for classification + metadata rather than the
    // whole file — long production-sound files must not be slurped into memory.
    let prefix = read_header_prefix(path, HEADER_PREFIX_MAX)?;
    let metadata = parse_riff_metadata(&prefix);

    // RF64: the >4 GB WAV variant. symphonia only knows `RIFF`, so fix it up.
    if prefix.len() >= 12 && &prefix[0..4] == b"RF64" && &prefix[8..12] == b"WAVE" {
        return decode_rf64(path, &prefix, metadata, threshold, window);
    }

    // Ogg Vorbis in a WAV container: read fully and hand the inner Ogg stream to
    // symphonia. These are small sample files, so the full read is fine.
    if riff_fmt_tag(&prefix) == Some(WAVE_FORMAT_OGG_VORBIS) {
        let raw = std::fs::read(path)
            .map_err(|e| PlaybackError::DecodeError(format!("{path:?}: {e}")))?;
        if let Some(ogg) = extract_ogg_in_wav(&raw) {
            let mss = MediaSourceStream::new(Box::new(Cursor::new(ogg)), Default::default());
            let mut hint = Hint::new();
            hint.with_extension("ogg");
            return decode_from_stream(mss, &hint, metadata, None, threshold, window);
        }
    }

    // Normal path: stream from the file so long files aren't fully buffered.
    let file =
        File::open(path).map_err(|e| PlaybackError::DecodeError(format!("{path:?}: {e}")))?;
    let mss = MediaSourceStream::new(Box::new(file), Default::default());
    let mut hint = Hint::new();
    if let Some(ext) = path.extension().and_then(|e| e.to_str()) {
        hint.with_extension(ext);
    }
    decode_from_stream(mss, &hint, metadata, None, threshold, window)
}

/// Read up to `max` bytes from the start of `path`.
pub(crate) fn read_header_prefix(path: &Path, max: usize) -> Result<Vec<u8>, PlaybackError> {
    let mut file =
        File::open(path).map_err(|e| PlaybackError::DecodeError(format!("{path:?}: {e}")))?;
    let mut buf = vec![0u8; max];
    let mut filled = 0;
    while filled < max {
        match file.read(&mut buf[filled..]) {
            Ok(0) => break,
            Ok(n) => filled += n,
            Err(ref e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(PlaybackError::DecodeError(format!("{path:?}: {e}"))),
        }
    }
    buf.truncate(filled);
    Ok(buf)
}

/// True if `prefix` begins a RIFF/WAVE or RF64/WAVE container.
fn is_wave_prefix(prefix: &[u8]) -> bool {
    prefix.len() >= 12
        && &prefix[8..12] == b"WAVE"
        && (&prefix[0..4] == b"RIFF" || &prefix[0..4] == b"RF64")
}

/// The `fmt ` chunk's format tag, if this is a WAVE/RF64 file.
fn riff_fmt_tag(prefix: &[u8]) -> Option<u16> {
    if !is_wave_prefix(prefix) {
        return None;
    }
    let mut pos = 12;
    while pos + 8 <= prefix.len() {
        let id = &prefix[pos..pos + 4];
        let size = u32::from_le_bytes(prefix[pos + 4..pos + 8].try_into().unwrap()) as usize;
        let body = pos + 8;
        if id == b"fmt " && body + 2 <= prefix.len() {
            return Some(u16::from_le_bytes([prefix[body], prefix[body + 1]]));
        }
        if id == b"data" || size == 0xFFFF_FFFF {
            break;
        }
        let next = body + size + (size & 1);
        if next <= pos || next > prefix.len() {
            break;
        }
        pos = next;
    }
    None
}

/// Walk RIFF/RF64 chunks in `prefix` for a `bext` chunk and parse it.
pub(crate) fn parse_riff_metadata(prefix: &[u8]) -> AudioMetadata {
    if !is_wave_prefix(prefix) {
        return AudioMetadata::default();
    }
    let mut pos = 12;
    while pos + 8 <= prefix.len() {
        let id = &prefix[pos..pos + 4];
        let size = u32::from_le_bytes(prefix[pos + 4..pos + 8].try_into().unwrap()) as usize;
        let body = pos + 8;
        if id == b"bext" {
            let end = (body + size).min(prefix.len());
            return parse_bext(&prefix[body..end]);
        }
        // `data` (and its 0xFFFFFFFF RF64 sentinel) is the audio payload; any
        // metadata worth reading comes before it.
        if id == b"data" || size == 0xFFFF_FFFF {
            break;
        }
        let next = body + size + (size & 1);
        if next <= pos || next > prefix.len() {
            break;
        }
        pos = next;
    }
    AudioMetadata::default()
}

/// Parse a Broadcast Wave `bext` chunk body (fixed little-endian layout).
fn parse_bext(body: &[u8]) -> AudioMetadata {
    let text = |range: std::ops::Range<usize>| -> Option<String> {
        body.get(range).map(read_c_string).filter(|s| !s.is_empty())
    };
    // TimeReference is two 32-bit words (low then high) == a u64 LE at 338..346.
    let time_reference = body
        .get(338..346)
        .map(|b| u64::from_le_bytes(b.try_into().unwrap()));
    AudioMetadata {
        description: text(0..256),
        originator: text(256..288),
        origination_date: text(320..330),
        origination_time: text(330..338),
        time_reference,
    }
}

/// Read a NUL-terminated (or space-padded) fixed field as a trimmed string.
fn read_c_string(bytes: &[u8]) -> String {
    let end = bytes.iter().position(|&b| b == 0).unwrap_or(bytes.len());
    String::from_utf8_lossy(&bytes[..end])
        .trim_end()
        .to_string()
}

/// Minimum size of a BWF `bext` chunk body (the fixed fields; CodingHistory, if
/// any, follows and is preserved as opaque trailing bytes).
const BEXT_MIN_BODY_LEN: usize = 602;

/// Whether [`write_bext_description`] can safely rewrite `path`: plain
/// `RIFF`/`WAVE` only. RF64 (>4 GB) and Ogg-Vorbis-in-WAV are refused — both
/// need format-specific handling this crate doesn't have yet — as is anything
/// that isn't a WAVE container at all. The writer re-checks this itself; this
/// is what the UI polls to grey out Save.
pub(crate) fn can_write_bext(path: &Path) -> bool {
    let Ok(prefix) = read_header_prefix(path, HEADER_PREFIX_MAX) else {
        return false;
    };
    prefix.len() >= 12
        && &prefix[0..4] == b"RIFF" // not RF64
        && &prefix[8..12] == b"WAVE"
        && riff_fmt_tag(&prefix) != Some(WAVE_FORMAT_OGG_VORBIS)
}

/// Where a `bext` chunk goes: replace an existing one in place, or insert a
/// fresh one at a byte offset (right after `fmt `, or wherever the pre-`data`
/// walk stopped if `fmt ` was never found).
enum BextSlot {
    Replace {
        /// Chunk start (the `"bext"` id itself).
        start: usize,
        /// One past the chunk's last byte (body end + pad byte, if any).
        end: usize,
        body_len: usize,
    },
    InsertAt(usize),
}

/// Walk chunks exactly as [`parse_riff_metadata`] does, but return *where*
/// `bext` is (or should go) instead of parsing it. Only look before `data` —
/// metadata never lives after the audio payload.
fn locate_bext(prefix: &[u8]) -> BextSlot {
    let mut pos = 12;
    let mut after_fmt = None;
    while pos + 8 <= prefix.len() {
        let id = &prefix[pos..pos + 4];
        let size = u32::from_le_bytes(prefix[pos + 4..pos + 8].try_into().unwrap()) as usize;
        let body = pos + 8;
        let next = body + size + (size & 1);
        if id == b"bext" {
            return BextSlot::Replace {
                start: pos,
                end: next.min(prefix.len()).max(body),
                body_len: size,
            };
        }
        if id == b"data" || size == 0xFFFF_FFFF {
            break;
        }
        if id == b"fmt " {
            after_fmt = Some(next);
        }
        if next <= pos || next > prefix.len() {
            break;
        }
        pos = next;
    }
    BextSlot::InsertAt(after_fmt.unwrap_or(pos))
}

/// Byte length of a BWF `bext` Description field (fixed by the format's
/// layout — bytes 0..256, minus the terminator). Shared by the writer (which
/// truncates to it) and [`metadata::WaveBackend::max_len`](crate::metadata)
/// (which reports it to callers) so the two can never drift apart.
pub(crate) const BEXT_DESCRIPTION_MAX: usize = 255;

/// Truncate `s` to at most `max_bytes` bytes, on a UTF-8 char boundary.
pub(crate) fn truncate_utf8(s: &str, max_bytes: usize) -> &str {
    if s.len() <= max_bytes {
        return s;
    }
    let mut end = max_bytes;
    while end > 0 && !s.is_char_boundary(end) {
        end -= 1;
    }
    &s[..end]
}

/// Write `description` into `path`'s BWF `bext` chunk (creating one if absent),
/// preserving every other field of an existing bext (TimeReference, Originator,
/// UMID, coding history, …) and every other chunk in the file byte-for-byte —
/// most importantly the `data` chunk, which is never touched. Field recordings
/// are irreplaceable, so this never edits `path` in place: it streams a full
/// copy to a temp file in the same directory (so the final rename is atomic on
/// the same filesystem) and only replaces the original once that copy is
/// complete and flushed.
pub(crate) fn write_bext_description(path: &Path, description: &str) -> Result<(), PlaybackError> {
    if !can_write_bext(path) {
        return Err(PlaybackError::DecodeError(format!(
            "{path:?}: embedded metadata write is only supported for plain WAV/BWF files"
        )));
    }
    let prefix = read_header_prefix(path, HEADER_PREFIX_MAX)?;
    let slot = locate_bext(&prefix);

    // Start from the existing body (so every other bext field survives), or a
    // fresh minimum-size body when there's nothing to preserve.
    let mut body = match slot {
        BextSlot::Replace {
            start, body_len, ..
        } => {
            let mut src = File::open(path)
                .map_err(|e| PlaybackError::DecodeError(format!("{path:?}: {e}")))?;
            read_exact_at(&mut src, (start + 8) as u64, body_len, path)?
        }
        BextSlot::InsertAt(_) => vec![0u8; BEXT_MIN_BODY_LEN],
    };
    if body.len() < BEXT_MIN_BODY_LEN {
        body.resize(BEXT_MIN_BODY_LEN, 0);
    }
    let desc_bytes = truncate_utf8(description, BEXT_DESCRIPTION_MAX).as_bytes();
    body[0..256].fill(0);
    body[0..desc_bytes.len()].copy_from_slice(desc_bytes);

    let mut chunk = Vec::with_capacity(8 + body.len() + 1);
    chunk.extend_from_slice(b"bext");
    chunk.extend_from_slice(&(body.len() as u32).to_le_bytes());
    chunk.extend_from_slice(&body);
    if body.len() % 2 == 1 {
        chunk.push(0);
    }

    let (head_end, tail_start) = match slot {
        BextSlot::Replace { start, end, .. } => (start, end),
        BextSlot::InsertAt(at) => (at, at),
    };
    splice_chunk(path, head_end, tail_start, &chunk)
}

/// Atomically rewrite `path` as: bytes `[0, head_end)` verbatim, then
/// `chunk`, then bytes `[tail_start, EOF)` verbatim — with the RIFF size
/// header (bytes 4..8) patched to the new total. `[head_end, tail_start)` is
/// the region being replaced (empty when `head_end == tail_start`, i.e. an
/// insertion). The audio `data` chunk and every unknown chunk are copied
/// byte-for-byte; the whole thing goes to a temp file that atomically renames
/// over the original (see [`write_atomically`]). Shared by every WAV metadata
/// writer (bext, RIFF INFO, iXML mirror) so the splice logic lives in one place.
fn splice_chunk(
    path: &Path,
    head_end: usize,
    tail_start: usize,
    chunk: &[u8],
) -> Result<(), PlaybackError> {
    write_atomically(path, |tmp| {
        let mut src =
            File::open(path).map_err(|e| PlaybackError::DecodeError(format!("{path:?}: {e}")))?;
        let mut dst =
            File::create(tmp).map_err(|e| PlaybackError::DecodeError(format!("{tmp:?}: {e}")))?;
        copy_n(&mut src, &mut dst, head_end as u64, path)?;
        dst.write_all(chunk)
            .map_err(|e| PlaybackError::DecodeError(format!("{tmp:?}: {e}")))?;
        src.seek(SeekFrom::Start(tail_start as u64))
            .map_err(|e| PlaybackError::DecodeError(format!("{path:?}: {e}")))?;
        let tail_len = std::io::copy(&mut src, &mut dst)
            .map_err(|e| PlaybackError::DecodeError(format!("{path:?}: {e}")))?;

        // Patch the RIFF size header (bytes 4..8: total file size - 8).
        let total_len = head_end as u64 + chunk.len() as u64 + tail_len;
        dst.seek(SeekFrom::Start(4))
            .map_err(|e| PlaybackError::DecodeError(format!("{tmp:?}: {e}")))?;
        dst.write_all(&((total_len - 8) as u32).to_le_bytes())
            .map_err(|e| PlaybackError::DecodeError(format!("{tmp:?}: {e}")))?;
        Ok(())
    })
}

// ---- RIFF INFO (a LIST/INFO chunk): Creator / Category / Keywords ----
//
// The RIFF INFO list holds free-text tags; punks maps three of them —
// IART (artist → Creator), IGNR (genre → Category), IKEY (keywords). Every
// other INFO subfield (INAM, ICMT, ICOP, …) is read-modify-write-preserved,
// as is every non-INFO chunk. These fourcc tags live here, inside
// punks-audio; nothing above `metadata::Backend` ever names them.

/// The RIFF INFO subfields punks maps to canonical [`crate::metadata`]
/// fields. `None` = the tag was absent or empty.
#[derive(Default)]
pub(crate) struct InfoFields {
    pub creator: Option<String>,
    pub category: Option<String>,
    pub keywords: Option<String>,
}

/// Locate the `LIST`/`INFO` chunk (or where a new one should go — right after
/// `bext` if present, else after `fmt `). Only looks before `data`.
enum InfoSlot {
    Replace {
        start: usize,
        end: usize,
        body_len: usize,
    },
    InsertAt(usize),
}

fn locate_info(prefix: &[u8]) -> InfoSlot {
    let mut pos = 12;
    let mut insert_at = None;
    while pos + 8 <= prefix.len() {
        let id = &prefix[pos..pos + 4];
        let size = u32::from_le_bytes(prefix[pos + 4..pos + 8].try_into().unwrap()) as usize;
        let body = pos + 8;
        let next = body + size + (size & 1);
        if id == b"LIST" && prefix.get(body..body + 4) == Some(b"INFO") {
            return InfoSlot::Replace {
                start: pos,
                end: next.min(prefix.len()).max(body),
                body_len: size,
            };
        }
        if id == b"data" || size == 0xFFFF_FFFF {
            break;
        }
        // Prefer inserting a fresh INFO list right after bext (metadata
        // grouped together), else right after fmt.
        if id == b"bext" || (id == b"fmt " && insert_at.is_none()) {
            insert_at = Some(next);
        }
        if next <= pos || next > prefix.len() {
            break;
        }
        pos = next;
    }
    InfoSlot::InsertAt(insert_at.unwrap_or(pos))
}

/// Parse the mapped subfields out of a `LIST`/`INFO` body (the bytes after the
/// chunk's size, i.e. starting with the `"INFO"` form type).
fn parse_info_body(body: &[u8]) -> Vec<([u8; 4], Vec<u8>)> {
    let mut out = Vec::new();
    let mut pos = 4; // skip "INFO"
    while pos + 8 <= body.len() {
        let mut id = [0u8; 4];
        id.copy_from_slice(&body[pos..pos + 4]);
        let size = u32::from_le_bytes(body[pos + 4..pos + 8].try_into().unwrap()) as usize;
        let sbody = pos + 8;
        let end = (sbody + size).min(body.len());
        out.push((id, body[sbody..end].to_vec()));
        let next = sbody + size + (size & 1);
        if next <= pos {
            break;
        }
        pos = next;
    }
    out
}

/// Read the mapped RIFF INFO subfields, if a LIST/INFO chunk is present.
pub(crate) fn parse_riff_info(prefix: &[u8]) -> InfoFields {
    if !is_wave_prefix(prefix) {
        return InfoFields::default();
    }
    let InfoSlot::Replace {
        start, body_len, ..
    } = locate_info(prefix)
    else {
        return InfoFields::default();
    };
    let body = &prefix[(start + 8)..(start + 8 + body_len).min(prefix.len())];
    let mut out = InfoFields::default();
    for (id, raw) in parse_info_body(body) {
        let val = read_c_string(&raw);
        let val = (!val.is_empty()).then_some(val);
        match &id {
            b"IART" => out.creator = val,
            b"IGNR" => out.category = val,
            b"IKEY" => out.keywords = val,
            _ => {}
        }
    }
    out
}

/// Which RIFF INFO fields to set (read-modify-write: `None` leaves that tag
/// untouched, so unknown subfields and unset mapped tags survive).
#[derive(Default)]
pub(crate) struct InfoWrite<'a> {
    pub creator: Option<&'a str>,
    pub category: Option<&'a str>,
    pub keywords: Option<&'a str>,
}

/// Write Creator/Category/Keywords into `path`'s `LIST`/`INFO` chunk (creating
/// the list if absent), preserving every other INFO subfield and every other
/// chunk byte-for-byte. Plain RIFF/WAVE only (same gate as bext).
pub(crate) fn write_riff_info(path: &Path, w: &InfoWrite) -> Result<(), PlaybackError> {
    if w.creator.is_none() && w.category.is_none() && w.keywords.is_none() {
        return Ok(());
    }
    if !can_write_bext(path) {
        return Err(PlaybackError::DecodeError(format!(
            "{path:?}: embedded metadata write is only supported for plain WAV/BWF files"
        )));
    }
    let prefix = read_header_prefix(path, HEADER_PREFIX_MAX)?;
    let slot = locate_info(&prefix);

    // Existing subfields (so unmapped ones survive), or an empty list.
    let mut fields = match &slot {
        InfoSlot::Replace {
            start, body_len, ..
        } => {
            let body = &prefix[(start + 8)..(start + 8 + body_len).min(prefix.len())];
            parse_info_body(body)
        }
        InfoSlot::InsertAt(_) => Vec::new(),
    };

    let mut set = |tag: &[u8; 4], value: Option<&str>| {
        let Some(value) = value else { return };
        let bytes = value.as_bytes().to_vec();
        match fields.iter_mut().find(|(id, _)| id == tag) {
            Some((_, v)) => *v = bytes,
            None => fields.push((*tag, bytes)),
        }
    };
    set(b"IART", w.creator);
    set(b"IGNR", w.category);
    set(b"IKEY", w.keywords);

    // Rebuild the INFO body: "INFO" + each subchunk (NUL-terminated value,
    // padded to even), then wrap in a LIST chunk.
    let mut body = Vec::from(*b"INFO");
    for (id, value) in &fields {
        let size = value.len() + 1; // include the NUL terminator
        body.extend_from_slice(id);
        body.extend_from_slice(&(size as u32).to_le_bytes());
        body.extend_from_slice(value);
        body.push(0);
        if size % 2 == 1 {
            body.push(0);
        }
    }
    let mut chunk = Vec::with_capacity(8 + body.len() + 1);
    chunk.extend_from_slice(b"LIST");
    chunk.extend_from_slice(&(body.len() as u32).to_le_bytes());
    chunk.extend_from_slice(&body);
    if body.len() % 2 == 1 {
        chunk.push(0);
    }

    let (head_end, tail_start) = match slot {
        InfoSlot::Replace { start, end, .. } => (start, end),
        InfoSlot::InsertAt(at) => (at, at),
    };
    splice_chunk(path, head_end, tail_start, &chunk)
}
fn locate_ixml(prefix: &[u8]) -> Option<(usize, usize, usize)> {
    let mut pos = 12;
    while pos + 8 <= prefix.len() {
        let id = &prefix[pos..pos + 4];
        let size = u32::from_le_bytes(prefix[pos + 4..pos + 8].try_into().unwrap()) as usize;
        let body = pos + 8;
        let next = body + size + (size & 1);
        if id == b"iXML" {
            return Some((pos, next.min(prefix.len()).max(body), size));
        }
        if id == b"data" || size == 0xFFFF_FFFF {
            break;
        }
        if next <= pos || next > prefix.len() {
            break;
        }
        pos = next;
    }
    None
}

/// The text content of the first `<tag>…</tag>` in `xml`, basic-unescaped.
fn xml_inner(xml: &str, tag: &str) -> Option<String> {
    let open = format!("<{tag}>");
    let close = format!("</{tag}>");
    let start = xml.find(&open)? + open.len();
    let end = xml[start..].find(&close)? + start;
    Some(xml_unescape(&xml[start..end]))
}

fn xml_unescape(s: &str) -> String {
    s.replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&amp;", "&")
}

fn xml_escape(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
}

/// Read the iXML Description fallback: `<BWF_DESCRIPTION>` then, as opt-in
/// compat, `<NOTE>` (which is not semantically a description, but some
/// recorders put the useful text only there).
pub(crate) fn read_ixml_description(prefix: &[u8]) -> Option<String> {
    let (start, end, body_len) = locate_ixml(prefix)?;
    let body = &prefix[(start + 8)..(start + 8 + body_len).min(end)];
    let xml = String::from_utf8_lossy(body);
    xml_inner(&xml, "BWF_DESCRIPTION")
        .or_else(|| xml_inner(&xml, "NOTE"))
        .filter(|s| !s.is_empty())
}

/// If `path` has an iXML chunk with a `<BWF_DESCRIPTION>` leaf, update it to
/// `description` so it can't disagree with the bext Description we just wrote.
/// No-op when there's no iXML chunk or no such leaf — punks never creates
/// either. Preserves the rest of the iXML (and every other chunk) verbatim.
pub(crate) fn write_ixml_description_mirror(
    path: &Path,
    description: &str,
) -> Result<(), PlaybackError> {
    if !can_write_bext(path) {
        return Ok(()); // not a writable WAV; nothing to mirror
    }
    let prefix = read_header_prefix(path, HEADER_PREFIX_MAX)?;
    let Some((start, end, body_len)) = locate_ixml(&prefix) else {
        return Ok(());
    };
    let body = &prefix[(start + 8)..(start + 8 + body_len).min(end)];
    let xml = String::from_utf8_lossy(body).into_owned();
    let open = "<BWF_DESCRIPTION>";
    let close = "</BWF_DESCRIPTION>";
    let Some(open_pos) = xml.find(open) else {
        return Ok(()); // no mirror to maintain
    };
    let inner_start = open_pos + open.len();
    let Some(rel_close) = xml[inner_start..].find(close) else {
        return Ok(()); // malformed; leave it entirely alone
    };
    let inner_end = inner_start + rel_close;
    let mut new_xml = String::with_capacity(xml.len() + description.len());
    new_xml.push_str(&xml[..inner_start]);
    new_xml.push_str(&xml_escape(description));
    new_xml.push_str(&xml[inner_end..]);
    if new_xml == xml {
        return Ok(()); // already in sync — don't rewrite the file
    }

    let mut new_body = new_xml.into_bytes();
    let mut chunk = Vec::with_capacity(8 + new_body.len() + 1);
    chunk.extend_from_slice(b"iXML");
    chunk.extend_from_slice(&(new_body.len() as u32).to_le_bytes());
    chunk.append(&mut new_body);
    if chunk.len() % 2 == 1 {
        chunk.push(0);
    }
    splice_chunk(path, start, end, &chunk)
}

pub(crate) fn write_atomically(
    path: &Path,
    build: impl FnOnce(&Path) -> Result<(), PlaybackError>,
) -> Result<(), PlaybackError> {
    let dir = path.parent().unwrap_or_else(|| Path::new("."));
    let stem = path.file_stem().and_then(|s| s.to_str()).unwrap_or("punks");
    let tmp_name = match path.extension().and_then(|e| e.to_str()) {
        Some(ext) => format!(".{stem}.punks-tmp.{ext}"),
        None => format!(".{stem}.punks-tmp"),
    };
    let tmp_path = dir.join(tmp_name);

    let result = build(&tmp_path).and_then(|()| {
        // Windows can only flush through a handle with write access; a
        // read-only one fails with "Access is denied". The handle is a
        // temporary, so it is closed again before the rename.
        OpenOptions::new()
            .write(true)
            .open(&tmp_path)
            .and_then(|f| f.sync_all())
            .map_err(|e| PlaybackError::DecodeError(format!("{tmp_path:?}: {e}")))?;
        std::fs::rename(&tmp_path, path)
            .map_err(|e| PlaybackError::DecodeError(format!("{path:?}: rename failed: {e}")))
    });
    if result.is_err() {
        let _ = std::fs::remove_file(&tmp_path);
    }
    result
}

/// Read exactly `len` bytes at `offset` from `file`.
fn read_exact_at(
    file: &mut File,
    offset: u64,
    len: usize,
    path: &Path,
) -> Result<Vec<u8>, PlaybackError> {
    file.seek(SeekFrom::Start(offset))
        .map_err(|e| PlaybackError::DecodeError(format!("{path:?}: {e}")))?;
    let mut buf = vec![0u8; len];
    file.read_exact(&mut buf)
        .map_err(|e| PlaybackError::DecodeError(format!("{path:?}: {e}")))?;
    Ok(buf)
}

/// Stream-copy exactly `len` bytes from `src`'s current position to `dst`, in
/// bounded chunks so a multi-GB `data` chunk never loads into memory at once.
fn copy_n(src: &mut File, dst: &mut File, len: u64, path: &Path) -> Result<(), PlaybackError> {
    let mut remaining = len;
    let mut buf = [0u8; 1 << 20]; // 1 MiB
    while remaining > 0 {
        let want = remaining.min(buf.len() as u64) as usize;
        src.read_exact(&mut buf[..want])
            .map_err(|e| PlaybackError::DecodeError(format!("{path:?}: {e}")))?;
        dst.write_all(&buf[..want])
            .map_err(|e| PlaybackError::DecodeError(format!("{path:?}: {e}")))?;
        remaining -= want as u64;
    }
    Ok(())
}

/// If `raw` is an Ogg-Vorbis-in-WAV file (format tag 0x674f), return the inner
/// Ogg stream from the `data` chunk. Returns `None` for any normal file.
fn extract_ogg_in_wav(raw: &[u8]) -> Option<Vec<u8>> {
    if raw.len() < 44 || &raw[0..4] != b"RIFF" || &raw[8..12] != b"WAVE" {
        return None;
    }

    let mut pos = 12;
    let mut fmt_tag: Option<u16> = None;

    while pos + 8 <= raw.len() {
        let chunk_id = &raw[pos..pos + 4];
        let chunk_size =
            u32::from_le_bytes([raw[pos + 4], raw[pos + 5], raw[pos + 6], raw[pos + 7]]) as usize;
        let body = pos + 8;

        match chunk_id {
            b"fmt " if body + 2 <= raw.len() => {
                fmt_tag = Some(u16::from_le_bytes([raw[body], raw[body + 1]]));
            }
            b"data" => {
                if fmt_tag == Some(WAVE_FORMAT_OGG_VORBIS) {
                    let end = (body + chunk_size).min(raw.len());
                    let inner = &raw[body..end];
                    if inner.starts_with(b"OggS") {
                        return Some(inner.to_vec());
                    }
                }
                return None;
            }
            _ => {}
        }
        // Chunks are word-aligned: a pad byte follows an odd-sized chunk.
        pos = body + chunk_size + (chunk_size & 1);
    }
    None
}

/// Parsed pieces of an RF64 container needed to synthesize a plain RIFF stream.
#[derive(Clone)]
struct Rf64Info {
    sample_rate: u32,
    block_align: u64,
    data_offset: u64, // file offset of the data payload
    data_size: u64,   // true data-chunk size in bytes (from ds64)
    source_frames: u64,
    fmt_chunk: Vec<u8>, // "fmt " + len + payload (+ pad), copied verbatim
}

fn parse_rf64(prefix: &[u8]) -> Result<Rf64Info, PlaybackError> {
    let mut data_size: Option<u64> = None;
    let mut fmt_range: Option<(usize, usize)> = None; // (start, total len incl header + pad)
    let mut data_offset: Option<usize> = None;

    let mut pos = 12;
    while pos + 8 <= prefix.len() {
        let id = &prefix[pos..pos + 4];
        let size = u32::from_le_bytes(prefix[pos + 4..pos + 8].try_into().unwrap()) as usize;
        let body = pos + 8;
        match id {
            b"ds64" if body + 16 <= prefix.len() => {
                // riffSize u64 @ body, dataSize u64 @ body+8.
                data_size = Some(u64::from_le_bytes(
                    prefix[body + 8..body + 16].try_into().unwrap(),
                ));
            }
            b"fmt " => fmt_range = Some((pos, 8 + size + (size & 1))),
            b"data" => {
                data_offset = Some(body);
                break;
            }
            _ => {}
        }
        if size == 0xFFFF_FFFF {
            break;
        }
        let next = body + size + (size & 1);
        if next <= pos || next > prefix.len() {
            break;
        }
        pos = next;
    }

    let data_size =
        data_size.ok_or_else(|| PlaybackError::DecodeError("rf64: missing ds64 chunk".into()))?;
    let (fmt_start, fmt_total) =
        fmt_range.ok_or_else(|| PlaybackError::DecodeError("rf64: missing fmt chunk".into()))?;
    let data_offset =
        data_offset.ok_or_else(|| PlaybackError::DecodeError("rf64: missing data chunk".into()))?;

    let fb = fmt_start + 8;
    if fb + 14 > prefix.len() {
        return Err(PlaybackError::DecodeError(
            "rf64: truncated fmt chunk".into(),
        ));
    }
    let sample_rate = u32::from_le_bytes(prefix[fb + 4..fb + 8].try_into().unwrap());
    let block_align =
        u16::from_le_bytes(prefix[fb + 12..fb + 14].try_into().unwrap()).max(1) as u64;

    Ok(Rf64Info {
        sample_rate,
        block_align,
        data_offset: data_offset as u64,
        data_size,
        source_frames: data_size / block_align,
        fmt_chunk: prefix[fmt_start..(fmt_start + fmt_total).min(prefix.len())].to_vec(),
    })
}

fn build_rf64_stream(
    path: &Path,
    rf64: &Rf64Info,
    start_frame: u64,
    max_frames: Option<u64>,
) -> Result<MediaSourceStream, PlaybackError> {
    let byte_off = start_frame * rf64.block_align;
    let remaining = rf64.data_size.saturating_sub(byte_off);
    let data_bytes = match max_frames {
        Some(m) => (m * rf64.block_align).min(remaining),
        None => remaining,
    };
    // Fits u32: an untruncated file is < 4 GB; a window is far smaller.
    let data_size_u32 = data_bytes.min(u32::MAX as u64) as u32;

    let riff_size =
        (4 + rf64.fmt_chunk.len() + 8 + data_size_u32 as usize).min(u32::MAX as usize) as u32;
    let mut header = Vec::with_capacity(12 + rf64.fmt_chunk.len() + 8);
    header.extend_from_slice(b"RIFF");
    header.extend_from_slice(&riff_size.to_le_bytes());
    header.extend_from_slice(b"WAVE");
    header.extend_from_slice(&rf64.fmt_chunk);
    header.extend_from_slice(b"data");
    header.extend_from_slice(&data_size_u32.to_le_bytes());

    let mut file =
        File::open(path).map_err(|e| PlaybackError::DecodeError(format!("{path:?}: {e}")))?;
    file.seek(SeekFrom::Start(rf64.data_offset + byte_off))
        .map_err(|e| PlaybackError::DecodeError(format!("{path:?}: {e}")))?;
    let reader = Cursor::new(header).chain(file.take(data_bytes));
    Ok(MediaSourceStream::new(
        Box::new(ReadOnlySource::new(reader)),
        Default::default(),
    ))
}

/// Decode the from-the-start preview of an RF64 file.
fn decode_rf64(
    path: &Path,
    prefix: &[u8],
    metadata: AudioMetadata,
    threshold: Duration,
    window: Duration,
) -> Result<DecodedAudio, PlaybackError> {
    let rf64 = parse_rf64(prefix)?;
    let budget = preview_budget_frames(rf64.source_frames, rf64.sample_rate, threshold, window);
    let mss = build_rf64_stream(path, &rf64, 0, budget)?;
    let mut hint = Hint::new();
    hint.with_extension("wav");
    decode_from_stream(
        mss,
        &hint,
        metadata,
        Some(rf64.source_frames),
        threshold,
        window,
    )
}

fn full_source_stream(
    path: &Path,
    prefix: &[u8],
) -> Result<(MediaSourceStream, Hint, Option<u64>), PlaybackError> {
    if prefix.len() >= 12 && &prefix[0..4] == b"RF64" && &prefix[8..12] == b"WAVE" {
        let rf64 = parse_rf64(prefix)?;
        let mss = build_rf64_stream(path, &rf64, 0, None)?;
        let mut hint = Hint::new();
        hint.with_extension("wav");
        return Ok((mss, hint, Some(rf64.source_frames)));
    }
    if riff_fmt_tag(prefix) == Some(WAVE_FORMAT_OGG_VORBIS) {
        let raw = std::fs::read(path)
            .map_err(|e| PlaybackError::DecodeError(format!("{path:?}: {e}")))?;
        if let Some(ogg) = extract_ogg_in_wav(&raw) {
            let mss = MediaSourceStream::new(Box::new(Cursor::new(ogg)), Default::default());
            let mut hint = Hint::new();
            hint.with_extension("ogg");
            return Ok((mss, hint, None));
        }
    }
    let file =
        File::open(path).map_err(|e| PlaybackError::DecodeError(format!("{path:?}: {e}")))?;
    let mss = MediaSourceStream::new(Box::new(file), Default::default());
    let mut hint = Hint::new();
    if let Some(ext) = path.extension().and_then(|e| e.to_str()) {
        hint.with_extension(ext);
    }
    Ok((mss, hint, None))
}

/// The preview frame budget for a source of `source_frames` at `sample_rate`,
/// or `None` if the source is short enough to decode whole.
fn preview_budget_frames(
    source_frames: u64,
    sample_rate: u32,
    threshold: Duration,
    window: Duration,
) -> Option<u64> {
    if sample_rate == 0 || source_frames == 0 {
        return None;
    }
    let dur_secs = source_frames as f64 / sample_rate as f64;
    if dur_secs > threshold.as_secs_f64() {
        Some((window.as_secs_f64() * sample_rate as f64) as u64)
    } else {
        None
    }
}

/// A probed stream ready to decode: the format reader plus the default track's
/// parameters, pulled out so callers can seek before decoding.
struct Probed {
    format: Box<dyn FormatReader>,
    track_id: u32,
    codec_params: CodecParameters,
    sample_rate: u32,
    channels: u16,
    n_frames: Option<u64>,
}

fn probe_format(mss: MediaSourceStream, hint: &Hint) -> Result<Probed, PlaybackError> {
    let probed = symphonia::default::get_probe()
        .format(
            hint,
            mss,
            &FormatOptions::default(),
            &MetadataOptions::default(),
        )
        .map_err(|e| PlaybackError::DecodeError(format!("unsupported audio format: {e}")))?;
    let format = probed.format;
    let track = format
        .default_track()
        .ok_or_else(|| PlaybackError::DecodeError("no audio track found".into()))?;
    let track_id = track.id;
    let codec_params = track.codec_params.clone();
    let sample_rate = codec_params
        .sample_rate
        .ok_or_else(|| PlaybackError::DecodeError("unknown sample rate".into()))?;
    let channels = codec_params.channels.map(|c| c.count() as u16).unwrap_or(2);
    let n_frames = codec_params.n_frames;
    Ok(Probed {
        format,
        track_id,
        codec_params,
        sample_rate,
        channels,
        n_frames,
    })
}

/// Decode interleaved f32 samples from `probed`, stopping after `max_frames`
/// (all remaining if `None`). Decode starts wherever `probed.format` is
/// currently positioned, so callers may seek first.
fn decode_pcm(
    probed: &mut Probed,
    max_frames: Option<u64>,
) -> Result<(Vec<f32>, u64), PlaybackError> {
    let t_decoder = Instant::now();
    let mut decoder = symphonia::default::get_codecs()
        .make(&probed.codec_params, &DecoderOptions::default())
        .map_err(|e| PlaybackError::DecodeError(format!("codec init failed: {e}")))?;
    crate::trace_event!(
        "decoder.init",
        dur_us = t_decoder.elapsed().as_micros(),
        sample_rate = probed.sample_rate,
        channels = probed.channels,
    );

    let mut all_samples: Vec<f32> = Vec::new();
    let mut decoded_frames: u64 = 0;

    loop {
        let packet = match probed.format.next_packet() {
            Ok(p) => p,
            Err(symphonia::core::errors::Error::IoError(ref e))
                if e.kind() == std::io::ErrorKind::UnexpectedEof =>
            {
                break;
            }
            Err(symphonia::core::errors::Error::ResetRequired) => break,
            Err(e) => return Err(PlaybackError::DecodeError(format!("packet read: {e}"))),
        };
        if packet.track_id() != probed.track_id {
            continue;
        }
        let decoded = match decoder.decode(&packet) {
            Ok(d) => d,
            Err(symphonia::core::errors::Error::DecodeError(e)) => {
                log::warn!("decode error (skipping packet): {e}");
                continue;
            }
            Err(e) => return Err(PlaybackError::DecodeError(format!("decode: {e}"))),
        };
        let spec = *decoded.spec();
        let num_frames = decoded.frames();
        if num_frames == 0 {
            continue;
        }
        let mut sample_buf = SampleBuffer::<f32>::new(num_frames as u64, spec);
        sample_buf.copy_interleaved_ref(decoded);
        all_samples.extend_from_slice(sample_buf.samples());
        decoded_frames += num_frames as u64;
        if let Some(b) = max_frames {
            if decoded_frames >= b {
                break;
            }
        }
    }
    Ok((all_samples, decoded_frames))
}

/// Probe and decode an already-built stream into a from-the-start preview. For
/// sources longer than `threshold`, only the first `window` is decoded and
/// `truncated` is set. `source_frames_override` supplies the true length when
/// the stream's own header was rewritten (RF64 preview).
fn decode_from_stream(
    mss: MediaSourceStream,
    hint: &Hint,
    metadata: AudioMetadata,
    source_frames_override: Option<u64>,
    threshold: Duration,
    window: Duration,
) -> Result<DecodedAudio, PlaybackError> {
    let t_open = Instant::now();
    let mut probed = probe_format(mss, hint)?;
    crate::trace_event!(
        "decoder.open",
        dur_us = t_open.elapsed().as_micros(),
        sample_rate = probed.sample_rate,
        channels = probed.channels,
        n_frames = probed.n_frames.unwrap_or(0),
    );
    let source_frames_hint = source_frames_override.or(probed.n_frames).unwrap_or(0);
    let budget = preview_budget_frames(source_frames_hint, probed.sample_rate, threshold, window);

    let t_pcm = Instant::now();
    let (all_samples, decoded_frames) = decode_pcm(&mut probed, budget)?;
    crate::trace_event!(
        "decoder.pcm",
        dur_us = t_pcm.elapsed().as_micros(),
        decoded_frames = decoded_frames,
        budget_frames = budget.unwrap_or(0),
    );
    if all_samples.is_empty() {
        return Err(PlaybackError::DecodeError("no audio data decoded".into()));
    }

    let source_frames = if source_frames_hint > 0 {
        source_frames_hint
    } else {
        decoded_frames
    };
    let rate = probed.sample_rate as f64;
    Ok(DecodedAudio {
        interleaved: all_samples,
        channels: probed.channels,
        sample_rate: probed.sample_rate,
        metadata,
        source_duration: Duration::from_secs_f64(source_frames as f64 / rate),
        window_start: Duration::ZERO,
        truncated: budget.is_some(),
    })
}

/// Decode a bounded `window` of the source starting near `start`. Used by
/// offline analysis/similarity and by the no-device audition path; live
/// playback seeks the persistent [`StreamSource`] instead. The returned
/// `window_start` is where the decode actually landed (seeks snap to a
/// packet/block boundary).
pub fn decode_window(
    path: &Path,
    start: Duration,
    window: Duration,
) -> Result<DecodedAudio, PlaybackError> {
    let t_prefix = Instant::now();
    let prefix = read_header_prefix(path, HEADER_PREFIX_MAX)?;
    let prefix_us = t_prefix.elapsed().as_micros();
    let metadata = parse_riff_metadata(&prefix);

    // RF64: its stream is forward-only, so position the file at the window
    // rather than asking symphonia to seek.
    if prefix.len() >= 12 && &prefix[0..4] == b"RF64" && &prefix[8..12] == b"WAVE" {
        let rf64 = parse_rf64(&prefix)?;
        let start_frame = ((start.as_secs_f64() * rf64.sample_rate as f64) as u64)
            .min(rf64.source_frames.saturating_sub(1));
        let window_frames = ((window.as_secs_f64() * rf64.sample_rate as f64) as u64).max(1);
        let mss = build_rf64_stream(path, &rf64, start_frame, Some(window_frames))?;
        let mut hint = Hint::new();
        hint.with_extension("wav");
        let mut probed = probe_format(mss, &hint)?;
        let (samples, _decoded_frames) = decode_pcm(&mut probed, Some(window_frames))?;
        if samples.is_empty() {
            return Err(PlaybackError::DecodeError("no audio data decoded".into()));
        }
        let rate = probed.sample_rate as f64;
        return Ok(DecodedAudio {
            interleaved: samples,
            channels: probed.channels,
            sample_rate: probed.sample_rate,
            metadata,
            source_duration: Duration::from_secs_f64(rf64.source_frames as f64 / rate),
            window_start: Duration::from_secs_f64(start_frame as f64 / rate),
            truncated: true,
        });
    }

    // Normal / Ogg-in-WAV: probe the full source, then seek.
    let t_stream = Instant::now();
    let (mss, hint, sfo) = full_source_stream(path, &prefix)?;
    let t_open = Instant::now();
    let mut probed = probe_format(mss, &hint)?;
    let open_us = t_open.elapsed().as_micros();
    let source_frames = sfo.or(probed.n_frames).unwrap_or(0);
    let window_frames = ((window.as_secs_f64() * probed.sample_rate as f64) as u64).max(1);

    let track_id = probed.track_id;
    let t_seek = Instant::now();
    let actual_ts = match probed.format.seek(
        SeekMode::Accurate,
        SeekTo::Time {
            time: start.into(),
            track_id: Some(track_id),
        },
    ) {
        Ok(seeked) => seeked.actual_ts,
        Err(e) => {
            log::warn!("seek failed, decoding from start: {e}");
            0
        }
    };
    crate::trace_event!(
        "decoder.seek",
        dur_us = t_seek.elapsed().as_micros(),
        open_us = open_us,
        stream_build_us = t_open.duration_since(t_stream).as_micros(),
        actual_s = actual_ts as f64 / probed.sample_rate.max(1) as f64,
        target_s = start.as_secs_f64(),
    );

    let t_pcm = Instant::now();
    let (samples, decoded_frames) = decode_pcm(&mut probed, Some(window_frames))?;
    crate::trace_event!(
        "decoder.pcm",
        dur_us = t_pcm.elapsed().as_micros(),
        decoded_frames = decoded_frames,
        prefix_us = prefix_us,
    );
    if samples.is_empty() {
        return Err(PlaybackError::DecodeError("no audio data decoded".into()));
    }
    let rate = probed.sample_rate as f64;
    let src = if source_frames > 0 {
        source_frames
    } else {
        actual_ts + decoded_frames
    };
    Ok(DecodedAudio {
        interleaved: samples,
        channels: probed.channels,
        sample_rate: probed.sample_rate,
        metadata,
        source_duration: Duration::from_secs_f64(src as f64 / rate),
        window_start: Duration::from_secs_f64(actual_ts as f64 / rate),
        truncated: true,
    })
}

/// What [`overview`] found out about a file.
#[derive(Debug, Clone, PartialEq)]
pub struct Overview {
    /// Length of the whole source. `None` if the header does not say and the
    /// file ran past the limit.
    pub seconds: Option<f64>,
    /// Largest absolute sample in each of the equal stretches the file was
    /// divided into, over all channels. `None` past the limit.
    pub envelope: Option<Vec<f32>>,
}

/// The amplitude envelope and length of a sound, decoded as a stream and never
/// held whole. Sources longer than `max_seconds` are not read past it.
pub fn overview(
    path: &Path,
    buckets: usize,
    max_seconds: f64,
    cancelled: impl Fn() -> bool,
) -> Result<Overview, PlaybackError> {
    // Frames folded into one stored value, so that the length need not be known
    // in advance.
    const STEP: usize = 64;
    let buckets = buckets.max(1);
    let prefix = read_header_prefix(path, HEADER_PREFIX_MAX)?;
    let (mss, hint, sfo) = full_source_stream(path, &prefix)?;
    let mut probed = probe_format(mss, &hint)?;
    let rate = probed.sample_rate as f64;
    let claimed = sfo.or(probed.n_frames).filter(|&n| n > 0);
    let too_long = |seconds| Overview {
        seconds,
        envelope: None,
    };
    if let Some(seconds) = claimed.map(|n| n as f64 / rate) {
        if seconds > max_seconds {
            return Ok(too_long(Some(seconds)));
        }
    }
    let limit = (max_seconds * rate) as usize;
    let mut fine: Vec<f32> = Vec::new();
    let mut frames = 0usize;
    for_each_packet(&mut probed, cancelled, |samples, channels| {
        for frame in samples.chunks(channels) {
            let level = frame.iter().fold(0.0f32, |top, s| top.max(s.abs()));
            match fine.last_mut() {
                Some(top) if !frames.is_multiple_of(STEP) => *top = top.max(level),
                _ => fine.push(level),
            }
            frames += 1;
        }
        frames <= limit
    })?;
    if frames > limit {
        return Ok(too_long(None));
    }
    if fine.is_empty() {
        return Err(PlaybackError::DecodeError("no audio data decoded".into()));
    }
    let envelope = (0..buckets)
        .map(|b| {
            let first = b * fine.len() / buckets;
            let end = ((b + 1) * fine.len() / buckets).max(first + 1);
            fine[first..end.min(fine.len())]
                .iter()
                .fold(0.0f32, |top, &v| top.max(v))
                .min(1.0)
        })
        .collect();
    Ok(Overview {
        seconds: Some(frames as f64 / rate),
        envelope: Some(envelope),
    })
}

/// Decode `probed` packet by packet, handing each packet's interleaved samples
/// and channel count to `take` until the stream ends or `take` returns false.
fn for_each_packet(
    probed: &mut Probed,
    cancelled: impl Fn() -> bool,
    mut take: impl FnMut(&[f32], usize) -> bool,
) -> Result<(), PlaybackError> {
    let mut decoder = symphonia::default::get_codecs()
        .make(&probed.codec_params, &DecoderOptions::default())
        .map_err(|e| PlaybackError::DecodeError(format!("codec init failed: {e}")))?;

    loop {
        if cancelled() {
            return Err(PlaybackError::DecodeError(
                "waveform computation cancelled".into(),
            ));
        }
        let packet = match probed.format.next_packet() {
            Ok(p) => p,
            Err(symphonia::core::errors::Error::IoError(ref e))
                if e.kind() == std::io::ErrorKind::UnexpectedEof =>
            {
                break;
            }
            Err(symphonia::core::errors::Error::ResetRequired) => break,
            Err(e) => return Err(PlaybackError::DecodeError(format!("packet read: {e}"))),
        };
        if packet.track_id() != probed.track_id {
            continue;
        }
        let decoded = match decoder.decode(&packet) {
            Ok(d) => d,
            Err(symphonia::core::errors::Error::DecodeError(e)) => {
                log::warn!("decode error (skipping packet): {e}");
                continue;
            }
            Err(e) => return Err(PlaybackError::DecodeError(format!("decode: {e}"))),
        };
        let spec = *decoded.spec();
        let num_frames = decoded.frames();
        if num_frames == 0 {
            continue;
        }
        let mut sample_buf = SampleBuffer::<f32>::new(num_frames as u64, spec);
        sample_buf.copy_interleaved_ref(decoded);
        if !take(sample_buf.samples(), spec.channels.count().max(1)) {
            break;
        }
    }
    Ok(())
}

pub fn compute_source_peaks(
    path: &Path,
    num_buckets: usize,
) -> Result<WaveformPeaks, PlaybackError> {
    compute_source_peaks_cancellable(path, num_buckets, || false)
}
pub fn compute_source_peaks_cancellable(
    path: &Path,
    num_buckets: usize,
    cancelled: impl Fn() -> bool,
) -> Result<WaveformPeaks, PlaybackError> {
    let num_buckets = num_buckets.max(1);
    let prefix = read_header_prefix(path, HEADER_PREFIX_MAX)?;
    let (mss, hint, sfo) = full_source_stream(path, &prefix)?;
    let mut probed = probe_format(mss, &hint)?;
    let source_frames = sfo.or(probed.n_frames).unwrap_or(0);
    if source_frames == 0 {
        return Err(PlaybackError::DecodeError(
            "unknown source length; full-file peaks unavailable".into(),
        ));
    }

    let mut mins = vec![f32::MAX; num_buckets];
    let mut maxs = vec![f32::MIN; num_buckets];
    let mut frame_idx: u64 = 0;

    for_each_packet(&mut probed, cancelled, |samples, channels| {
        for frame in samples.chunks(channels) {
            let bucket = ((frame_idx.saturating_mul(num_buckets as u64) / source_frames) as usize)
                .min(num_buckets - 1);
            for &sample in frame {
                mins[bucket] = mins[bucket].min(sample);
                maxs[bucket] = maxs[bucket].max(sample);
            }
            frame_idx += 1;
        }
        true
    })?;

    let peaks = (0..num_buckets)
        .map(|b| {
            if mins[b] == f32::MAX {
                (0.0, 0.0)
            } else {
                (mins[b].clamp(-1.0, 1.0), maxs[b].clamp(-1.0, 1.0))
            }
        })
        .collect();
    Ok(WaveformPeaks { peaks, num_buckets })
}

/// A seekable view of a byte range inside a file, without loading the range
/// into memory. Used for Ogg Vorbis carried inside a WAV `data` chunk.
struct WindowedFile {
    file: File,
    base: u64,
    len: u64,
    pos: u64,
}

impl WindowedFile {
    fn new(mut file: File, base: u64, len: u64) -> Result<Self, PlaybackError> {
        file.seek(SeekFrom::Start(base))
            .map_err(|e| PlaybackError::DecodeError(format!("windowed source seek: {e}")))?;
        Ok(Self {
            file,
            base,
            len,
            pos: 0,
        })
    }
}

impl Read for WindowedFile {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        if self.pos >= self.len || buf.is_empty() {
            return Ok(0);
        }
        let want = (self.len - self.pos).min(buf.len() as u64) as usize;
        self.file.seek(SeekFrom::Start(self.base + self.pos))?;
        let n = self.file.read(&mut buf[..want])?;
        self.pos += n as u64;
        Ok(n)
    }
}

impl Seek for WindowedFile {
    fn seek(&mut self, from: SeekFrom) -> std::io::Result<u64> {
        let next = match from {
            SeekFrom::Start(p) => p as i128,
            SeekFrom::Current(d) => self.pos as i128 + d as i128,
            SeekFrom::End(d) => self.len as i128 + d as i128,
        };
        if next < 0 {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "seek before start",
            ));
        }
        self.pos = (next as u64).min(self.len);
        Ok(self.pos)
    }
}

impl symphonia::core::io::MediaSource for WindowedFile {
    fn is_seekable(&self) -> bool {
        true
    }

    fn byte_len(&self) -> Option<u64> {
        Some(self.len)
    }
}

/// Find the `(data offset, data length)` of a plain RIFF/WAVE prefix.
fn wav_data_range(prefix: &[u8]) -> Option<(u64, u64)> {
    if !is_wave_prefix(prefix) {
        return None;
    }
    let mut pos = 12usize;
    while pos + 8 <= prefix.len() {
        let id = &prefix[pos..pos + 4];
        let size = u32::from_le_bytes(prefix[pos + 4..pos + 8].try_into().unwrap()) as u64;
        let body = (pos + 8) as u64;
        if id == b"data" {
            return Some((body, size));
        }
        if size == 0xFFFF_FFFF {
            break;
        }
        let next = body + size + (size & 1);
        if next <= pos as u64 || next > prefix.len() as u64 {
            break;
        }
        pos = next as usize;
    }
    None
}

#[derive(Clone)]
enum SourceKind {
    Normal,
    Rf64(Rf64Info),
    OggInWav,
}

/// A persistent decoder for one source file.
///
/// Unlike [`decode_file`]/[`decode_window`], this keeps the container reader,
/// codec decoder and position alive across calls so playback can stream
/// sequentially, seek in place, and keep memory bounded independently of file
/// duration. For RF64 (whose synthesized stream is forward-only) a seek
/// rebuilds the reader at the target frame; every other supported container
/// seeks inside the existing reader and resets the existing decoder.
pub(crate) struct StreamSource {
    path: PathBuf,
    kind: SourceKind,
    format: Box<dyn FormatReader>,
    decoder: Box<dyn symphonia::core::codecs::Decoder>,
    track_id: u32,
    codec_params: CodecParameters,
    pub(crate) sample_rate: u32,
    pub(crate) channels: u16,
    /// Frames in the whole source, when the header knows it (0 otherwise).
    pub(crate) source_frames: u64,
    pub(crate) metadata: AudioMetadata,
    /// Source time where the current decode position starts.
    pub(crate) actual_start: Duration,
    /// Frames decoded from `actual_start` since the last seek/open.
    decoded_frames: u64,
}

impl StreamSource {
    pub(crate) fn open(path: &Path) -> Result<Self, PlaybackError> {
        let t = Instant::now();
        let prefix = read_header_prefix(path, HEADER_PREFIX_MAX)?;
        let metadata = parse_riff_metadata(&prefix);

        let (kind, mss, hint, rf64_frames) =
            if prefix.len() >= 12 && &prefix[0..4] == b"RF64" && &prefix[8..12] == b"WAVE" {
                let rf64 = parse_rf64(&prefix)?;
                let frames = rf64.source_frames;
                let mss = build_rf64_stream(path, &rf64, 0, None)?;
                let mut hint = Hint::new();
                hint.with_extension("wav");
                (SourceKind::Rf64(rf64), mss, hint, Some(frames))
            } else if riff_fmt_tag(&prefix) == Some(WAVE_FORMAT_OGG_VORBIS) {
                let (offset, len) = wav_data_range(&prefix).ok_or_else(|| {
                    PlaybackError::DecodeError("ogg-in-wav: missing data chunk".into())
                })?;
                let file = File::open(path)
                    .map_err(|e| PlaybackError::DecodeError(format!("{path:?}: {e}")))?;
                let source = WindowedFile::new(file, offset, len)?;
                let mut hint = Hint::new();
                hint.with_extension("ogg");
                let mss = MediaSourceStream::new(Box::new(source), Default::default());
                (SourceKind::OggInWav, mss, hint, None)
            } else {
                let file = File::open(path)
                    .map_err(|e| PlaybackError::DecodeError(format!("{path:?}: {e}")))?;
                let mss = MediaSourceStream::new(Box::new(file), Default::default());
                let mut hint = Hint::new();
                if let Some(ext) = path.extension().and_then(|e| e.to_str()) {
                    hint.with_extension(ext);
                }
                (SourceKind::Normal, mss, hint, None)
            };

        let probed = probe_format(mss, &hint)?;
        let decoder = symphonia::default::get_codecs()
            .make(&probed.codec_params, &DecoderOptions::default())
            .map_err(|e| PlaybackError::DecodeError(format!("codec init failed: {e}")))?;
        let source_frames = rf64_frames.or(probed.n_frames).unwrap_or(0);
        crate::trace_event!(
            "stream.open",
            dur_us = t.elapsed().as_micros(),
            sample_rate = probed.sample_rate,
            channels = probed.channels,
            source_frames = source_frames,
        );
        Ok(Self {
            path: path.to_path_buf(),
            kind,
            format: probed.format,
            decoder,
            track_id: probed.track_id,
            codec_params: probed.codec_params,
            sample_rate: probed.sample_rate,
            channels: probed.channels,
            source_frames,
            metadata,
            actual_start: Duration::ZERO,
            decoded_frames: 0,
        })
    }

    pub(crate) fn duration(&self) -> Duration {
        if self.sample_rate == 0 || self.source_frames == 0 {
            return Duration::ZERO;
        }
        Duration::from_secs_f64(self.source_frames as f64 / self.sample_rate as f64)
    }

    /// Duration known after reaching EOF, including sources whose headers did
    /// not carry a frame count.
    pub(crate) fn duration_at_eof(&self) -> Duration {
        let known = self.duration();
        if !known.is_zero() {
            return known;
        }
        if self.sample_rate == 0 {
            return Duration::ZERO;
        }
        self.actual_start
            + Duration::from_secs_f64(self.decoded_frames as f64 / self.sample_rate as f64)
    }

    /// Position the source at `target`, reusing the open reader and decoder
    /// where the container allows seeking. Returns where the decode actually
    /// starts (at or before `target` in container-accurate time).
    pub(crate) fn seek(&mut self, target: Duration) -> Result<Duration, PlaybackError> {
        let t = Instant::now();
        let rate = self.sample_rate as f64;
        let target = target.max(Duration::ZERO);
        if let SourceKind::Rf64(rf64) = self.kind.clone() {
            let start_frame =
                ((target.as_secs_f64() * rate) as u64).min(rf64.source_frames.saturating_sub(1));
            let mss = build_rf64_stream(&self.path, &rf64, start_frame, None)?;
            let mut hint = Hint::new();
            hint.with_extension("wav");
            let probed = probe_format(mss, &hint)?;
            let decoder = symphonia::default::get_codecs()
                .make(&probed.codec_params, &DecoderOptions::default())
                .map_err(|e| PlaybackError::DecodeError(format!("codec init failed: {e}")))?;
            self.format = probed.format;
            self.decoder = decoder;
            self.track_id = probed.track_id;
            self.codec_params = probed.codec_params;
            self.actual_start = Duration::from_secs_f64(start_frame as f64 / rate);
            self.decoded_frames = 0;
            crate::trace_event!(
                "stream.seek",
                dur_us = t.elapsed().as_micros(),
                actual_s = self.actual_start.as_secs_f64(),
                target_s = target.as_secs_f64(),
                rebuilt = true,
            );
            return Ok(self.actual_start);
        }

        let seeked = self
            .format
            .seek(
                SeekMode::Accurate,
                SeekTo::Time {
                    time: target.into(),
                    track_id: Some(self.track_id),
                },
            )
            .map_err(|e| PlaybackError::DecodeError(format!("seek failed: {e}")))?;
        self.decoder.reset();
        let actual_s = seeked.actual_ts as f64 / rate.max(1.0);
        self.actual_start = Duration::from_secs_f64(actual_s);
        self.decoded_frames = 0;
        crate::trace_event!(
            "stream.seek",
            dur_us = t.elapsed().as_micros(),
            actual_s = actual_s,
            target_s = target.as_secs_f64(),
            rebuilt = false,
        );
        Ok(self.actual_start)
    }

    /// Decode the next packet that contains audio, returning interleaved f32
    /// samples at the source rate/channel layout.
    pub(crate) fn next_block(&mut self) -> Result<Option<Vec<f32>>, PlaybackError> {
        loop {
            let packet = match self.format.next_packet() {
                Ok(packet) => packet,
                Err(symphonia::core::errors::Error::IoError(ref e))
                    if e.kind() == std::io::ErrorKind::UnexpectedEof =>
                {
                    return Ok(None);
                }
                Err(symphonia::core::errors::Error::ResetRequired) => return Ok(None),
                Err(e) => return Err(PlaybackError::DecodeError(format!("packet read: {e}"))),
            };
            if packet.track_id() != self.track_id {
                continue;
            }
            let decoded = match self.decoder.decode(&packet) {
                Ok(decoded) => decoded,
                Err(symphonia::core::errors::Error::DecodeError(e)) => {
                    log::warn!("decode error (skipping packet): {e}");
                    continue;
                }
                Err(e) => return Err(PlaybackError::DecodeError(format!("decode: {e}"))),
            };
            let spec = *decoded.spec();
            let num_frames = decoded.frames();
            if num_frames == 0 {
                continue;
            }
            let mut sample_buf = SampleBuffer::<f32>::new(num_frames as u64, spec);
            sample_buf.copy_interleaved_ref(decoded);
            self.decoded_frames += num_frames as u64;
            let channels = spec.channels.count().max(1);
            let samples = sample_buf.samples().to_vec();
            if channels != self.channels as usize {
                // Keep the source layout fixed for the caller; adapt if a
                // stream's declared layout changes mid-file.
                return Ok(Some(adapt_source_channels(
                    &samples,
                    channels,
                    self.channels.max(1) as usize,
                )));
            }
            return Ok(Some(samples));
        }
    }

    pub(crate) fn path(&self) -> &Path {
        &self.path
    }
}

fn adapt_source_channels(samples: &[f32], from: usize, to: usize) -> Vec<f32> {
    if from == to || from == 0 || to == 0 {
        return samples.to_vec();
    }
    let frames = samples.len() / from;
    let mut out = Vec::with_capacity(frames * to);
    let inv = 1.0 / from as f32;
    for frame in 0..frames {
        let base = frame * from;
        if from > to {
            let mono: f32 = (0..from).map(|ch| samples[base + ch]).sum::<f32>() * inv;
            for _ in 0..to {
                out.push(mono);
            }
        } else {
            for ch in 0..to {
                out.push(samples[base + ch.min(from - 1)]);
            }
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Build a minimal RIFF/WAVE with the given fmt tag and data-chunk body.
    fn wav(fmt_tag: u16, data: &[u8]) -> Vec<u8> {
        let mut v = Vec::new();
        v.extend_from_slice(b"RIFF");
        v.extend_from_slice(&0u32.to_le_bytes());
        v.extend_from_slice(b"WAVE");
        v.extend_from_slice(b"fmt ");
        v.extend_from_slice(&16u32.to_le_bytes());
        v.extend_from_slice(&fmt_tag.to_le_bytes());
        v.extend_from_slice(&[0u8; 14]);
        v.extend_from_slice(b"data");
        v.extend_from_slice(&(data.len() as u32).to_le_bytes());
        v.extend_from_slice(data);
        v
    }

    /// A 16-bit PCM fmt chunk body (16 bytes).
    fn pcm_fmt(channels: u16, sample_rate: u32) -> Vec<u8> {
        let bits = 16u16;
        let block_align = channels * bits / 8;
        let byte_rate = sample_rate * block_align as u32;
        let mut f = Vec::new();
        f.extend_from_slice(&1u16.to_le_bytes()); // PCM
        f.extend_from_slice(&channels.to_le_bytes());
        f.extend_from_slice(&sample_rate.to_le_bytes());
        f.extend_from_slice(&byte_rate.to_le_bytes());
        f.extend_from_slice(&block_align.to_le_bytes());
        f.extend_from_slice(&bits.to_le_bytes());
        f
    }

    /// A full 16-bit PCM WAV with `frames` mono samples of value 0.
    fn pcm_wav(sample_rate: u32, frames: usize) -> Vec<u8> {
        let fmt = pcm_fmt(1, sample_rate);
        let data = vec![0u8; frames * 2];
        let mut v = Vec::new();
        v.extend_from_slice(b"RIFF");
        v.extend_from_slice(&((4 + 8 + fmt.len() + 8 + data.len()) as u32).to_le_bytes());
        v.extend_from_slice(b"WAVE");
        v.extend_from_slice(b"fmt ");
        v.extend_from_slice(&(fmt.len() as u32).to_le_bytes());
        v.extend_from_slice(&fmt);
        v.extend_from_slice(b"data");
        v.extend_from_slice(&(data.len() as u32).to_le_bytes());
        v.extend_from_slice(&data);
        v
    }

    /// A bext chunk body with the standard fixed layout.
    fn bext_body(desc: &str, originator: &str, time_ref: u64) -> Vec<u8> {
        let mut b = vec![0u8; 602];
        b[..desc.len()].copy_from_slice(desc.as_bytes());
        b[256..256 + originator.len()].copy_from_slice(originator.as_bytes());
        b[320..330].copy_from_slice(b"2026-06-22");
        b[330..338].copy_from_slice(b"14:30:00");
        b[338..346].copy_from_slice(&time_ref.to_le_bytes());
        b
    }

    #[test]
    fn extracts_inner_ogg_stream() {
        let ogg = b"OggS\x00\x02 fake vorbis bitstream";
        let file = wav(WAVE_FORMAT_OGG_VORBIS, ogg);
        assert_eq!(extract_ogg_in_wav(&file).as_deref(), Some(&ogg[..]));
    }

    #[test]
    fn ignores_normal_pcm_wav() {
        let file = wav(0x0001, b"\x00\x01\x02\x03");
        assert_eq!(extract_ogg_in_wav(&file), None);
    }

    #[test]
    fn ignores_ogg_tag_without_ogg_magic() {
        let file = wav(WAVE_FORMAT_OGG_VORBIS, b"not ogg data");
        assert_eq!(extract_ogg_in_wav(&file), None);
    }

    #[test]
    fn ignores_non_riff() {
        assert_eq!(extract_ogg_in_wav(b"OggS at the very start, no RIFF"), None);
    }

    #[test]
    fn parse_bext_reads_fields_and_trims_nuls() {
        let m = parse_bext(&bext_body("Scene 5 Take 2", "ZOOM F8", 48_000 * 3600));
        assert_eq!(m.description.as_deref(), Some("Scene 5 Take 2"));
        assert_eq!(m.originator.as_deref(), Some("ZOOM F8"));
        assert_eq!(m.origination_date.as_deref(), Some("2026-06-22"));
        assert_eq!(m.origination_time.as_deref(), Some("14:30:00"));
        assert_eq!(m.time_reference, Some(48_000 * 3600));
    }

    #[test]
    fn parse_riff_metadata_finds_bext() {
        // RIFF/WAVE with fmt + bext + data.
        let fmt = pcm_fmt(2, 48_000);
        let bext = bext_body("Boom mic", "Sound Devices", 0);
        let mut v = Vec::new();
        v.extend_from_slice(b"RIFF");
        v.extend_from_slice(&0u32.to_le_bytes());
        v.extend_from_slice(b"WAVE");
        v.extend_from_slice(b"fmt ");
        v.extend_from_slice(&(fmt.len() as u32).to_le_bytes());
        v.extend_from_slice(&fmt);
        v.extend_from_slice(b"bext");
        v.extend_from_slice(&(bext.len() as u32).to_le_bytes());
        v.extend_from_slice(&bext);
        v.extend_from_slice(b"data");
        v.extend_from_slice(&4u32.to_le_bytes());
        v.extend_from_slice(&[0u8; 4]);

        let m = parse_riff_metadata(&v);
        assert_eq!(m.description.as_deref(), Some("Boom mic"));
        assert_eq!(m.originator.as_deref(), Some("Sound Devices"));
    }

    #[test]
    fn parse_riff_metadata_empty_without_bext() {
        assert_eq!(
            parse_riff_metadata(&pcm_wav(48_000, 4)),
            AudioMetadata::default()
        );
    }

    #[test]
    fn streaming_source_decodes_seeks_and_reuses_the_decoder() {
        for extension in ["wav", "flac", "mp3", "ogg"] {
            let path = Path::new(env!("CARGO_MANIFEST_DIR"))
                .join("tests/fixtures")
                .join(format!("tone.{extension}"));
            let mut source = StreamSource::open(&path).unwrap_or_else(|e| {
                panic!("open {extension}: {e}");
            });
            let total = source.source_frames;
            assert!(total > 0, "{extension}: probes frame count");
            let mut frames = 0u64;
            while let Some(block) = source.next_block().expect("decode block") {
                frames += (block.len() / source.channels.max(1) as usize) as u64;
            }
            assert!(
                frames >= source.sample_rate as u64 / 4,
                "{extension}: decoded {frames} frames"
            );
            let half = source.duration() / 2;
            let actual = source.seek(half).expect("seek");
            assert!(actual <= half, "{extension}: seek landed after target");
            let block = source.next_block().expect("decode after seek");
            assert!(block.is_some_and(|b| !b.is_empty()), "{extension}");
        }
    }

    #[test]
    fn preview_budget_thresholds() {
        let thr = Duration::from_secs(120);
        let win = Duration::from_secs(120);
        // 130 s at 48k -> preview of 120 s.
        assert_eq!(
            preview_budget_frames(48_000 * 130, 48_000, thr, win),
            Some(48_000 * 120)
        );
        // 60 s -> decode whole.
        assert_eq!(preview_budget_frames(48_000 * 60, 48_000, thr, win), None);
        // Unknown length / rate -> no budget.
        assert_eq!(preview_budget_frames(0, 48_000, thr, win), None);
        assert_eq!(preview_budget_frames(48_000, 0, thr, win), None);
    }

    #[test]
    fn decode_truncates_long_stream() {
        // 1 s mono @ 8 kHz, but decode with a 100 ms threshold / 200 ms window.
        let bytes = pcm_wav(8_000, 8_000);
        let mss = MediaSourceStream::new(Box::new(Cursor::new(bytes)), Default::default());
        let mut hint = Hint::new();
        hint.with_extension("wav");
        let out = decode_from_stream(
            mss,
            &hint,
            AudioMetadata::default(),
            None,
            Duration::from_millis(100),
            Duration::from_millis(200),
        )
        .expect("decode");

        assert!(out.truncated);
        let frames = out.interleaved.len() / out.channels as usize;
        // ~200 ms @ 8k = 1600 frames, within a packet of slop.
        assert!((1600..8_000).contains(&frames), "frames = {frames}");
        // True duration reflects the whole 1 s source.
        assert!((out.source_duration.as_secs_f64() - 1.0).abs() < 0.05);
    }

    #[test]
    fn decode_rf64_end_to_end() {
        // Build a tiny RF64: RF64 + ds64 + fmt (PCM mono 8k) + data (4 frames).
        let frames: [i16; 4] = [0, 1000, -1000, 500];
        let mut data = Vec::new();
        for s in frames {
            data.extend_from_slice(&s.to_le_bytes());
        }
        let fmt = pcm_fmt(1, 8_000);

        let mut ds64 = Vec::new();
        ds64.extend_from_slice(&0u64.to_le_bytes()); // riffSize (unused here)
        ds64.extend_from_slice(&(data.len() as u64).to_le_bytes()); // dataSize
        ds64.extend_from_slice(&(frames.len() as u64).to_le_bytes()); // sampleCount
        ds64.extend_from_slice(&0u32.to_le_bytes()); // table length

        let mut v = Vec::new();
        v.extend_from_slice(b"RF64");
        v.extend_from_slice(&0xFFFF_FFFFu32.to_le_bytes());
        v.extend_from_slice(b"WAVE");
        v.extend_from_slice(b"ds64");
        v.extend_from_slice(&(ds64.len() as u32).to_le_bytes());
        v.extend_from_slice(&ds64);
        v.extend_from_slice(b"fmt ");
        v.extend_from_slice(&(fmt.len() as u32).to_le_bytes());
        v.extend_from_slice(&fmt);
        v.extend_from_slice(b"data");
        v.extend_from_slice(&0xFFFF_FFFFu32.to_le_bytes()); // RF64 data sentinel
        v.extend_from_slice(&data);

        let dir = std::env::temp_dir();
        let path = dir.join(format!("punks_rf64_{}.wav", std::process::id()));
        std::fs::write(&path, &v).expect("write temp rf64");
        let out = decode_file(&path);
        let _ = std::fs::remove_file(&path);
        let out = out.expect("decode rf64");

        assert_eq!(out.channels, 1);
        assert_eq!(out.sample_rate, 8_000);
        assert_eq!(out.interleaved.len(), frames.len());
        assert!(!out.truncated);
    }

    /// Write bytes to a unique temp file; caller removes it.
    fn temp_wav(tag: &str, bytes: &[u8]) -> std::path::PathBuf {
        let p = std::env::temp_dir().join(format!(
            "punks_{tag}_{}_{}.wav",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::write(&p, bytes).unwrap();
        p
    }

    #[test]
    fn source_peaks_preserve_opposite_polarity_stereo() {
        let mut file = pcm_wav(8_000, 16_000);
        file[22..24].copy_from_slice(&2u16.to_le_bytes());
        file[28..32].copy_from_slice(&32_000u32.to_le_bytes());
        file[32..34].copy_from_slice(&4u16.to_le_bytes());
        for frame in file[44..].as_chunks_mut::<4>().0 {
            frame[..2].copy_from_slice(&32_767i16.to_le_bytes());
            frame[2..].copy_from_slice(&(-32_768i16).to_le_bytes());
        }
        let path = temp_wav("stereo-envelope", &file);
        let peaks = compute_source_peaks(&path, 512);
        let _ = std::fs::remove_file(&path);
        let peaks = peaks.unwrap();
        assert!(peaks.peaks.iter().all(|&(lo, hi)| lo < -0.99 && hi > 0.99));
    }

    #[test]
    fn compute_source_peaks_bucket_count() {
        // 1 s mono @ 8 kHz of silence.
        let path = temp_wav("peaks", &pcm_wav(8_000, 8_000));
        let peaks = compute_source_peaks(&path, 64);
        let _ = std::fs::remove_file(&path);
        let peaks = peaks.expect("peaks");
        assert_eq!(peaks.num_buckets, 64);
        assert_eq!(peaks.peaks.len(), 64);
        // Silence -> every bucket flat at zero.
        assert!(peaks.peaks.iter().all(|&(lo, hi)| lo == 0.0 && hi == 0.0));
    }

    #[test]
    fn decode_window_lands_near_offset() {
        // 1 s mono @ 8 kHz; grab a 200 ms window starting at 500 ms.
        let path = temp_wav("window", &pcm_wav(8_000, 8_000));
        let out = decode_window(
            &path,
            Duration::from_millis(500),
            Duration::from_millis(200),
        );
        let _ = std::fs::remove_file(&path);
        let out = out.expect("window");

        // Seeks snap to a PCM packet boundary at or just before the request
        // (symphonia's 1152-frame packets = 144 ms at this 8 kHz test rate;
        // ~24 ms at 48 kHz), so 0.5 s lands at 0.432 s.
        let ws = out.window_start.as_secs_f64();
        assert!((0.35..=0.5).contains(&ws), "window_start = {ws}");
        // True source length is still the whole 1 s.
        assert!((out.source_duration.as_secs_f64() - 1.0).abs() < 0.02);
        // At least the requested ~1600 frames, rounded up to a packet boundary.
        let frames = out.interleaved.len() / out.channels as usize;
        assert!((1600..3000).contains(&frames), "frames = {frames}");
        assert!(out.truncated);
    }

    /// A full RIFF/WAVE: `fmt ` + any extra chunks (e.g. `bext`, `cue `) + `data`,
    /// with the RIFF size header patched to match.
    fn build_wav(fmt: &[u8], extra_chunks: &[(&[u8; 4], &[u8])], data: &[u8]) -> Vec<u8> {
        let mut v = Vec::new();
        v.extend_from_slice(b"RIFF");
        v.extend_from_slice(&0u32.to_le_bytes()); // patched below
        v.extend_from_slice(b"WAVE");
        v.extend_from_slice(b"fmt ");
        v.extend_from_slice(&(fmt.len() as u32).to_le_bytes());
        v.extend_from_slice(fmt);
        if fmt.len() % 2 == 1 {
            v.push(0);
        }
        for (id, body) in extra_chunks {
            v.extend_from_slice(*id);
            v.extend_from_slice(&(body.len() as u32).to_le_bytes());
            v.extend_from_slice(body);
            if body.len() % 2 == 1 {
                v.push(0);
            }
        }
        v.extend_from_slice(b"data");
        v.extend_from_slice(&(data.len() as u32).to_le_bytes());
        v.extend_from_slice(data);
        if data.len() % 2 == 1 {
            v.push(0);
        }
        let total = (v.len() - 8) as u32;
        v[4..8].copy_from_slice(&total.to_le_bytes());
        v
    }

    /// The `data` chunk's payload bytes, by walking chunks like the reader does.
    fn data_bytes(raw: &[u8]) -> &[u8] {
        let mut pos = 12;
        loop {
            let id = &raw[pos..pos + 4];
            let size = u32::from_le_bytes(raw[pos + 4..pos + 8].try_into().unwrap()) as usize;
            let body = pos + 8;
            if id == b"data" {
                return &raw[body..body + size];
            }
            pos = body + size + (size & 1);
        }
    }

    #[test]
    fn write_description_inserts_bext_when_absent() {
        let data = vec![7u8; 200];
        let raw = build_wav(&pcm_fmt(1, 8_000), &[], &data);
        let path = temp_wav("bext_insert", &raw);

        write_bext_description(&path, "Footsteps, gravel, take 3").unwrap();

        let out = decode_file(&path).expect("decode after write");
        assert_eq!(
            out.metadata.description.as_deref(),
            Some("Footsteps, gravel, take 3")
        );
        let rewritten = std::fs::read(&path).unwrap();
        assert_eq!(data_bytes(&rewritten), &data[..]);
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn write_description_replaces_and_preserves_other_fields_and_chunks() {
        let data = vec![9u8; 500];
        let bext = bext_body("Old description", "Studio A", 123_456_789);
        let cue: &[u8] = b"CUE-CHUNK-PAYLOAD-not-touched";
        let raw = build_wav(
            &pcm_fmt(2, 44_100),
            &[(b"bext", &bext), (b"cue ", cue)],
            &data,
        );
        let path = temp_wav("bext_replace", &raw);

        write_bext_description(&path, "New description").unwrap();

        let out = decode_file(&path).expect("decode after write");
        assert_eq!(out.metadata.description.as_deref(), Some("New description"));
        // Fields the write must not disturb.
        assert_eq!(out.metadata.originator.as_deref(), Some("Studio A"));
        assert_eq!(out.metadata.time_reference, Some(123_456_789));

        let rewritten = std::fs::read(&path).unwrap();
        // The unrelated `cue ` chunk and the audio data are untouched.
        let cue_pos = rewritten
            .windows(cue.len())
            .position(|w| w == cue)
            .expect("cue payload preserved verbatim");
        assert!(cue_pos > 0);
        assert_eq!(data_bytes(&rewritten), &data[..]);
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn write_description_truncates_long_unicode_safely() {
        // A multi-byte character (3 bytes each) repeated past the 255-byte
        // budget; truncation must land on a char boundary and stay valid UTF-8.
        let long = "\u{2603}".repeat(120); // 360 bytes
        let raw = build_wav(&pcm_fmt(1, 8_000), &[], &[0u8; 10]);
        let path = temp_wav("bext_truncate", &raw);

        write_bext_description(&path, &long).unwrap();

        let out = decode_file(&path).expect("decode after write");
        let desc = out.metadata.description.expect("description present");
        assert!(desc.len() <= 255);
        assert!(long.starts_with(&desc));
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn cannot_write_bext_for_rf64() {
        let fmt = pcm_fmt(1, 8_000);
        let data = vec![0u8; 16];
        let mut ds64 = Vec::new();
        ds64.extend_from_slice(&0u64.to_le_bytes()); // riff size (unused by us)
        ds64.extend_from_slice(&(data.len() as u64).to_le_bytes());
        ds64.extend_from_slice(&0u64.to_le_bytes()); // sample count
        ds64.extend_from_slice(&0u32.to_le_bytes()); // table length

        let mut v = Vec::new();
        v.extend_from_slice(b"RF64");
        v.extend_from_slice(&0xFFFF_FFFFu32.to_le_bytes());
        v.extend_from_slice(b"WAVE");
        v.extend_from_slice(b"ds64");
        v.extend_from_slice(&(ds64.len() as u32).to_le_bytes());
        v.extend_from_slice(&ds64);
        v.extend_from_slice(b"fmt ");
        v.extend_from_slice(&(fmt.len() as u32).to_le_bytes());
        v.extend_from_slice(&fmt);
        v.extend_from_slice(b"data");
        v.extend_from_slice(&0xFFFF_FFFFu32.to_le_bytes());
        v.extend_from_slice(&data);
        let path = temp_wav("bext_rf64", &v);

        assert!(!can_write_bext(&path));
        assert!(write_bext_description(&path, "nope").is_err());
        // Refusing to write must never touch the original file.
        assert_eq!(std::fs::read(&path).unwrap(), v);
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn write_atomically_leaves_original_untouched_on_error() {
        let original = b"the original bytes".to_vec();
        let path = temp_wav("atomic_err", &original);

        // A closure that writes a partial temp then fails must roll back cleanly:
        // original intact, no temp left behind.
        let result = write_atomically(&path, |tmp| {
            std::fs::write(tmp, b"half-written garbage").unwrap();
            Err(PlaybackError::DecodeError("boom".into()))
        });
        assert!(result.is_err());
        assert_eq!(std::fs::read(&path).unwrap(), original);

        // The sibling temp for *this* file must be gone (exact name, so parallel
        // tests writing their own temps can't make this flaky).
        let stem = path.file_stem().unwrap().to_str().unwrap();
        let tmp = path
            .parent()
            .unwrap()
            .join(format!(".{stem}.punks-tmp.wav"));
        assert!(!tmp.exists(), "temp file leaked: {tmp:?}");
        let _ = std::fs::remove_file(&path);
    }

    /// The exact temp path `write_atomically` uses for `path`.
    fn atomic_tmp(path: &Path) -> std::path::PathBuf {
        let stem = path.file_stem().unwrap().to_str().unwrap();
        let ext = path.extension().unwrap().to_str().unwrap();
        path.with_file_name(format!(".{stem}.punks-tmp.{ext}"))
    }

    #[test]
    fn write_atomically_replaces_a_file_that_is_open_for_reading() {
        // Playback and the waveform/analysis workers may be streaming the file
        // while its description is edited.
        let path = temp_wav("atomic_open", b"original");
        let mut reader = File::open(&path).unwrap();

        write_atomically(&path, |tmp| {
            std::fs::write(tmp, b"replacement").unwrap();
            Ok(())
        })
        .unwrap();

        assert_eq!(std::fs::read(&path).unwrap(), b"replacement");
        // The open reader still sees the file it opened.
        let mut seen = Vec::new();
        reader.read_to_end(&mut seen).unwrap();
        assert_eq!(seen, b"original");
        assert!(!atomic_tmp(&path).exists());
        drop(reader);
        let _ = std::fs::remove_file(&path);
    }

    #[cfg(windows)]
    #[test]
    fn write_atomically_leaves_original_untouched_when_the_rename_is_refused() {
        use std::os::windows::fs::OpenOptionsExt;
        const FILE_SHARE_READ: u32 = 1;

        let path = temp_wav("atomic_locked", b"original");
        // Another program holding the file without sharing delete access.
        let lock = OpenOptions::new()
            .read(true)
            .share_mode(FILE_SHARE_READ)
            .open(&path)
            .unwrap();

        let result = write_atomically(&path, |tmp| {
            std::fs::write(tmp, b"replacement").unwrap();
            Ok(())
        });

        let err = result.unwrap_err().to_string();
        assert!(err.contains("rename failed"), "unexpected error: {err}");
        assert_eq!(std::fs::read(&path).unwrap(), b"original");
        assert!(!atomic_tmp(&path).exists());
        drop(lock);
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn lofty_description_write_round_trips() {
        use crate::metadata::{Backend, Metadata, MetadataBackend};

        let fixture = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/tone.flac");
        let path = temp_wav("lofty_write", b"").with_extension("flac");
        std::fs::copy(fixture, &path).unwrap();

        let backend = Backend::for_path(&path);
        backend
            .write(
                &path,
                &Metadata {
                    description: Some("Gravel, take 3".into()),
                    ..Default::default()
                },
            )
            .unwrap();

        assert_eq!(
            backend.read(&path).unwrap().description.as_deref(),
            Some("Gravel, take 3")
        );
        assert!(!atomic_tmp(&path).exists());
        let _ = std::fs::remove_file(&path);
        let _ = std::fs::remove_file(path.with_extension("wav"));
    }
}
