use caliber_ffi::*;
use punks_core::{
    clock_ns, FileEntry, Lens, ListFilter, MatchPart, PlayClock, PlaybackStatus, PunksConfig,
    SampleBrowser, SearchStage, Settings, SimilarStatus, Thumbnail, SUPPORTED_EXTENSIONS,
};
use serde::{Deserialize, Serialize};
use std::{
    collections::HashMap,
    panic::{catch_unwind, AssertUnwindSafe},
    path::{Component, Path, PathBuf},
    sync::{Arc, Condvar, Mutex},
    thread::JoinHandle,
    time::{Duration, Instant},
};

pub const PROTOCOL: u32 = 1;
/// How far, in seconds, the sound may be from where the last published note of
/// it says. Buffers are not noted more exactly than about this.
const CLOCK_SLACK: f64 = 0.02;
pub const MAX_COMMAND: usize = 16 * 1024;
pub const MAX_RESOURCE: usize = 1024 * 1024;
pub const WINDOW: usize = 128;
const MAX_WAVEFORM_PEAKS: usize = 65_536;
/// Thumbnails arriving in a batch republish the entry window at most this often.
const THUMBNAIL_INTERVAL: Duration = Duration::from_millis(100);
#[derive(Default)]
struct Signal {
    state: Mutex<(bool, bool)>,
    changed: Condvar,
}
impl Signal {
    fn notify(&self) {
        let mut s = self.state.lock().unwrap_or_else(|e| e.into_inner());
        s.1 = true;
        self.changed.notify_one();
    }
    fn stop(&self) {
        let mut s = self.state.lock().unwrap_or_else(|e| e.into_inner());
        s.0 = true;
        self.changed.notify_one();
    }
    fn wait(&self, active: bool) -> bool {
        let mut s = self.state.lock().unwrap_or_else(|e| e.into_inner());
        while !s.0 && !s.1 {
            if active {
                s = self
                    .changed
                    .wait_timeout(s, Duration::from_millis(33))
                    .unwrap_or_else(|e| e.into_inner())
                    .0;
                break;
            } else {
                s = self.changed.wait(s).unwrap_or_else(|e| e.into_inner());
            }
        }
        s.1 = false;
        !s.0
    }
}
#[repr(C)]
pub struct PunksSession {
    context: *mut CaliberContext,
    signal: Arc<Signal>,
    worker: Option<JoinHandle<()>>,
    stopped: bool,
}
// CaliberContext is Send+Sync; the session retains it until its worker and the
// caller-owned wake waiter are joined. No other operation may race destruction.
#[derive(Clone, Copy)]
struct Transport(*mut CaliberContext);
unsafe impl Send for Transport {}
impl Transport {
    fn state(&self, bytes: &[u8]) -> Result<u64, CaliberStatus> {
        let mut revision = 0;
        let status = unsafe {
            caliber_context_publish_state(
                self.0,
                PROTOCOL,
                bytes.as_ptr(),
                bytes.len(),
                &mut revision,
            )
        };
        if status == CaliberStatus::Ok {
            Ok(revision)
        } else {
            Err(status)
        }
    }
    fn resource(&self, bytes: &[u8]) -> Result<Resource, CaliberStatus> {
        let mut r = Resource::default();
        let status = unsafe {
            caliber_context_publish_resource(
                self.0,
                bytes.as_ptr(),
                bytes.len(),
                &mut r.id,
                &mut r.generation,
            )
        };
        if status == CaliberStatus::Ok {
            Ok(r)
        } else {
            Err(status)
        }
    }
    fn retire(&self, r: Resource) {
        if r.id != 0 {
            unsafe { caliber_context_release_resource(self.0, r.id, r.generation) };
        }
    }
    fn take(&self, bytes: &mut [u8]) -> Result<usize, CaliberStatus> {
        let mut len = 0;
        let status = unsafe {
            caliber_context_take_command(self.0, bytes.as_mut_ptr(), bytes.len(), &mut len)
        };
        if status == CaliberStatus::Ok {
            Ok(len)
        } else {
            Err(status)
        }
    }
}
fn guarded(f: impl FnOnce() -> CaliberStatus) -> CaliberStatus {
    catch_unwind(AssertUnwindSafe(f)).unwrap_or(CaliberStatus::Internal)
}
/// Now, on the clock of `Playback::heard_at`, in nanoseconds.
#[no_mangle]
pub extern "C" fn punks_clock_ns() -> i64 {
    clock_ns()
}

/// Flags: 1 disables audio; 2 disables persisted configuration restoration.
/// The frontend owns exactly one Caliber wake waiter and joins it after stop,
/// before destroy. The returned transport is borrowed from this session.
///
/// # Safety
/// `out` and `out_context` must be valid, aligned, writable pointers to storage
/// for their respective pointer types. They must not overlap.
#[no_mangle]
pub unsafe extern "C" fn punks_create(
    version: u32,
    flags: u32,
    out: *mut *mut PunksSession,
    out_context: *mut *mut CaliberContext,
) -> CaliberStatus {
    guarded(|| {
        if out.is_null() || out_context.is_null() || flags & !3 != 0 {
            return CaliberStatus::InvalidArgument;
        }
        if version != PROTOCOL {
            return CaliberStatus::UnsupportedVersion;
        }
        let config = CaliberContextConfig {
            max_command_bytes: MAX_COMMAND,
            max_publication_bytes: 64 * 1024,
            max_resource_bytes: 1024 * 1024,
            // Five current, five fresh, and four kept for a reader that is behind.
            max_resources: 14,
            max_pending_commands: 64,
            ..Default::default()
        };
        let mut context = std::ptr::null_mut();
        let status = unsafe { caliber_context_create(&config, &mut context) };
        if status != CaliberStatus::Ok {
            return status;
        }
        let signal = Arc::new(Signal::default());
        let control = signal.clone();
        let transport = Transport(context);
        let worker = std::thread::Builder::new()
            .name("punks-control".into())
            .spawn(move || {
                let result = catch_unwind(AssertUnwindSafe(|| run(transport, control, flags)));
                if result.is_err() {
                    let _ = transport
                        .state(br#"{"v":1,"ready":false,"error":"Backend worker failed"}"#);
                }
            });
        let worker = match worker {
            Ok(w) => w,
            Err(_) => {
                unsafe { caliber_context_destroy(context) };
                return CaliberStatus::Internal;
            }
        };
        let session = Box::new(PunksSession {
            context,
            signal,
            worker: Some(worker),
            stopped: false,
        });
        unsafe {
            *out_context = context;
            *out = Box::into_raw(session)
        };
        CaliberStatus::Ok
    })
}
/// Dispatch copies bytes through Caliber, then signals the backend owner.
///
/// # Safety
/// `session` must be a live pointer returned by [`punks_create`], with no
/// concurrent stop or destroy. When `len` is nonzero, `data` must point to at
/// least `len` readable bytes. A null `data` pointer is accepted only for a
/// zero-length message.
#[no_mangle]
pub unsafe extern "C" fn punks_dispatch(
    session: *const PunksSession,
    data: *const u8,
    len: usize,
) -> CaliberStatus {
    guarded(|| {
        if session.is_null() {
            return CaliberStatus::InvalidArgument;
        }
        let s = unsafe { &*session };
        if s.stopped {
            return CaliberStatus::Stopped;
        }
        let status = unsafe { caliber_context_dispatch(s.context, data, len) };
        if status == CaliberStatus::Ok {
            s.signal.notify();
        }
        status
    })
}
/// Stops/joins all Rust work, then permanently stops the Caliber wake waiter.
///
/// # Safety
/// `session` must be a live pointer returned by [`punks_create`]. The caller
/// must prevent concurrent dispatch and destroy calls for the duration.
#[no_mangle]
pub unsafe extern "C" fn punks_stop(session: *mut PunksSession) -> CaliberStatus {
    guarded(|| {
        if session.is_null() {
            return CaliberStatus::InvalidArgument;
        }
        let s = unsafe { &mut *session };
        if !s.stopped {
            s.signal.stop();
            if let Some(w) = s.worker.take() {
                let _ = w.join();
            }
            s.stopped = true;
        }
        unsafe { caliber_context_stop_wake_waiters(s.context) }
    })
}
/// Caller must stop and join its foreign waiter and cease transport calls first.
/// Caliber state/resource leases remain releasable after destruction.
///
/// # Safety
/// `session` must be a live, stopped pointer returned by [`punks_create`]. No
/// call may still access the session or its Caliber context, and all foreign
/// wake waiters must already be joined. The pointer must not be used again.
#[no_mangle]
pub unsafe extern "C" fn punks_destroy(session: *mut PunksSession) -> CaliberStatus {
    guarded(|| {
        if session.is_null() {
            return CaliberStatus::InvalidArgument;
        }
        if !unsafe { &*session }.stopped {
            return CaliberStatus::Unavailable;
        }
        let s = unsafe { Box::from_raw(session) };
        unsafe { caliber_context_destroy(s.context) };
        CaliberStatus::Ok
    })
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Command {
    v: u32,
    op: String,
    #[serde(default)]
    path: String,
    #[serde(default)]
    query: String,
    #[serde(default)]
    id: String,
    #[serde(default)]
    index: usize,
    #[serde(default)]
    listing_revision: u64,
    #[serde(default)]
    offset: usize,
    #[serde(default)]
    delta: i32,
    #[serde(default)]
    seconds: f64,
    #[serde(default)]
    waveform: Resource,
    #[serde(default)]
    value: f32,
    #[serde(default)]
    audition: bool,
    #[serde(default)]
    request_id: u64,
    #[serde(default)]
    tab_id: u64,
    #[serde(default)]
    tab_target_id: u64,
    #[serde(default)]
    after: bool,
    #[serde(default)]
    part: MatchPart,
    #[serde(default)]
    kinds: Vec<String>,
    #[serde(default)]
    min_seconds: f64,
    #[serde(default)]
    max_seconds: f64,
    #[serde(default)]
    picks: Vec<usize>,
    #[serde(default)]
    lens: Lens,
    #[serde(default)]
    settings: Option<Settings>,
}
#[derive(Clone, Copy, Default, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct Resource {
    pub id: u64,
    pub generation: u64,
}
#[derive(Default, Debug, Serialize, Deserialize, Clone)]
pub struct Entry {
    pub id: String,
    pub index: usize,
    pub name: String,
    pub path: String,
    pub format: String,
    pub size: u64,
    pub directory: bool,
    /// Similar sounds only: the folder within the library, and the length of
    /// the sounding part.
    #[serde(default)]
    pub folder: String,
    #[serde(default)]
    pub active_ms: f64,
    /// The share of the others found that have less of each quality, in the order of
    /// [`Lens::leans`]. Empty until it is measured.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub standing: Vec<f32>,
    #[serde(default)]
    pub favorite: bool,
    /// Rows of the entry window only. Absent while being computed; empty when
    /// there is no waveform to draw; else [`punks_core::thumbs::BUCKETS`] levels, two hex
    /// digits each.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub thumbnail: Option<String>,
    /// Length of the whole file, when known.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub seconds: Option<f64>,
}
#[derive(Debug, Serialize, Deserialize)]
pub struct EntryWindow {
    pub v: u32,
    pub listing_revision: u64,
    pub offset: usize,
    pub total: usize,
    pub entries: Vec<Entry>,
}
#[derive(Debug, Serialize, Deserialize)]
pub struct FolderWindow {
    pub v: u32,
    pub listing_revision: u64,
    pub offset: usize,
    pub total: usize,
    pub entries: Vec<Entry>,
}
#[derive(Serialize)]
struct EntryWindowBytes<'a> {
    v: u32,
    listing_revision: u64,
    offset: usize,
    total: usize,
    entries: &'a [Entry],
}
fn encode_window(
    revision: u64,
    offset: usize,
    total: usize,
    rows: &mut Vec<Entry>,
) -> Result<Vec<u8>, CaliberStatus> {
    loop {
        let bytes = serde_json::to_vec(&EntryWindowBytes {
            v: PROTOCOL,
            listing_revision: revision,
            offset,
            total,
            entries: rows,
        })
        .map_err(|_| CaliberStatus::Internal)?;
        if bytes.len() <= MAX_RESOURCE {
            return Ok(bytes);
        }
        if rows.pop().is_none() {
            return Err(CaliberStatus::LimitExceeded);
        }
    }
}
fn encode_folder_window(
    revision: u64,
    offset: usize,
    total: usize,
    rows: &mut Vec<Entry>,
) -> Result<Vec<u8>, CaliberStatus> {
    loop {
        let bytes = serde_json::to_vec(&EntryWindowBytes {
            v: PROTOCOL,
            listing_revision: revision,
            offset,
            total,
            entries: rows,
        })
        .map_err(|_| CaliberStatus::Internal)?;
        if bytes.len() <= MAX_RESOURCE {
            return Ok(bytes);
        }
        if rows.pop().is_none() {
            return Err(CaliberStatus::LimitExceeded);
        }
    }
}
#[derive(Default, Debug, Serialize, Deserialize)]
pub struct Playback {
    pub status: String,
    pub file: String,
    pub position: f64,
    pub duration: f64,
    /// Of the file, in Hz; 0 until it has been read.
    pub sample_rate: u32,
    /// Where in the file the sound is, in seconds. Both 0 when unknown.
    #[serde(default)]
    pub sound_start: f64,
    #[serde(default)]
    pub sound_end: f64,
    /// While it plays, when `position` is heard, on the clock of
    /// `punks_clock_ns`; else 0. It goes on from there by itself, up to
    /// `play_end`, and again from `play_start` if it repeats. Nothing is
    /// published while that holds.
    #[serde(default)]
    pub heard_at: i64,
    #[serde(default)]
    pub play_start: f64,
    #[serde(default)]
    pub play_end: f64,
    #[serde(default)]
    pub repeats: bool,
}
#[derive(Debug, Serialize, Deserialize)]
pub struct State {
    pub v: u32,
    pub ready: bool,
    pub directory: String,
    pub can_navigate_up: bool,
    pub can_go_back: bool,
    pub can_go_forward: bool,
    /// Whether the favorites are listed in place of the folder.
    pub favorites_listed: bool,
    pub favorite_count: usize,
    pub query: String,
    pub searching: bool,
    pub listing_revision: u64,
    pub total: usize,
    pub offset: usize,
    pub count: usize,
    pub entries: Resource,
    pub folders: Resource,
    pub folder_count: usize,
    pub folder_offset: usize,
    pub breadcrumbs: Vec<String>,
    pub tabs: Vec<TabView>,
    pub active_tab: u64,
    pub selected_index: i64,
    pub selected: Entry,
    pub playback: Playback,
    pub volume: f32,
    pub audio_available: bool,
    pub audio_error: String,
    pub error: String,
    /// The sound `error` is about, when it could not be loaded.
    pub error_file: String,
    pub scanning: bool,
    pub scan_done: usize,
    pub scan_total: usize,
    pub command_sequence: u64,
    pub last_request_id: u64,
    pub waveform_file: String,
    pub waveform_start: f64,
    pub waveform_duration: f64,
    pub waveform: Resource,
    pub similar: Similar,
    pub indexing: Indexing,
    pub filter: Filter,
    pub settings: Settings,
}

/// What narrows the active tab's folder, favorites or search by name.
#[derive(Default, Debug, Serialize, Deserialize)]
pub struct Filter {
    /// Extensions kept. Empty keeps every kind.
    pub kinds: Vec<String>,
    /// The lengths kept: from the first, and below the second unless that is 0.
    pub min_seconds: f64,
    pub max_seconds: f64,
    /// The kinds there are to choose from here, and any that are chosen.
    pub available: Vec<String>,
    /// How far lengths have been read; both 0 when there are none to read.
    pub done: usize,
    pub total: usize,
}

/// The active tab's search by sound.
#[derive(Default, Debug, Serialize, Deserialize)]
pub struct Similar {
    /// Empty when there is none, else `searching`, `ready`, `not_indexed` or
    /// `failed`.
    pub status: String,
    /// Whether the listing is its results. It is from the moment the search is asked
    /// for: empty at first, or the previous results when it went on from others.
    pub listed: bool,
    /// What it is doing: `finding`, `opening` the index, or `measuring` files, also
    /// while the results are listed. Empty when it is done or waits for an index.
    pub stage: String,
    /// While measuring, how many files are done, of how many.
    pub measured: usize,
    pub missing: usize,
    pub reference: String,
    pub part: MatchPart,
    /// Why it failed.
    pub message: String,
    /// The folder searched, or the one that has to be indexed first.
    pub library: String,
    /// Peaks of the reference, as a waveform resource.
    pub waveform: Resource,
    /// Where the listed sounds lie by how they start and fade: a [`SoundMap`].
    pub map: Resource,
    pub reference_shape: Option<MapShape>,
    /// Whether there is a sound searched with before this one, or after it.
    pub can_go_back: bool,
    pub can_go_forward: bool,
    /// How many were found, and how many of them the person picked, which are then
    /// the only ones listed. 0 when nothing is picked.
    pub found: usize,
    pub picked: usize,
    /// How many of those picked are favorites.
    pub picked_favorites: usize,
    /// What orders the list, all at rest when it is closest first, and the ones kept.
    pub lens: Lens,
    pub lenses: Vec<Lens>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct MapShape {
    pub attack_ms: f64,
    pub tail_ms: f64,
    /// Length of the sounding part.
    pub active_ms: f64,
    /// The power-weighted mean frequency, and the share of power below 200 Hz.
    pub brightness_hz: f64,
    pub low: f64,
    /// The largest sample, and the mean power of the sounding part, in dB relative to
    /// full scale.
    pub peak_db: f64,
    pub level_db: f64,
    /// From a tone, 0, to noise, 1, and how many times it starts.
    pub noise: f64,
    pub hits: u32,
    pub levels: Vec<u8>,
}

/// Every listed sound whose shape is known, closest first.
#[derive(Debug, Serialize, Deserialize)]
pub struct SoundMap {
    pub v: u32,
    pub listing_revision: u64,
    pub points: Vec<MapPoint>,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct MapPoint {
    /// Its row, or -1 while only other sounds are listed.
    pub index: i64,
    /// Its place among the sounds found, closest first.
    pub rank: usize,
    pub id: String,
    pub name: String,
    pub path: String,
    #[serde(flatten)]
    pub shape: MapShape,
}

/// Preparing a library for search by sound.
#[derive(Default, Debug, Serialize, Deserialize)]
pub struct Indexing {
    pub active: bool,
    pub library: String,
    pub done: usize,
    /// 0 while files are still being listed.
    pub total: usize,
    /// The last run, once finished: what can be searched and what was left out.
    pub report: Option<IndexSummary>,
    /// Files of the current library that are new, changed or removed since it
    /// was indexed. `index_sounds` brings it up to date.
    pub stale_files: usize,
    /// Whether the current library has an index at all.
    pub indexed: bool,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct IndexSummary {
    pub library: String,
    pub sounds: usize,
    pub too_long: usize,
    pub skipped: usize,
    pub failed: usize,
    /// The first of the files that could not be read, once `index_report` asked
    /// for them. Paths are relative to the library.
    #[serde(default)]
    pub unreadable: Vec<Unreadable>,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct Unreadable {
    pub path: String,
    pub why: String,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct WaveformWindow {
    pub v: u32,
    pub analysis_version: u32,
    pub channel_policy: String,
    pub file: String,
    pub start: f64,
    pub duration: f64,
    pub peak_resolution: u32,
    pub peaks: Vec<[i16; 2]>,
}
#[derive(Debug, Serialize, Deserialize)]
pub struct TabView {
    pub id: u64,
    pub title: String,
    /// What tells it from another tab of the same name: the shortest part of the
    /// path above it that does. Empty where the name is enough.
    pub parent: String,
    pub path: String,
}

/// The `parent` of each tab, from their folders in tab order. Names that differ
/// only in case count as the same; tabs of one folder cannot be told apart.
fn tab_parents(paths: &[Option<&Path>]) -> Vec<String> {
    let parts: Vec<Vec<String>> = paths
        .iter()
        .map(|path| {
            path.map(|path| {
                path.components()
                    .rev()
                    .filter(|part| !matches!(part, Component::RootDir))
                    .map(|part| part.as_os_str().to_string_lossy().into_owned())
                    .collect()
            })
            .unwrap_or_default()
        })
        .collect();
    let folded: Vec<Vec<String>> = parts
        .iter()
        .map(|parts| parts.iter().map(|part| part.to_lowercase()).collect())
        .collect();
    folded
        .iter()
        .enumerate()
        .map(|(index, own)| {
            let others: Vec<&Vec<String>> = folded
                .iter()
                .filter(|other| !own.is_empty() && *other != own && other.first() == own.first())
                .collect();
            if others.is_empty() {
                return String::new();
            }
            // One folder's name if one will do, and else as many as it takes.
            if let Some(level) = (1..own.len()).find(|&level| {
                others
                    .iter()
                    .all(|other| other.get(level) != own.get(level))
            }) {
                return parts[index][level].clone();
            }
            let levels = (1..own.len())
                .find(|&level| {
                    others
                        .iter()
                        .all(|other| other.get(..=level) != own.get(..=level))
                })
                .unwrap_or(own.len() - 1);
            let mut names = parts[index][1..=levels].to_vec();
            names.reverse();
            names.join("/")
        })
        .collect()
}
fn text(s: &str, max: usize) -> String {
    let mut n = s.len().min(max);
    while !s.is_char_boundary(n) {
        n -= 1;
    }
    s[..n].to_owned()
}
fn listed(b: &SampleBrowser, e: &FileEntry, index: usize) -> Entry {
    let mut row = entry(b, e, index);
    if let Some(sound) = b.similar_rows().and_then(|rows| rows.get(index)) {
        row.folder = text(&sound.folder, 1024);
        row.active_ms = sound.active_ms;
        let standing = sound.standing.iter().flatten();
        row.standing = standing.map(|v| (v * 1000.0).round() / 1000.0).collect();
    }
    row
}
fn entry(b: &SampleBrowser, e: &FileEntry, index: usize) -> Entry {
    Entry {
        id: b.asset_identity(&e.path),
        index,
        name: text(&e.name, 1024),
        path: text(&e.path.to_string_lossy(), 4096),
        format: e.extension.clone(),
        size: e.size_bytes,
        directory: e.is_directory,
        favorite: b.is_favorite(&e.path),
        ..Entry::default()
    }
}
fn kinds_listed(b: &SampleBrowser) -> Vec<String> {
    let files = || b.listing().iter().filter(|e| !e.is_directory);
    SUPPORTED_EXTENSIONS
        .iter()
        .filter(|kind| files().any(|e| e.extension == **kind))
        .map(|kind| kind.to_string())
        .collect()
}
fn filter_state(b: &SampleBrowser, listed: &[String]) -> Filter {
    let filter = b.filter();
    let (min, max) = filter.seconds.unwrap_or_default();
    let (done, total) = b.filter_progress().unwrap_or_default();
    Filter {
        min_seconds: min,
        max_seconds: if max.is_finite() { max } else { 0.0 },
        available: SUPPORTED_EXTENSIONS
            .iter()
            .map(|kind| kind.to_string())
            .filter(|kind| listed.contains(kind) || filter.kinds.contains(kind))
            .collect(),
        kinds: filter.kinds.clone(),
        done,
        total,
    }
}
fn map_shape(s: &punks_core::Shape, active_ms: f64) -> MapShape {
    MapShape {
        active_ms,
        brightness_hz: s.brightness_hz,
        low: s.low,
        peak_db: s.peak_db,
        level_db: s.level_db,
        noise: s.noise,
        hits: s.hits,
        attack_ms: s.attack_ms,
        tail_ms: s.tail_ms,
        levels: s.levels.clone(),
    }
}
fn thumbnail(row: &mut Entry, found: Option<Thumbnail>) {
    let Some(found) = found else { return };
    let levels = found.levels.iter().flatten();
    row.thumbnail = Some(levels.map(|v| format!("{v:02x}")).collect());
    row.seconds = found.seconds;
}
fn path_text(path: &Path) -> String {
    text(&path.to_string_lossy(), 4096)
}
fn quantize(peaks: &[(f32, f32)]) -> Vec<[i16; 2]> {
    let level = |v: f32| (v.clamp(-1.0, 1.0) * i16::MAX as f32).round() as i16;
    peaks
        .iter()
        .take(MAX_WAVEFORM_PEAKS)
        .map(|&(low, high)| [level(low), level(high)])
        .collect()
}
/// As many unreadable files as fit well within a state.
fn unreadable(root: &Path, failed: &[(PathBuf, String)]) -> Vec<Unreadable> {
    let mut room = 24 * 1024_usize;
    failed
        .iter()
        .map(|(path, why)| Unreadable {
            path: text(
                &path.strip_prefix(root).unwrap_or(path).to_string_lossy(),
                1024,
            ),
            why: text(why, 160),
        })
        .take_while(|file| {
            // JSON quotes and names each field, and may double a backslash.
            let size = 2 * file.path.len() + file.why.len() + 32;
            let fits = size <= room;
            room = room.saturating_sub(size);
            fits
        })
        .collect()
}
/// An audio file named by the frontend, or why it is not one.
fn audio_file(path: &str) -> Result<PathBuf, String> {
    let path = Path::new(path)
        .canonicalize()
        .map_err(|e| format!("open dropped audio file: {e}"))?;
    if !path.is_file() {
        return Err("Dropped path is not a file".into());
    }
    let extension = path
        .extension()
        .and_then(std::ffi::OsStr::to_str)
        .map(str::to_ascii_lowercase)
        .unwrap_or_default();
    if !SUPPORTED_EXTENSIONS.contains(&extension.as_str()) {
        return Err(format!(
            "Unsupported audio file type; use {}",
            SUPPORTED_EXTENSIONS
                .iter()
                .map(|extension| extension.to_ascii_uppercase())
                .collect::<Vec<_>>()
                .join(", ")
        ));
    }
    Ok(path)
}
#[derive(Default)]
struct Publication {
    /// The last published playback was playing or loading. Asking the engine
    /// instead would miss a sound that ended since, and leave it "playing".
    moving: bool,
    /// The last published note of what is heard when, and of which file.
    clock: Option<(String, PlayClock)>,
    window_key: String,
    epoch: u64,
    key: String,
    offset: usize,
    resource: Resource,
    count: usize,
    old: Vec<Resource>,
    last: Vec<u8>,
    sequence: u64,
    request: u64,
    error: String,
    folder_window_key: String,
    folder_offset: usize,
    folder_resource: Resource,
    folder_count: usize,
    tab_ids: Vec<u64>,
    tab_offsets: HashMap<u64, usize>,
    next_tab_id: u64,
    active_tab_id: u64,
    waveform_resource: Resource,
    waveform_key: Option<(String, u64, u64, usize, usize)>,
    reference_resource: Resource,
    reference_key: Option<(String, usize)>,
    map_resource: Resource,
    map_key: Option<(u64, (u64, bool, u32, u32))>,
    favorites_revision: u64,
    /// The kinds of file in the listing, and the epoch they were gathered in.
    kinds: (u64, Vec<String>),
    thumbnail_version: u64,
    thumbnails_sent: Option<Instant>,
    settings: Settings,
    /// Whether the files that could not be read are listed.
    list_unreadable: bool,
    /// Whether similar sounds cover the active tab, and by tab, what they cover
    /// and where its window was.
    covered: bool,
    beneath: HashMap<u64, (String, usize)>,
    browsed: String,
}
impl Publication {
    fn active_tab(&self, b: &SampleBrowser) -> u64 {
        self.tab_ids.get(b.active_tab()).copied().unwrap_or(0)
    }
    fn sync_tabs(&mut self, b: &SampleBrowser) {
        if self.next_tab_id == 0 {
            self.next_tab_id = 1;
        }
        while self.tab_ids.len() < b.tab_count() {
            let id = self.next_tab_id;
            self.next_tab_id = self.next_tab_id.wrapping_add(1).max(1);
            self.tab_ids.push(id);
        }
        while self.tab_ids.len() > b.tab_count() {
            if let Some(id) = self.tab_ids.pop() {
                self.tab_offsets.remove(&id);
            }
        }
    }
    fn key(&self, b: &SampleBrowser) -> String {
        format!(
            "{}:{:?}:{}:{}:{}:{}:{:?}:{}:{}",
            self.active_tab(b),
            b.current_directory(),
            b.browse_revision(),
            // Similar sounds cover a search, whatever becomes of it meanwhile.
            b.similar_rows().map_or(b.search_revision(), |_| 0),
            b.search_query(),
            b.is_in_search_mode(),
            b.similar().map(|s| s.revision()),
            b.favorites_listed(),
            b.filter_revision().unwrap_or(b.rows().len() as u64)
        )
    }
    /// What a tab lists apart from any search by sound. Reading the same folder
    /// again does not make it another.
    fn browsed(b: &SampleBrowser) -> String {
        format!(
            "{:?}:{}:{}:{}",
            b.current_directory(),
            b.is_in_search_mode(),
            b.search_query(),
            b.favorites_listed()
        )
    }
    fn refresh(&mut self, b: &SampleBrowser) {
        self.sync_tabs(b);
        let active_tab = self.active_tab(b);
        let covers = b.similar_rows().is_some();
        let same_tab = active_tab == self.active_tab_id;
        if covers && !(same_tab && self.covered) && !self.beneath.contains_key(&active_tab) {
            self.beneath
                .insert(active_tab, (Self::browsed(b), self.offset));
        }
        let browsed = Self::browsed(b);
        let place = if covers {
            None
        } else {
            let beneath = self.beneath.remove(&active_tab);
            beneath
                .or_else(|| {
                    (!self.covered).then(|| (std::mem::take(&mut self.browsed), self.offset))
                })
                .filter(|(what, _)| *what == browsed)
        };
        self.covered = covers;
        self.browsed = browsed;
        let key = self.key(b);
        if key != self.key {
            if active_tab != self.active_tab_id {
                self.offset = self.tab_offsets.get(&active_tab).copied().unwrap_or(0);
            } else {
                self.offset = place.map_or(0, |(_, offset)| offset);
            }
            self.folder_offset = 0;
            self.active_tab_id = active_tab;
            self.key = key;
            self.epoch = self.epoch.wrapping_add(1);
            self.last.clear();
        }
    }
    fn publish(&mut self, t: Transport, b: &SampleBrowser) -> Result<(), CaliberStatus> {
        self.refresh(b);
        if self.kinds.0 != self.epoch {
            self.kinds = (self.epoch, kinds_listed(b));
        }
        let data = b.rows();
        self.offset = self.offset.min(data.len().saturating_sub(1));
        self.tab_offsets.insert(self.active_tab(b), self.offset);
        // Rows can be added at the end of a listing without making it another.
        let window_key = format!("{}:{}:{}", self.epoch, self.offset, data.len());
        // The resource is replaced only when the listing or requested window changes.
        let new_window = self.resource.id == 0 || self.old_window_key() != window_key;
        if new_window {
            b.request_thumbnails(self.offset, WINDOW);
        }
        // Read in this order: nothing pending means the version is final.
        let thumbnails_pending = b.thumbnails_pending();
        let thumbnail_version = b.thumbnail_version();
        let thumbnails_due = thumbnail_version != self.thumbnail_version
            && (!thumbnails_pending
                || self
                    .thumbnails_sent
                    .is_none_or(|t| t.elapsed() >= THUMBNAIL_INTERVAL));
        let mut fresh = None;
        let favorites_changed = b.favorites_revision() != self.favorites_revision;
        if new_window || thumbnails_due || favorites_changed {
            let mut rows = data
                .iter()
                .enumerate()
                .skip(self.offset)
                .take(WINDOW)
                .map(|(i, e)| {
                    let mut row = listed(b, e, i);
                    if !e.is_directory {
                        thumbnail(&mut row, b.thumbnail(&e.path));
                    }
                    row
                })
                .collect::<Vec<_>>();
            let bytes = encode_window(self.epoch, self.offset, data.len(), &mut rows)?;
            self.count = rows.len();
            fresh = Some(t.resource(&bytes)?);
        }
        // The sidebar remains a navigation surface while a recursive search
        // is active, so derive child folders from the underlying directory
        // listing rather than the current search projection.
        let all_folders = b
            .entries()
            .iter()
            .enumerate()
            .filter(|(_, item)| item.is_directory)
            .collect::<Vec<_>>();
        self.folder_count = all_folders.len();
        self.folder_offset = self.folder_offset.min(self.folder_count.saturating_sub(1));
        let folder_window_key = format!("{}:{}", self.epoch, self.folder_offset);
        let needs_folder_resource =
            self.folder_resource.id == 0 || self.folder_window_key != folder_window_key;
        let mut fresh_folders = None;
        if needs_folder_resource {
            let mut rows = all_folders
                .iter()
                .skip(self.folder_offset)
                .take(WINDOW)
                .map(|(index, item)| entry(b, item, *index))
                .collect::<Vec<_>>();
            let bytes =
                encode_folder_window(self.epoch, self.folder_offset, self.folder_count, &mut rows)?;
            fresh_folders = Some(t.resource(&bytes)?);
        }
        let mut playback = Playback {
            status: "idle".into(),
            ..Default::default()
        };
        match b.playback_status() {
            PlaybackStatus::Idle => {}
            PlaybackStatus::Loading { file } => {
                playback.status = "loading".into();
                playback.file = text(&file.to_string_lossy(), 4096);
            }
            PlaybackStatus::Playing {
                file,
                position,
                duration,
            } => {
                playback.status = "playing".into();
                playback.file = text(&file.to_string_lossy(), 4096);
                playback.position = position.as_secs_f64();
                playback.duration = duration.as_secs_f64();
            }
            PlaybackStatus::Paused {
                file,
                position,
                duration,
            } => {
                playback.status = "paused".into();
                playback.file = text(&file.to_string_lossy(), 4096);
                playback.position = position.as_secs_f64();
                playback.duration = duration.as_secs_f64();
            }
        }
        self.moving = matches!(playback.status.as_str(), "playing" | "loading");
        self.clock = b
            .play_clock()
            .filter(|_| playback.status == "playing")
            .map(|now| match self.clock.take() {
                Some((file, held)) if file == playback.file && held.foresaw(&now, CLOCK_SLACK) => {
                    (file, held)
                }
                _ => (playback.file.clone(), now),
            });
        if let Some((_, clock)) = &self.clock {
            playback.position = clock.position;
            playback.heard_at = clock.heard_at;
            playback.play_start = clock.first;
            playback.play_end = clock.last;
            playback.repeats = clock.loops;
        }
        if playback.duration == 0.0 {
            playback.duration = b
                .current_track_info()
                .map(|i| i.source_duration.as_secs_f64())
                .unwrap_or(0.0);
        }
        if let Some(track) = b.current_track_info() {
            playback.sample_rate = track.source_sample_rate;
            (playback.sound_start, playback.sound_end) = track.sound.unwrap_or_default();
        }
        let sel = b.selected_row();
        let current = sel
            .and_then(|i| data.get(i).map(|e| listed(b, e, i)))
            .unwrap_or_default();
        let active_tab = self.active_tab(b);
        let folders: Vec<Option<&Path>> = (0..self.tab_ids.len())
            .map(|index| b.tab_directory(index))
            .collect();
        let parents = tab_parents(&folders);
        let tabs = self
            .tab_ids
            .iter()
            .enumerate()
            .map(|(index, id)| TabView {
                id: *id,
                title: text(&b.tab_title(index), 128),
                parent: text(&parents[index], 128),
                path: folders[index]
                    .map(|path| text(&path.to_string_lossy(), 512))
                    .unwrap_or_default(),
            })
            .collect();
        let source_peaks = b.waveform_peaks();
        let peak_resolution = source_peaks
            .map(|peaks| peaks.peaks.len().min(MAX_WAVEFORM_PEAKS))
            .unwrap_or_default();
        let (waveform_start, waveform_duration) = b.waveform_axis().unwrap_or((0.0, 0.0));
        let waveform_file = b
            .current_file()
            .map(|path| text(&path.to_string_lossy(), 4096))
            .unwrap_or_default();
        let waveform_key = (
            waveform_file.clone(),
            waveform_start.to_bits(),
            waveform_duration.to_bits(),
            peak_resolution,
            source_peaks
                .map(|peaks| peaks.peaks.as_ptr() as usize)
                .unwrap_or(0),
        );
        let fresh_waveform = if self.waveform_key.as_ref() != Some(&waveform_key) {
            let waveform_peaks = source_peaks
                .map(|peaks| quantize(&peaks.peaks))
                .unwrap_or_default();
            let waveform_bytes = serde_json::to_vec(&WaveformWindow {
                v: PROTOCOL,
                analysis_version: 4,
                channel_policy: "combined_envelope".into(),
                file: waveform_file.clone(),
                start: waveform_start,
                duration: waveform_duration,
                peak_resolution: peak_resolution as u32,
                peaks: waveform_peaks,
            })
            .map_err(|_| CaliberStatus::Internal)?;
            if waveform_bytes.len() > MAX_RESOURCE {
                return Err(CaliberStatus::Internal);
            }
            Some(t.resource(&waveform_bytes)?)
        } else {
            None
        };
        // Peaks belong to the reference file, so they outlive a change of part.
        let reference = b
            .similar()
            .and_then(|s| Some((s, s.reference_peaks.as_ref()?)));
        let reference_key =
            reference.map(|(s, p)| (path_text(&s.reference), p.peaks.as_ptr() as usize));
        let fresh_reference = match reference {
            Some((s, peaks)) if self.reference_key != reference_key => {
                let bytes = serde_json::to_vec(&WaveformWindow {
                    v: PROTOCOL,
                    analysis_version: 4,
                    channel_policy: "combined_envelope".into(),
                    file: path_text(&s.reference),
                    start: 0.0,
                    duration: s.reference_seconds,
                    peak_resolution: peaks.peaks.len() as u32,
                    peaks: quantize(&peaks.peaks),
                })
                .map_err(|_| CaliberStatus::Internal)?;
                Some(t.resource(&bytes)?)
            }
            _ => None,
        };
        let map_key = b
            .similar()
            .filter(|_| b.similar_rows().is_some())
            .map(|s| (self.epoch, s.shapes_revision()));
        let fresh_map = match b.similar().filter(|_| map_key.is_some()) {
            Some(similar) if self.map_key != map_key => {
                let rows = similar.rows_of_found();
                let point = |(rank, s): (usize, &punks_core::SimilarSound)| {
                    Some(MapPoint {
                        index: rows[rank].map_or(-1, |row| row as i64),
                        rank,
                        id: b.asset_identity(&s.entry.path),
                        name: text(&s.entry.name, 256),
                        path: path_text(&s.entry.path),
                        shape: map_shape(s.shape.as_ref()?, s.active_ms),
                    })
                };
                let bytes = serde_json::to_vec(&SoundMap {
                    v: PROTOCOL,
                    listing_revision: self.epoch,
                    points: similar
                        .found()
                        .iter()
                        .enumerate()
                        .filter_map(point)
                        .collect(),
                })
                .map_err(|_| CaliberStatus::Internal)?;
                Some(t.resource(&bytes)?)
            }
            _ => None,
        };
        let similar = b.similar().map(|s| Similar {
            stage: match (&s.status, s.stage()) {
                (_, SearchStage::Measuring(..)) => "measuring",
                (SimilarStatus::Searching, SearchStage::Opening) => "opening",
                (SimilarStatus::Searching, _) => "finding",
                _ => "",
            }
            .into(),
            measured: match s.stage() {
                SearchStage::Measuring(done, _) => done,
                _ => 0,
            },
            missing: match s.stage() {
                SearchStage::Measuring(_, total) => total,
                _ => 0,
            },
            map: match map_key {
                Some(_) => fresh_map.unwrap_or(self.map_resource),
                None => Resource::default(),
            },
            reference_shape: s
                .reference_shape
                .as_ref()
                .map(|shape| map_shape(shape, s.reference_active_ms)),
            can_go_back: s.can_go_back(),
            can_go_forward: s.can_go_forward(),
            listed: b.similar_rows().is_some(),
            reference: path_text(&s.reference),
            part: s.part,
            message: match &s.status {
                SimilarStatus::Failed(why) => text(why, 1024),
                _ => String::new(),
            },
            status: match &s.status {
                SimilarStatus::Searching => "searching",
                SimilarStatus::Ready => "ready",
                SimilarStatus::NotIndexed => "not_indexed",
                SimilarStatus::Failed(_) => "failed",
            }
            .into(),
            library: path_text(&s.root),
            found: s.found().len(),
            lens: s.lens(),
            lenses: b.lenses().to_vec(),
            picked: s.picked().unwrap_or(0),
            picked_favorites: s.picked().map_or(0, |_| {
                let picked = s.sounds().iter();
                picked.filter(|s| b.is_favorite(&s.entry.path)).count()
            }),
            waveform: match reference {
                Some(_) => fresh_reference.unwrap_or(self.reference_resource),
                None => Resource::default(),
            },
        });
        let running = b.index_progress();
        let indexing = Indexing {
            stale_files: b.stale_files(),
            indexed: b.is_indexed(),
            active: running.is_some(),
            library: running.map(|r| path_text(r.0)).unwrap_or_default(),
            done: running.map(|r| r.1).unwrap_or(0),
            total: running.map(|r| r.2).unwrap_or(0),
            report: b.index_report().map(|(root, report)| {
                let too_long = report.skipped.get("too_long").copied().unwrap_or(0);
                IndexSummary {
                    library: path_text(root),
                    sounds: report.sounds,
                    too_long,
                    skipped: report.skipped.values().sum::<usize>() - too_long,
                    failed: report.failed.len(),
                    unreadable: if self.list_unreadable {
                        unreadable(root, &report.failed)
                    } else {
                        Vec::new()
                    },
                }
            }),
        };
        let progress = b.scan_progress();
        let state = State {
            v: PROTOCOL,
            ready: true,
            directory: b
                .current_directory()
                .map(|p| text(&p.to_string_lossy(), 4096))
                .unwrap_or_default(),
            can_navigate_up: b.can_navigate_up(),
            can_go_back: b.can_go_back(),
            can_go_forward: b.can_go_forward(),
            favorites_listed: b.favorites_listed(),
            favorite_count: b.favorite_count(),
            query: text(b.search_query(), 1024),
            searching: b.is_searching(),
            listing_revision: self.epoch,
            total: data.len(),
            offset: self.offset,
            count: self.count,
            entries: fresh.unwrap_or(self.resource),
            folders: fresh_folders.unwrap_or(self.folder_resource),
            folder_count: self.folder_count,
            folder_offset: self.folder_offset,
            breadcrumbs: b.breadcrumbs().into_iter().map(|s| text(&s, 128)).collect(),
            tabs,
            active_tab,
            selected_index: sel.map(|i| i as i64).unwrap_or(-1),
            selected: current,
            playback,
            volume: b.volume(),
            audio_available: b.audio_available(),
            audio_error: b.audio_error().unwrap_or_default().to_owned(),
            error: text(
                if self.error.is_empty() {
                    b.last_error().unwrap_or_default()
                } else {
                    &self.error
                },
                4096,
            ),
            // `error` is the command's own when there is one, about no file.
            error_file: match b.error_file() {
                Some(file) if self.error.is_empty() => path_text(file),
                _ => String::new(),
            },
            scanning: progress.is_some(),
            scan_done: progress.map(|p| p.0).unwrap_or(0),
            scan_total: progress.map(|p| p.1).unwrap_or(0),
            command_sequence: self.sequence,
            last_request_id: self.request,
            waveform_file,
            waveform_start,
            waveform_duration,
            waveform: fresh_waveform.unwrap_or(self.waveform_resource),
            similar: similar.unwrap_or_default(),
            indexing,
            filter: filter_state(b, &self.kinds.1),
            settings: self.settings.clone(),
        };
        let bytes = serde_json::to_vec(&state).map_err(|_| CaliberStatus::Internal)?;
        if bytes != self.last {
            if let Err(e) = t.state(&bytes) {
                if let Some(r) = fresh {
                    t.retire(r);
                }
                if let Some(r) = fresh_folders {
                    t.retire(r);
                }
                if let Some(r) = fresh_waveform {
                    t.retire(r);
                }
                if let Some(r) = fresh_reference {
                    t.retire(r);
                }
                if let Some(r) = fresh_map {
                    t.retire(r);
                }
                return Err(e);
            }
            self.last = bytes;
        }
        if let Some(r) = fresh {
            if self.resource.id != 0 {
                self.old.push(self.resource);
            }
            self.resource = r;
            self.window_key = window_key;
            self.favorites_revision = b.favorites_revision();
            self.thumbnail_version = thumbnail_version;
            self.thumbnails_sent = Some(Instant::now());
        }
        if let Some(r) = fresh_folders {
            if self.folder_resource.id != 0 {
                self.old.push(self.folder_resource);
            }
            self.folder_resource = r;
            self.folder_window_key = folder_window_key;
        }
        if let Some(r) = fresh_waveform {
            if self.waveform_resource.id != 0 {
                self.old.push(self.waveform_resource);
            }
            self.waveform_resource = r;
            self.waveform_key = Some(waveform_key);
        }
        if let Some(r) = fresh_reference {
            if self.reference_resource.id != 0 {
                self.old.push(self.reference_resource);
            }
            self.reference_resource = r;
            self.reference_key = reference_key;
        }
        if let Some(r) = fresh_map {
            if self.map_resource.id != 0 {
                self.old.push(self.map_resource);
            }
            self.map_resource = r;
            self.map_key = map_key;
        }
        while self.old.len() > 4 {
            t.retire(self.old.remove(0));
        }
        Ok(())
    }
    fn old_window_key(&self) -> String {
        self.window_key.clone()
    }
    fn of_this_listing(&self, revision: u64) -> Result<(), String> {
        if revision == self.epoch {
            return Ok(());
        }
        let now = self.epoch;
        Err(format!("Stale listing revision {revision} (current {now})"))
    }
    fn apply(&mut self, b: &mut SampleBrowser, c: Command) -> Result<(), String> {
        self.request = c.request_id;
        if c.v != PROTOCOL {
            return Err(format!("Unsupported Punks protocol {}", c.v));
        }
        if c.path.len() > 4096 || c.query.len() > 1024 || c.id.len() > 8192 {
            return Err("Command field exceeds protocol limit".into());
        }
        self.refresh(b);
        let tab_management = matches!(
            c.op.as_str(),
            "tab_new" | "tab_close" | "tab_switch" | "tab_reorder"
        );
        if !tab_management && c.tab_id != 0 && c.tab_id != self.active_tab(b) {
            return Err("Command belongs to an inactive tab".into());
        }
        match c.op.as_str() {
            "open" => {
                let path = Path::new(&c.path)
                    .canonicalize()
                    .map_err(|e| e.to_string())?;
                b.open_directory(&path).map_err(|e| e.to_string())?;
            }
            "play_file" => b.play_file(&audio_file(&c.path)?),
            "reveal" => {
                b.reveal(&audio_file(&c.path)?).map_err(|e| e.to_string())?;
                let offset = b.selected_row().unwrap_or(0).saturating_sub(WINDOW / 2);
                self.beneath
                    .insert(self.active_tab(b), (Self::browsed(b), offset));
            }
            // `after` is whether the unreadable files are to be listed.
            "index_report" => {
                self.list_unreadable = c.after;
                b.read_index_report();
            }
            "settings" => {
                self.settings = c.settings.ok_or("No settings given")?;
                b.set_looping(self.settings.loop_preview);
                b.set_skip_silence(self.settings.skip_silence);
            }
            "up" => {
                b.navigate_up().map_err(|e| e.to_string())?;
            }
            "back" => b.go_back().map_err(|e| e.to_string())?,
            "forward" => b.go_forward().map_err(|e| e.to_string())?,
            "similar_back" => b.similar_back(),
            "similar_forward" => b.similar_forward(),
            "show_favorites" => b.show_favorites(),
            "close_favorites" => b.close_favorites(),
            // `after` is whether the sound is to be marked.
            "favorite" => {
                let path = Path::new(&c.path);
                if c.after && !path.is_file() {
                    return Err("Only a sound that exists can be a favorite".into());
                }
                b.set_favorite(path, c.after);
            }
            "breadcrumb" => {
                b.navigate_to_breadcrumb(c.index)
                    .map_err(|e| e.to_string())?;
            }
            "enter_folder" => {
                if c.listing_revision != self.epoch {
                    return Err(format!(
                        "Stale folder listing revision {} (current {})",
                        c.listing_revision, self.epoch
                    ));
                }
                let item = b
                    .entries()
                    .get(c.index)
                    .ok_or("Folder selection is out of bounds")?;
                if !item.is_directory || !b.is_identity(&item.path, &c.id) {
                    return Err("Folder identity changed".into());
                }
                b.navigate_into(c.index).map_err(|e| e.to_string())?;
            }
            "select" | "enter" => {
                if c.listing_revision != self.epoch {
                    return Err(format!(
                        "Stale listing revision {} (current {})",
                        c.listing_revision, self.epoch
                    ));
                }
                let item = b.rows().get(c.index).ok_or("Selection is out of bounds")?;
                if !b.is_identity(&item.path, &c.id) {
                    return Err("Selection identity changed".into());
                }
                let path = item.path.clone();
                let is_dir = item.is_directory;
                // In its own folder a row extends the breadcrumbs; one found by a
                // search starts them again.
                let below = b
                    .listing_index(c.index)
                    .filter(|&i| b.entries().get(i).is_some_and(|e| e.path == path));
                if let (true, Some(index)) = (c.op == "enter" && is_dir, below) {
                    b.navigate_into(index).map_err(|e| e.to_string())?;
                } else if c.op == "enter" && is_dir {
                    b.open_directory(&path).map_err(|e| e.to_string())?;
                } else {
                    if !c.seconds.is_finite() || c.seconds < 0.0 {
                        return Err("Invalid start position".into());
                    }
                    b.select_row(c.index);
                    if c.audition && !is_dir {
                        b.play_selected_from(c.seconds);
                    }
                }
            }
            // `picks` are ranks among the sounds found; none lists them all again.
            "pick" => {
                self.of_this_listing(c.listing_revision)?;
                let found = b.similar().map_or(0, |s| s.found().len());
                if c.picks.iter().any(|&rank| rank >= found) {
                    return Err("A picked sound is out of bounds".into());
                }
                let select = (!c.path.is_empty()).then(|| PathBuf::from(&c.path));
                b.pick_similar(&c.picks, select);
            }
            // `index` is a rank among the sounds found, listed or not.
            "choose" => {
                self.of_this_listing(c.listing_revision)?;
                let sound = b.similar().and_then(|s| s.found().get(c.index));
                let sound = sound.ok_or("Selection is out of bounds")?;
                if !b.is_identity(&sound.entry.path, &c.id) {
                    return Err("Selection identity changed".into());
                }
                b.choose_similar(c.index);
                if c.audition {
                    b.play_selected();
                }
            }
            "lens" => b.set_lens(c.lens),
            "keep_lens" => b.keep_lens(c.lens, c.after),
            "favorite_picked" => {
                let picked = b.similar().filter(|s| s.picked().is_some());
                let picked = picked.ok_or("Nothing is picked")?.sounds().iter();
                let paths: Vec<_> = picked.map(|s| s.entry.path.clone()).collect();
                for path in paths {
                    if !c.after || path.is_file() {
                        b.set_favorite(&path, c.after);
                    }
                }
            }
            "step" => {
                let len = b.rows().len();
                if len > 0 {
                    let index = if let Some(i) = b.selected_row() {
                        (i as i64 + c.delta as i64).clamp(0, len as i64 - 1) as usize
                    } else {
                        0
                    };
                    b.select_row(index);
                    self.offset = index.saturating_sub(WINDOW / 2);
                    self.tab_offsets.insert(self.active_tab(b), self.offset);
                    if c.audition {
                        b.play_selected();
                    }
                }
            }
            "play" => b.play_selected(),
            "pause" => b.pause(),
            "resume" => b.resume(),
            "stop" => b.stop(),
            "volume" => {
                if !c.value.is_finite() || !(0.0..=1.0).contains(&c.value) {
                    return Err("Volume must be a finite value from 0 to 1".into());
                }
                b.set_volume(c.value);
            }
            "seek" => {
                if c.waveform.id != 0
                    && (c.waveform != self.waveform_resource
                        || b.waveform_axis().is_none()
                        || b.current_file()
                            .is_none_or(|p| p.to_string_lossy() != c.path))
                {
                    return Err("Stale waveform seek".into());
                }
                if !c.seconds.is_finite() || !(0.0..=1e9).contains(&c.seconds) {
                    return Err("Invalid seek position".into());
                }
                b.seek_to(Duration::from_secs_f64(c.seconds));
            }
            // Play and repeat only from `min_seconds` to `max_seconds` of the file
            // in the deck; both 0 for all of it.
            "play_selection" => {
                let (from, to) = (c.min_seconds, c.max_seconds);
                if b.current_file()
                    .is_none_or(|p| p.to_string_lossy() != c.path)
                {
                    return Err("That sound is no longer in the deck".into());
                }
                if (from, to) == (0.0, 0.0) {
                    b.set_play_selection(None);
                } else if from.is_finite() && to.is_finite() && 0.0 <= from && from < to {
                    b.set_play_selection(Some((from, to)));
                } else {
                    return Err("A selection must end after it starts".into());
                }
            }
            "search" => {
                if c.query.is_empty() {
                    b.clear_search();
                } else {
                    b.search(&c.query);
                }
            }
            "filter" => {
                let (min, max) = (c.min_seconds, c.max_seconds);
                if !min.is_finite() || !max.is_finite() || min < 0.0 || max < 0.0 {
                    return Err("Lengths must be finite and not negative".into());
                }
                if max > 0.0 && max <= min {
                    return Err("The longest length must be over the shortest".into());
                }
                let known = |kind: &String| SUPPORTED_EXTENSIONS.contains(&kind.as_str());
                if !c.kinds.iter().all(known) {
                    return Err("Unknown kind of file".into());
                }
                let above = if max > 0.0 { max } else { f64::INFINITY };
                b.set_filter(ListFilter {
                    seconds: (min > 0.0 || max > 0.0).then_some((min, above)),
                    kinds: c.kinds,
                });
            }
            "window" => {
                if c.listing_revision != self.epoch {
                    return Err(format!(
                        "Stale window revision {} (current {})",
                        c.listing_revision, self.epoch
                    ));
                }
                self.offset = c.offset.min(b.rows().len().saturating_sub(1));
                self.tab_offsets.insert(self.active_tab(b), self.offset);
            }
            "folder_window" => {
                if c.listing_revision != self.epoch {
                    return Err(format!(
                        "Stale folder window revision {} (current {})",
                        c.listing_revision, self.epoch
                    ));
                }
                self.folder_offset = c.offset.min(
                    b.entries()
                        .iter()
                        .filter(|item| item.is_directory)
                        .count()
                        .saturating_sub(1),
                );
            }
            "tab_new" => {
                let start = b.current_directory().map(|path| path.to_path_buf());
                b.new_tab(start.as_deref());
                self.sync_tabs(b);
                self.offset = 0;
            }
            "tab_close" => {
                let index = self
                    .tab_ids
                    .iter()
                    .position(|id| *id == c.tab_id)
                    .ok_or("Unknown tab identity")?;
                if b.tab_count() <= 1 {
                    return Err("Punks must keep at least one tab open".into());
                }
                b.close_tab(index);
                self.tab_ids.remove(index);
                self.tab_offsets.remove(&c.tab_id);
                self.offset = self
                    .tab_offsets
                    .get(&self.active_tab(b))
                    .copied()
                    .unwrap_or(0);
            }
            "tab_switch" => {
                let index = self
                    .tab_ids
                    .iter()
                    .position(|id| *id == c.tab_id)
                    .ok_or("Unknown tab identity")?;
                self.tab_offsets.insert(self.active_tab(b), self.offset);
                b.switch_tab(index);
                self.offset = self.tab_offsets.get(&c.tab_id).copied().unwrap_or(0);
            }
            "tab_reorder" => {
                let from = self
                    .tab_ids
                    .iter()
                    .position(|id| *id == c.tab_id)
                    .ok_or("Unknown source tab identity")?;
                let target = self
                    .tab_ids
                    .iter()
                    .position(|id| *id == c.tab_target_id)
                    .ok_or("Unknown target tab identity")?;
                let mut to = target + if c.after { 1 } else { 0 };
                if from < to {
                    to -= 1;
                }
                to = to.min(self.tab_ids.len().saturating_sub(1));
                if from != to {
                    b.reorder_tab(from, to);
                    let id = self.tab_ids.remove(from);
                    self.tab_ids.insert(to, id);
                }
            }
            "create_library" => b.init_library(),
            // Matching another part keeps the reference, so the path may be empty.
            "find_similar" => {
                let reference = match b.similar() {
                    Some(s) if c.path.is_empty() => s.reference.clone(),
                    _ => audio_file(&c.path)?,
                };
                // Only tests and captures ask for any.
                b.hold_searches(Duration::from_secs_f64(c.seconds.clamp(0.0, 60.0)));
                b.find_similar(&reference, c.part);
            }
            "close_similar" => b.close_similar(),
            "index_sounds" => b.index_sounds(),
            _ => return Err(format!("Unknown command {}", c.op)),
        }
        Ok(())
    }
}
fn run(t: Transport, signal: Arc<Signal>, flags: u32) {
    let mut cfg = if flags & 2 != 0 {
        PunksConfig::default()
    } else {
        punks_core::config::load()
    };
    if !cfg.settings.restore_session {
        cfg.tabs.clear();
        cfg.last_directory = None;
    }
    let s = signal.clone();
    let wake = Arc::new(move || s.notify());
    let mut browser = if flags & 1 != 0 {
        SampleBrowser::without_audio(&cfg, wake)
    } else {
        SampleBrowser::with_waker(&cfg, wake)
    }
    .expect("core initialization");
    let mut p = Publication {
        settings: cfg.settings.clone(),
        ..Publication::default()
    };
    let _ = p.publish(t, &browser);
    let mut bytes = [0u8; MAX_COMMAND];
    let mut volume_save_deadline = None;
    loop {
        let active = volume_save_deadline.is_some()
            || browser.thumbnails_pending()
            || p.moving
            || matches!(
                browser.playback_status(),
                PlaybackStatus::Playing { .. } | PlaybackStatus::Loading { .. }
            );
        if !signal.wait(active) {
            break;
        }
        let mut taken = 0;
        while taken < 64 {
            let len = match t.take(&mut bytes) {
                Ok(n) => n,
                Err(CaliberStatus::Unavailable) => break,
                Err(e) => {
                    p.error = format!("Caliber command error: {e:?}");
                    break;
                }
            };
            taken += 1;
            p.sequence += 1;
            p.error = match serde_json::from_slice::<Command>(&bytes[..len]) {
                Ok(c) => {
                    let volume_command = c.op == "volume";
                    let update_config = matches!(
                        c.op.as_str(),
                        "open"
                            | "up"
                            | "enter"
                            | "breadcrumb"
                            | "back"
                            | "forward"
                            | "enter_folder"
                            | "favorite"
                            | "favorite_picked"
                            | "keep_lens"
                            | "tab_new"
                            | "tab_close"
                            | "tab_switch"
                            | "tab_reorder"
                            | "settings"
                            | "reveal"
                    );
                    let result = p.apply(&mut browser, c);
                    // The next command may be about the rows this one left.
                    browser.refresh_filter();
                    if result.is_ok() && volume_command && flags & 2 == 0 {
                        volume_save_deadline = Some(Instant::now() + Duration::from_millis(350));
                    }
                    if result.is_ok() && update_config && flags & 2 == 0 {
                        browser.update_config(&mut cfg);
                        cfg.volume = browser.volume();
                        cfg.settings = p.settings.clone();
                        punks_core::config::save(&cfg);
                        volume_save_deadline = None;
                    }
                    result.err().unwrap_or_default()
                }
                Err(e) => format!("Invalid command: {e}"),
            };
        }
        if taken == 64 {
            signal.notify();
        }
        browser.poll();
        if volume_save_deadline.is_some_and(|deadline| Instant::now() >= deadline) {
            browser.update_config(&mut cfg);
            cfg.volume = browser.volume();
            punks_core::config::save(&cfg);
            volume_save_deadline = None;
        }
        if let Err(e) = p.publish(t, &browser) {
            eprintln!("Punks publication failed: {e:?}");
        }
    }
    if volume_save_deadline.is_some() && flags & 2 == 0 {
        browser.update_config(&mut cfg);
        cfg.volume = browser.volume();
        punks_core::config::save(&cfg);
    }
    drop(browser);
    for r in p.old.into_iter().chain([
        p.resource,
        p.folder_resource,
        p.waveform_resource,
        p.reference_resource,
        p.map_resource,
    ]) {
        t.retire(r);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tabs_of_one_name_are_told_apart_by_the_shortest_parent() {
        let parents = |paths: &[&str]| {
            let paths: Vec<Option<&Path>> = paths
                .iter()
                .map(|path| (!path.is_empty()).then(|| Path::new(*path)))
                .collect();
            tab_parents(&paths)
        };
        assert_eq!(parents(&["/s/Kicks", "/s/Bass", ""]), ["", "", ""]);
        assert_eq!(
            parents(&["/s/Smoke/Kicks", "/s/Drumkit/kicks", "/s/Bass"]),
            ["Smoke", "Drumkit", ""]
        );
        // The nearest folder has one name too, so the one above it speaks.
        assert_eq!(
            parents(&["/s/Smoke/One/Kicks", "/s/Vintage/One/Kicks"]),
            ["Smoke", "Vintage"]
        );
        assert_eq!(
            parents(&["/a/x/Kicks", "/a/y/Kicks", "/b/x/Kicks"]),
            ["a/x", "y", "b"]
        );
        assert_eq!(parents(&["/s/Kicks", "/s/Kicks"]), ["", ""]);
        assert_eq!(parents(&["/s/Kicks", "/s/Kicks/Kicks"]), ["s", "Kicks"]);
    }

    #[test]
    fn entry_resources_fit_caliber_limit_even_with_expensive_json_escapes() {
        let mut rows = (0..WINDOW)
            .map(|index| Entry {
                id: format!("asset-{index}"),
                index,
                name: "\u{1}".repeat(1024),
                path: "\u{1}".repeat(4096),
                ..Entry::default()
            })
            .collect::<Vec<_>>();

        let bytes = encode_window(4, 128, 10_000, &mut rows).unwrap();
        assert!(!rows.is_empty());
        assert!(rows.len() < WINDOW);
        assert!(bytes.len() <= MAX_RESOURCE);

        let parsed: EntryWindow = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(parsed.listing_revision, 4);
        assert_eq!(parsed.offset, 128);
        assert_eq!(parsed.total, 10_000);
        assert_eq!(parsed.entries.len(), rows.len());
    }
}
