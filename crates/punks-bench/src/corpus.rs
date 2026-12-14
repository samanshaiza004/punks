//! Explicit, reproducible corpora. A corpus is a manifest the user builds from
//! named folders plus a cache of the decoded audio. Nothing is harvested
//! implicitly, and neither file belongs in the repository: the manifest holds
//! local paths and the cache holds other people's recordings.

use std::collections::{BTreeMap, HashSet};
use std::fs::File;
use std::io::{BufWriter, Write};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use punks_audio::{decode_file, decode_window, instrument_from_path, DecodedAudio};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::dsp::{best_correlation, peak, resample, sounding, squared, Rng, SR};
use crate::methods::{Clip, Grid, Method, Mfcc};
use punks_core::similarity::parallel;

const SCHEMA: u32 = 2;

#[derive(Serialize, Deserialize)]
pub struct Corpus {
    schema: u32,
    pub settings: Settings,
    pub scan: Scan,
    pub entries: Vec<Entry>,
    /// Stretches of music to bury queries in.
    pub beds: Vec<Bed>,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct Settings {
    /// Share of samples reserved, in whole packs.
    pub holdout: f32,
    /// Changes which packs are reserved.
    pub seed: u64,
    /// Sounds shorter than this are `Transient`.
    pub transient_below_seconds: f32,
    /// Sounds longer than this are not one-shots and are left out.
    pub max_seconds: f32,
}

/// What happened to every file, so a corpus cannot quietly miss part of a
/// library.
#[derive(Default, Serialize, Deserialize)]
pub struct Scan {
    pub formats: BTreeMap<String, Tally>,
    /// Decoder message (without the path) to count.
    pub errors: BTreeMap<String, usize>,
    pub unreadable_folders: usize,
    pub silent: usize,
    pub too_long: usize,
    pub exact_duplicates: usize,
    /// Samples sharing a near-duplicate group with at least one other.
    pub near_duplicates: usize,
    pub near_duplicate_groups: usize,
    pub groups_spanning_packs: usize,
    pub largest_group: usize,
    /// Development samples dropped because a reserved pack holds a near copy.
    pub withheld_from_dev: usize,
    pub decode_wall_seconds: f32,
    pub group_wall_seconds: f32,
}

#[derive(Default, Serialize, Deserialize)]
pub struct Tally {
    pub found: usize,
    pub decoded: usize,
    pub failed: usize,
    /// Too big to be a one-shot, so never opened.
    pub skipped_by_size: usize,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct Entry {
    pub path: PathBuf,
    /// Origin of the sample: the root folder it was found under.
    pub pack: String,
    /// Instrument, when the file or folder name states exactly one.
    pub class: Option<String>,
    pub category: Category,
    /// Length of the sounding part.
    pub seconds: f32,
    /// Hash of decoded PCM, so renamed copies are still duplicates.
    pub pcm_sha256: String,
    pub split: Split,
    /// Samples with the same number are the same recording, re-exported,
    /// trimmed or rescaled.
    pub group: u32,
    pub audio: Span,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct Bed {
    pub path: PathBuf,
    pub pack: String,
    pub split: Split,
    pub audio: Span,
}

/// Where a sound lives in the PCM cache: 16-bit mono at [`SR`], scaled so its
/// peak uses the full range.
#[derive(Clone, Copy, Serialize, Deserialize)]
pub struct Span {
    start: u64,
    len: u32,
    peak: f32,
}

/// Clicks meant for layering under a drum are useful samples, but they are not
/// full one-shots, so they are scored apart.
#[derive(Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Debug)]
#[serde(rename_all = "kebab-case")]
pub enum Category {
    Transient,
    OneShot,
}

#[derive(Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Debug)]
#[serde(rename_all = "lowercase")]
pub enum Split {
    Dev,
    Holdout,
    /// From a development pack, but a near copy of a holdout sample.
    Withheld,
}

/// Random access to the decoded audio behind a manifest.
pub struct Pcm(File);

impl Pcm {
    pub fn open(manifest: &Path) -> Result<Pcm, String> {
        let path = cache_path(manifest);
        File::open(&path)
            .map(Pcm)
            .map_err(|e| format!("{}: {e}; rebuild the corpus", path.display()))
    }

    pub fn load(&self, span: Span) -> Result<Vec<f32>, String> {
        let mut bytes = vec![0; span.len as usize * 2];
        self.read_at(&mut bytes, span.start * 2)
            .map_err(|e| format!("PCM cache: {e}"))?;
        let scale = span.peak / 32767.0;
        Ok(bytes
            .as_chunks()
            .0
            .iter()
            .map(|b| i16::from_le_bytes(*b) as f32 * scale)
            .collect())
    }

    #[cfg(windows)]
    fn read_at(&self, mut buf: &mut [u8], mut at: u64) -> std::io::Result<()> {
        use std::os::windows::fs::FileExt;
        while !buf.is_empty() {
            match self.0.seek_read(buf, at)? {
                0 => return Err(std::io::ErrorKind::UnexpectedEof.into()),
                n => {
                    buf = &mut buf[n..];
                    at += n as u64;
                }
            }
        }
        Ok(())
    }

    #[cfg(unix)]
    fn read_at(&self, buf: &mut [u8], at: u64) -> std::io::Result<()> {
        std::os::unix::fs::FileExt::read_exact_at(&self.0, buf, at)
    }
}

fn cache_path(manifest: &Path) -> PathBuf {
    manifest.with_extension("pcm")
}

impl Corpus {
    pub fn read(manifest: &Path) -> Result<Corpus, String> {
        let at = |e: &dyn std::fmt::Display| format!("{}: {e}", manifest.display());
        let text = std::fs::read_to_string(manifest).map_err(|e| at(&e))?;
        let corpus: Corpus = serde_json::from_str(&text)
            .map_err(|e| format!("{}; rebuild it with `corpus`", at(&e)))?;
        if corpus.schema != SCHEMA {
            return Err(at(&"written by another version; rebuild it with `corpus`"));
        }
        Ok(corpus)
    }

    /// Samples of `split`, at most `cap` from any pack and `limit` in all.
    /// Samples are taken in hash order, so a smaller limit picks a subset of a
    /// larger one and neither depends on file names.
    pub fn select(&self, split: Split, cap: usize, limit: usize) -> Vec<Entry> {
        let mut picked: Vec<&Entry> = self.entries.iter().filter(|e| e.split == split).collect();
        picked.sort_by(|a, b| a.pcm_sha256.cmp(&b.pcm_sha256));
        let mut used: BTreeMap<&str, usize> = BTreeMap::new();
        picked.retain(|e| {
            let n = used.entry(&e.pack).or_default();
            *n += 1;
            *n <= cap
        });
        picked.truncate(limit);
        picked.into_iter().cloned().collect()
    }
}

/// Mix to mono at the source rate.
fn mono(audio: &DecodedAudio) -> Vec<f32> {
    let ch = audio.channels.max(1) as usize;
    audio
        .interleaved
        .chunks_exact(ch)
        .map(|f| f.iter().sum::<f32>() / ch as f32)
        .collect()
}

/// A file as the benchmark sees it: mono, 44.1 kHz, trimmed to its sounding part.
pub fn load_file(path: &Path) -> Result<Vec<f32>, String> {
    let audio = decode_file(path).map_err(|e| e.to_string())?;
    let x = mono(&audio);
    let x = &x[sounding(&x)];
    Ok(resample(x, audio.sample_rate as f64 / SR as f64))
}

/// A folder of packs: each subfolder is its own pack, loose files share one.
pub fn packs_in(library: &Path) -> Result<Vec<(PathBuf, String)>, String> {
    let read = std::fs::read_dir(library).map_err(|e| format!("{}: {e}", library.display()))?;
    let loose = pack_name(library);
    Ok(read
        .flatten()
        .map(|e| e.path())
        .map(|p| {
            let pack = if p.is_dir() {
                pack_name(&p)
            } else {
                loose.clone()
            };
            (p, pack)
        })
        .collect())
}

pub fn pack_name(root: &Path) -> String {
    root.file_name()
        .map_or_else(|| "root".into(), |n| n.to_string_lossy().into_owned())
}

enum Found {
    Sound(Vec<f32>, f32),
    Silent,
    TooLong,
    Failed(String),
}

/// Bytes past which a file cannot be a one-shot of a few seconds, judged by the
/// most generous format each extension commonly holds. Saves reading a library's
/// gigabytes of loops and field recordings.
fn too_big(path: &Path, max_seconds: f32) -> bool {
    let per_second = match extension(path).as_str() {
        "mp3" | "ogg" => 64_000.0,
        // 96 kHz, 32-bit, stereo.
        _ => 768_000.0,
    };
    // Room for cover art and other metadata.
    let allowed = per_second * max_seconds + 2e6;
    std::fs::metadata(path).is_ok_and(|m| m.len() as f32 > allowed)
}

fn extension(path: &Path) -> String {
    path.extension()
        .map_or_else(String::new, |e| e.to_string_lossy().to_ascii_lowercase())
}

fn inspect(path: &Path, max_seconds: f32) -> Found {
    let audio = match decode_file(path) {
        Ok(a) => a,
        Err(e) => return Found::Failed(error_kind(&e.to_string(), path)),
    };
    let x = mono(&audio);
    if !x.iter().all(|v| v.is_finite()) {
        return Found::Failed("decoded to non-finite samples".into());
    }
    if peak(&x) <= 1e-4 {
        return Found::Silent;
    }
    let x = &x[sounding(&x)];
    let seconds = x.len() as f32 / audio.sample_rate as f32;
    if seconds > max_seconds {
        return Found::TooLong;
    }
    Found::Sound(resample(x, audio.sample_rate as f64 / SR as f64), seconds)
}

/// The decoder's message with the file's own path taken out, so equal failures
/// count together.
fn error_kind(message: &str, path: &Path) -> String {
    message
        .replace(&format!("{path:?}"), "<file>")
        .replace(&path.display().to_string(), "<file>")
}

/// Scan `(root, pack)` pairs into a manifest and PCM cache at `out`.
///
/// Whole packs are reserved for the holdout, because siblings within a pack are
/// nearly identical. Packs also share recordings with each other, so any
/// development sample that is a near copy of a reserved one is withheld.
pub fn build(roots: &[(PathBuf, String)], settings: Settings, out: &Path) -> Result<(), String> {
    if out.exists() {
        return Err(format!(
            "{} exists. A holdout means nothing if it can be redrawn; delete the file to start over",
            out.display()
        ));
    }
    if let Some(dir) = out.parent() {
        std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    }
    let mut scan = Scan::default();
    let mut files = Vec::new();
    for (root, pack) in roots {
        walk(root, pack, &mut files, &mut scan.unreadable_folders);
    }
    files.sort();
    files.dedup();
    eprintln!("{} audio files under {} roots", files.len(), roots.len());

    let failed = |e: std::io::Error| format!("PCM cache: {e}");
    let mut cache = BufWriter::new(File::create(cache_path(out)).map_err(failed)?);
    let mut at = 0u64;
    let mut store = |x: &[f32]| -> std::io::Result<Span> {
        let peak = peak(x).max(1e-9);
        for v in x {
            cache.write_all(&((v / peak * 32767.0).round() as i16).to_le_bytes())?;
        }
        let span = Span {
            start: at,
            len: x.len() as u32,
            peak,
        };
        at += x.len() as u64;
        Ok(span)
    };

    let start = Instant::now();
    let (mut entries, mut seen) = (Vec::<Entry>::new(), HashSet::new());
    let mut long = Vec::new();
    // In path order and in batches: sequential enough for a hard disk, and only
    // one batch of audio is ever in memory.
    const BATCH: usize = 1024;
    for (b, batch) in files.chunks(BATCH).enumerate() {
        let found = parallel(batch.len(), |i| {
            let path = &batch[i].0;
            (!too_big(path, settings.max_seconds)).then(|| inspect(path, settings.max_seconds))
        });
        for ((path, pack), found) in batch.iter().zip(found) {
            let tally = scan.formats.entry(extension(path)).or_default();
            tally.found += 1;
            let Some(found) = found else {
                tally.skipped_by_size += 1;
                scan.too_long += 1;
                long.push((path.clone(), pack.clone()));
                continue;
            };
            if let Found::Failed(e) = found {
                tally.failed += 1;
                *scan.errors.entry(e).or_default() += 1;
                continue;
            }
            tally.decoded += 1;
            match found {
                Found::Silent => scan.silent += 1,
                Found::TooLong => {
                    scan.too_long += 1;
                    long.push((path.clone(), pack.clone()));
                }
                Found::Sound(x, seconds) => {
                    let mut hash = Sha256::new();
                    for v in &x {
                        hash.update(v.to_le_bytes());
                    }
                    let pcm_sha256 = format!("{:x}", hash.finalize());
                    if !seen.insert(pcm_sha256.clone()) {
                        scan.exact_duplicates += 1;
                        continue;
                    }
                    entries.push(Entry {
                        class: instrument_from_path(path).map(String::from),
                        path: path.clone(),
                        pack: pack.clone(),
                        category: if seconds < settings.transient_below_seconds {
                            Category::Transient
                        } else {
                            Category::OneShot
                        },
                        seconds,
                        pcm_sha256,
                        split: Split::Dev,
                        group: 0,
                        audio: store(&x).map_err(failed)?,
                    });
                }
                Found::Failed(_) => unreachable!("handled above"),
            }
        }
        eprintln!(
            "{}/{} files, {} kept, {:.0} s",
            (b * BATCH + batch.len()),
            files.len(),
            entries.len(),
            start.elapsed().as_secs_f32()
        );
    }
    let mut beds = Vec::new();
    for (path, pack, x) in find_beds(&long, settings.seed) {
        beds.push(Bed {
            path,
            pack,
            split: Split::Dev,
            audio: store(&x).map_err(failed)?,
        });
    }
    cache.flush().map_err(failed)?;
    drop(cache);
    scan.decode_wall_seconds = start.elapsed().as_secs_f32();

    let start = Instant::now();
    group(&mut entries, &Pcm::open(out)?)?;
    scan.group_wall_seconds = start.elapsed().as_secs_f32();
    let reserved = split(
        &mut entries,
        &settings,
        &pack_name_of_loose(roots),
        &mut scan,
    );
    for bed in &mut beds {
        if reserved.contains(&bed.pack) {
            bed.split = Split::Holdout;
        }
    }
    let corpus = Corpus {
        schema: SCHEMA,
        settings,
        scan,
        entries,
        beds,
    };
    eprint!("{}", corpus.summary());
    crate::write_json(out, &corpus)
}

/// Loose files come from everywhere, so they can never be a clean holdout.
fn pack_name_of_loose(roots: &[(PathBuf, String)]) -> HashSet<String> {
    roots
        .iter()
        .filter(|(p, _)| p.is_file())
        .map(|(_, pack)| pack.clone())
        .collect()
}

/// Eight-second stretches of files whose name or folder says they are music, at
/// most ten from a pack.
fn find_beds(long: &[(PathBuf, String)], seed: u64) -> Vec<(PathBuf, String, Vec<f32>)> {
    const WORDS: [&str; 8] = [
        "loop", "melod", "bpm", "song", "stem", "beat", "break", "compos",
    ];
    let mut order: Vec<&(PathBuf, String)> = long
        .iter()
        .filter(|(p, _)| {
            let text = p.to_string_lossy().to_lowercase();
            WORDS.iter().any(|w| text.contains(w))
        })
        .collect();
    Rng::new(seed ^ 0xbed).shuffle(&mut order);
    let mut used: BTreeMap<&str, usize> = BTreeMap::new();
    order.retain(|(_, pack)| {
        let n = used.entry(pack).or_default();
        *n += 1;
        *n <= 10
    });
    order.truncate(400);
    parallel(order.len(), |i| {
        let (path, pack) = order[i];
        // A little way in, past any pickup or count-in.
        let audio = decode_window(path, Duration::from_secs(2), Duration::from_secs(8)).ok()?;
        let x = resample(&mono(&audio), audio.sample_rate as f64 / SR as f64);
        let usable =
            x.len() as f32 > 2.0 * SR && x.iter().all(|v| v.is_finite()) && peak(&x) > 0.01;
        usable.then(|| (path.clone(), pack.clone(), x))
    })
    .into_iter()
    .flatten()
    .collect()
}

/// Correlation above which two samples count as one recording.
const SAME_RECORDING: f32 = 0.93;
/// How far apart two such samples' spectrograms may still be. Tuned sub bass
/// correlates almost perfectly with any other sub on the same note.
const SAME_SHAPE: f32 = 3.0;

/// Give near-copies a shared group number: candidates come from each sample's
/// nearest neighbours under two unrelated descriptors, and the waveforms decide.
fn group(entries: &mut [Entry], pcm: &Pcm) -> Result<(), String> {
    const NEIGHBOURS: usize = 8;
    /// A quarter second at half rate.
    const PRINT: usize = 5512;
    let n = entries.len();
    let (grid, mut mfcc) = (Grid::floor40(), Mfcc::new());
    let features: Vec<Result<_, String>> = parallel(n, |i| {
        let x = pcm.load(entries[i].audio)?;
        let head = resample(&x[..x.len().min(2 * PRINT)], 2.0);
        let top = peak(&head).max(1e-9);
        let print: Vec<i16> = head.iter().map(|v| (v / top * 32767.0) as i16).collect();
        let clip = Clip::new(x);
        Ok((grid.extract(&clip), mfcc.extract(&clip), print))
    });
    let (mut grids, mut timbres, mut prints) = (Vec::new(), Vec::new(), Vec::new());
    for f in features {
        let (g, m, p) = f?;
        grids.push(g);
        timbres.push(m);
        prints.push(p);
    }
    mfcc.fit(&timbres);
    eprintln!("looking for near-duplicates among {n} samples");
    let near = parallel(n, |a| {
        let nearest = |distance: &dyn Fn(usize) -> f32| {
            let mut best: Vec<(f32, usize)> = Vec::with_capacity(NEIGHBOURS + 1);
            for b in (0..n).filter(|&b| b != a) {
                let d = distance(b);
                if best.len() < NEIGHBOURS || d < best[NEIGHBOURS - 1].0 {
                    let at = best.partition_point(|(v, _)| *v <= d);
                    best.insert(at, (d, b));
                    best.truncate(NEIGHBOURS);
                }
            }
            best
        };
        let mut candidates: Vec<usize> = nearest(&|b| squared(&grids[a], &grids[b]))
            .into_iter()
            .chain(nearest(&|b| mfcc.distance(&timbres[a], &timbres[b])))
            .map(|(_, b)| b)
            .filter(|&b| squared(&grids[a], &grids[b]).sqrt() < SAME_SHAPE)
            .collect();
        candidates.sort_unstable();
        candidates.dedup();
        let wave = |i: usize| -> Vec<f32> { prints[i].iter().map(|v| *v as f32).collect() };
        let mine = wave(a);
        candidates.retain(|&b| best_correlation(&mine, &wave(b), 600) > SAME_RECORDING);
        candidates
    });
    let mut parent: Vec<usize> = (0..n).collect();
    fn find(parent: &mut [usize], mut i: usize) -> usize {
        while parent[i] != i {
            parent[i] = parent[parent[i]];
            i = parent[i];
        }
        i
    }
    for (a, others) in near.iter().enumerate() {
        for &b in others {
            let (x, y) = (find(&mut parent, a), find(&mut parent, b));
            parent[x.max(y)] = x.min(y);
        }
    }
    for (i, e) in entries.iter_mut().enumerate() {
        e.group = find(&mut parent, i) as u32;
    }
    Ok(())
}

/// Reserve whole packs until they hold the requested share, then withhold
/// development samples whose near copies were reserved.
fn split(
    entries: &mut [Entry],
    settings: &Settings,
    never: &HashSet<String>,
    scan: &mut Scan,
) -> HashSet<String> {
    let mut sizes: BTreeMap<String, usize> = BTreeMap::new();
    for e in entries.iter() {
        *sizes.entry(e.pack.clone()).or_default() += 1;
    }
    let mut packs: Vec<(&String, usize)> = sizes.iter().map(|(k, v)| (k, *v)).collect();
    Rng::new(settings.seed).shuffle(&mut packs);
    let target = (settings.holdout * entries.len() as f32) as usize;
    let (mut reserved, mut held) = (HashSet::new(), 0);
    for (pack, size) in packs {
        // A pack that would overshoot badly stays in development.
        if !never.contains(pack) && held + size <= target + target / 10 {
            reserved.insert(pack.clone());
            held += size;
        }
        if held >= target {
            break;
        }
    }
    let mut groups: BTreeMap<u32, (usize, HashSet<&str>, bool)> = BTreeMap::new();
    for e in entries.iter() {
        let g = groups.entry(e.group).or_default();
        g.0 += 1;
        g.1.insert(&e.pack);
        g.2 |= reserved.contains(&e.pack);
    }
    for (size, packs, _) in groups.values().filter(|g| g.0 > 1) {
        scan.near_duplicate_groups += 1;
        scan.near_duplicates += size;
        scan.groups_spanning_packs += usize::from(packs.len() > 1);
        scan.largest_group = scan.largest_group.max(*size);
    }
    let tainted: HashSet<u32> = groups.iter().filter(|g| g.1 .2).map(|g| *g.0).collect();
    for e in entries.iter_mut() {
        e.split = match (reserved.contains(&e.pack), tainted.contains(&e.group)) {
            (true, _) => Split::Holdout,
            (false, true) => Split::Withheld,
            (false, false) => Split::Dev,
        };
        scan.withheld_from_dev += usize::from(e.split == Split::Withheld);
    }
    reserved
}

impl Corpus {
    /// Counts only: no file or pack names, so it is safe to publish.
    pub fn summary(&self) -> String {
        use std::fmt::Write;
        let mut out = String::new();
        let (w, s) = (&mut out, &self.scan);
        let _ = writeln!(
            w,
            "\n| format | found | decoded | failed | skipped by size |\n|---|---|---|---|---|"
        );
        for (ext, t) in &s.formats {
            let _ = writeln!(
                w,
                "| {ext} | {} | {} | {} | {} |",
                t.found, t.decoded, t.failed, t.skipped_by_size
            );
        }
        let _ = writeln!(w, "\n| decoder error | files |\n|---|---|");
        for (e, n) in &s.errors {
            let _ = writeln!(w, "| {e} | {n} |");
        }
        let _ = writeln!(
            w,
            "\n{} silent, {} too long, {} exact duplicates, {} unreadable folders.",
            s.silent, s.too_long, s.exact_duplicates, s.unreadable_folders
        );
        let _ = writeln!(
            w,
            "{} samples in {} near-duplicate groups (largest {}); {} groups span packs.",
            s.near_duplicates, s.near_duplicate_groups, s.largest_group, s.groups_spanning_packs
        );
        let _ = writeln!(
            w,
            "Scan and decode {:.0} s, near-duplicate search {:.0} s, {} music beds.",
            s.decode_wall_seconds,
            s.group_wall_seconds,
            self.beds.len()
        );
        let _ = writeln!(
            w,
            "\n| split | one-shots | transients | packs | labelled |\n|---|---|---|---|---|"
        );
        for split in [Split::Dev, Split::Holdout, Split::Withheld] {
            let of: Vec<&Entry> = self.entries.iter().filter(|e| e.split == split).collect();
            let count = |c: Category| of.iter().filter(|e| e.category == c).count();
            let packs: HashSet<&str> = of.iter().map(|e| e.pack.as_str()).collect();
            let _ = writeln!(
                w,
                "| {split:?} | {} | {} | {} | {} |",
                count(Category::OneShot),
                count(Category::Transient),
                packs.len(),
                of.iter().filter(|e| e.class.is_some()).count()
            );
        }
        out
    }
}

fn walk(path: &Path, pack: &str, out: &mut Vec<(PathBuf, String)>, unreadable: &mut usize) {
    if path.is_dir() {
        walk_folder(path, pack, out, unreadable);
    } else {
        add_file(path, pack, out);
    }
}

/// Uses the types the folder listing already holds: asking the disk about each
/// file again takes minutes for a large library on a hard disk.
fn walk_folder(path: &Path, pack: &str, out: &mut Vec<(PathBuf, String)>, unreadable: &mut usize) {
    if hidden(path) {
        return;
    }
    let Ok(read) = std::fs::read_dir(path) else {
        *unreadable += 1;
        return;
    };
    for entry in read.flatten() {
        match entry.file_type() {
            Ok(t) if t.is_dir() => walk_folder(&entry.path(), pack, out, unreadable),
            Ok(t) if t.is_file() => add_file(&entry.path(), pack, out),
            // Links are not followed: a library may link back into itself.
            _ => {}
        }
    }
}

/// macOS archives carry "._name.wav" resource forks that are not audio.
fn hidden(path: &Path) -> bool {
    path.file_name()
        .is_some_and(|n| n.to_string_lossy().starts_with('.'))
}

fn add_file(path: &Path, pack: &str, out: &mut Vec<(PathBuf, String)>) {
    let known = ["wav", "flac", "mp3", "ogg", "aif", "aiff"];
    if hidden(path) || !known.contains(&extension(path).as_str()) {
        return;
    }
    // The manifest is UTF-8; a name that is not would make it unwritable.
    if path.to_str().is_some() {
        out.push((path.to_owned(), pack.to_owned()));
    } else {
        eprintln!("skip {}: not a Unicode name", path.display());
    }
}

#[cfg(test)]
pub mod tests {
    use super::*;

    pub fn entry(pack: &str, class: &str, group: u32) -> Entry {
        Entry {
            path: PathBuf::from(format!("{pack}/{group}.wav")),
            pack: pack.into(),
            class: Some(class.into()),
            category: Category::OneShot,
            seconds: 0.5,
            pcm_sha256: format!("{:016x}", Rng::new(group as u64).next()),
            split: Split::Dev,
            group,
            audio: Span {
                start: 0,
                len: 0,
                peak: 1.0,
            },
        }
    }

    fn settings(holdout: f32) -> Settings {
        Settings {
            holdout,
            seed: 1,
            transient_below_seconds: 0.05,
            max_seconds: 4.0,
        }
    }

    #[test]
    fn a_near_copy_of_a_reserved_sound_leaves_development() {
        // Ten packs of ten; every pack also holds the same shared recording.
        let mut entries = Vec::new();
        for p in 0..10 {
            let pack = format!("pack{p}");
            entries.extend((1..10).map(|i| entry(&pack, "kick", p * 100 + i)));
            entries.push(entry(&pack, "kick", 9999));
        }
        let mut scan = Scan::default();
        let never = HashSet::from(["pack0".to_owned()]);
        let reserved = split(&mut entries, &settings(0.3), &never, &mut scan);
        assert_eq!(reserved.len(), 3);
        assert!(!reserved.contains("pack0"));
        let groups = |s: Split| -> HashSet<u32> {
            let of = entries.iter().filter(|e| e.split == s);
            of.map(|e| e.group).collect()
        };
        assert!(groups(Split::Dev).is_disjoint(&groups(Split::Holdout)));
        assert_eq!((scan.withheld_from_dev, scan.groups_spanning_packs), (7, 1));
    }

    /// Build a real corpus from generated files and check it end to end.
    #[test]
    fn a_built_corpus_groups_copies_and_returns_the_audio() {
        let dir = std::env::temp_dir().join(format!("punks-bench-corpus-{}", std::process::id()));
        let mut rng = Rng::new(2);
        let hit: Vec<f32> = (0..22_050)
            .map(|i| rng.noise() * (-(i as f32) / 4000.0).exp())
            .collect();
        let other: Vec<f32> = (0..22_050)
            .map(|i| (i as f32 * 0.02).sin() * (-(i as f32) / 4000.0).exp())
            .collect();
        let quiet: Vec<f32> = std::iter::repeat_n(0.0, 500)
            .chain(hit.iter().map(|v| v * 0.3))
            .collect();
        let click = vec![0.9; 400];
        std::fs::create_dir_all(dir.join("A")).unwrap();
        std::fs::create_dir_all(dir.join("B")).unwrap();
        for (name, x) in [
            ("A/kick.wav", &hit),
            ("A/kick copy.wav", &hit),
            ("B/renamed.wav", &quiet),
            ("B/tone.wav", &other),
            ("B/click.wav", &click),
            ("B/silence.wav", &vec![0.0; 1000]),
            ("B/long.wav", &vec![0.5; 44_100 * 5]),
        ] {
            std::fs::write(dir.join(name), crate::listen::wav16(x)).unwrap();
        }
        std::fs::write(dir.join("B/broken.flac"), b"nope").unwrap();
        let out = dir.join("corpus.json");
        build(&packs_in(&dir).unwrap(), settings(0.0), &out).unwrap();
        assert!(
            build(&packs_in(&dir).unwrap(), settings(0.0), &out).is_err(),
            "a frozen corpus must not be redrawn"
        );
        let corpus = Corpus::read(&out).unwrap();
        let find = |name: &str| corpus.entries.iter().find(|e| e.path.ends_with(name));
        let scan = &corpus.scan;
        assert_eq!(
            (scan.exact_duplicates, scan.silent, scan.too_long),
            (1, 1, 1)
        );
        assert_eq!(scan.formats["flac"].failed, 1);
        assert_eq!(corpus.entries.len(), 4);
        let (a, b) = (find("B/renamed.wav").unwrap(), find("B/tone.wav").unwrap());
        // "kick copy.wav" sorts first, so it is the kept one of the pair.
        let kept = find("A/kick copy.wav").unwrap();
        assert_eq!(kept.group, a.group);
        assert_ne!(kept.group, b.group);
        assert_eq!(find("B/click.wav").unwrap().category, Category::Transient);
        let x = Pcm::open(&out).unwrap().load(kept.audio).unwrap();
        assert!(best_correlation(&x, &hit, 50) > 0.999);
        assert!((peak(&x) - peak(&hit)).abs() < 1e-3);
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn library_subfolders_become_packs() {
        let dir = std::env::temp_dir().join(format!("punks-bench-{}", std::process::id()));
        std::fs::create_dir_all(dir.join("KitA/kicks")).unwrap();
        for f in ["KitA/kicks/a.wav", "KitA/._a.wav", "loose.WAV", "notes.txt"] {
            std::fs::write(dir.join(f), b"").unwrap();
        }
        let mut found = Vec::new();
        for (root, pack) in packs_in(&dir).unwrap() {
            walk(&root, &pack, &mut found, &mut 0);
        }
        let mut packs: Vec<_> = found.into_iter().map(|(_, p)| p).collect();
        packs.sort();
        let loose = pack_name(&dir);
        std::fs::remove_dir_all(&dir).unwrap();
        assert_eq!(packs, ["KitA".to_owned(), loose]);
    }
}
