use std::collections::HashMap;
use std::fmt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc;
mod worker;
use audition::Audition;

/// As many as a menu can list.
const LENSES_KEPT: usize = 12;
use filter::{Base, Filtered, Lengths};
use sounds::{Freshness, Indexing, SoundWorker};
use std::sync::Arc;
use std::time::Duration;
pub use worker::WakeCallback;
use worker::{Completion, Workers};

mod audition;
mod command;
pub mod config;
pub mod filesystem;
mod filter;
mod health;
mod lens;
pub mod shape;
pub mod similarity;
mod sounds;
pub mod thumbs;

pub use command::{
    AssignTagCommand, BatchCommand, Command, CommandContext, CommandError, OverrideAction,
    SetOverrideCommand, UnassignTagCommand, UndoStack, WriteMetadataCommand,
};
pub use config::{Density, PunksConfig, Settings};
pub use filesystem::{DirListing, FileEntry, ScanError, SUPPORTED_EXTENSIONS};
pub use filter::ListFilter;
pub use health::{HealthIssue, HealthIssueKind};
pub use lens::{Lens, QUALITIES};
pub use punks_audio::{
    amp_to_dbfs, clock_ns, AnalysisReport, AudioMetadata, Backend, Capability, Field, Metadata,
    MetadataSource, PlayClock, PlaybackError, PlaybackStatus, ResolvedMetadata, Sourced, TrackInfo,
    WaveformPeaks,
};
pub use punks_library::{Fact, LibraryError, ScanSummary, Shape, TagCount};
pub use similarity::{IndexReport, MatchPart};
pub use sounds::{SearchStage, SimilarSearch, SimilarSound, SimilarStatus};
pub use thumbs::Thumbnail;

use punks_audio::{decode_file, MetadataBackend, PlaybackEngine, RequestSlot};
use punks_audio::{AnalysisContext, AudioBuffer};
use punks_library::Library;

/// Full-source detail retained for waveform zooming. Prepared playback windows
/// remain at the cheaper 512-bucket resolution.
const WAVEFORM_BUCKETS: usize = 65_536;

/// Load cached full-source waveform peaks or compute and store them if absent.
fn ensure_waveform_cached(path: &Path, cancel: &AtomicBool) -> Option<WaveformPeaks> {
    let root = path.parent().and_then(Library::find_root);
    let lib = root.as_deref().and_then(|r| Library::open(r).ok());

    if let Some(lib) = &lib {
        if let Ok(Some(pairs)) = lib.load_waveform(path) {
            let num_buckets = pairs.len();
            return Some(WaveformPeaks {
                peaks: pairs,
                num_buckets,
            });
        }
    }
    match punks_audio::compute_source_peaks_cancellable(path, WAVEFORM_BUCKETS, || {
        cancel.load(Ordering::Acquire)
    }) {
        Ok(peaks) => {
            if let Some(lib) = &lib {
                if let Err(e) = lib.store_waveform(path, &peaks.peaks) {
                    log::warn!("waveform cache write: {e}");
                }
            }
            Some(peaks)
        }
        Err(e) => {
            log::warn!("full-source peaks for {}: {e}", path.display());
            None
        }
    }
}

/// Whether the active tab's directory tree has a library attached.
/// Browsing always works; library features (tags, filters) light up only when
/// the user has deliberately created a `.punks` root (or one already exists).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LibraryState {
    /// Plain browsing; the user may explicitly create a library here.
    NotALibrary,
    /// A library is attached and its background scan is still running.
    Scanning,
    /// A library is attached and its caches are loaded.
    Ready,
}

#[derive(Debug)]
pub enum BrowserError {
    Scan(ScanError),
    Playback(PlaybackError),
    NoSelection,
}

impl fmt::Display for BrowserError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            BrowserError::Scan(e) => write!(f, "scan error: {e}"),
            BrowserError::Playback(e) => write!(f, "playback error: {e}"),
            BrowserError::NoSelection => write!(f, "no file selected"),
        }
    }
}

impl std::error::Error for BrowserError {}

impl From<ScanError> for BrowserError {
    fn from(e: ScanError) -> Self {
        BrowserError::Scan(e)
    }
}

impl From<PlaybackError> for BrowserError {
    fn from(e: PlaybackError) -> Self {
        BrowserError::Playback(e)
    }
}

/// A fact-based filter on the correctable facts (instrument/key/bpm range),
/// ANDed with the tag filter and text search exactly like the tag filter is.
/// `None`/empty means "no constraint" for that field.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct FactFilter {
    pub instrument: Option<String>,
    pub key: Option<String>,
    pub bpm_min: Option<f32>,
    pub bpm_max: Option<f32>,
}

impl FactFilter {
    pub fn is_empty(&self) -> bool {
        self.instrument.is_none()
            && self.key.is_none()
            && self.bpm_min.is_none()
            && self.bpm_max.is_none()
    }
}

/// Distinct resolved values for the correctable facts across an active
/// library's present assets, with usage counts — the sidebar's facet-filter
/// data, mirroring `TagCount` for tags. Recomputed from the in-memory
/// analysis/override caches (no SQL) whenever they change.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct FactFacets {
    /// Resolved instrument -> asset count, sorted by count desc then name.
    pub instruments: Vec<(String, usize)>,
    /// Resolved key -> asset count, same ordering.
    pub keys: Vec<(String, usize)>,
    /// (min, max) resolved BPM across assets that have one, if any.
    pub bpm_range: Option<(f32, f32)>,
}

/// Whether an asset's resolved facts satisfy `filter`. Operates on
/// already-resolved values, not caches.
fn fact_filter_matches(
    instrument: Option<&Fact>,
    key: Option<&Fact>,
    bpm: Option<&Fact>,
    filter: &FactFilter,
) -> bool {
    if let Some(want) = &filter.instrument {
        if !matches!(instrument, Some(Fact::Text(s)) if s == want) {
            return false;
        }
    }
    if let Some(want) = &filter.key {
        if !matches!(key, Some(Fact::Text(s)) if s == want) {
            return false;
        }
    }
    if filter.bpm_min.is_some() || filter.bpm_max.is_some() {
        let Some(Fact::Real(b)) = bpm else {
            return false;
        };
        let b = *b as f32;
        if filter.bpm_min.is_some_and(|min| b < min) {
            return false;
        }
        if filter.bpm_max.is_some_and(|max| b > max) {
            return false;
        }
    }
    true
}

/// A listing of the favorites as they were when it was opened, so that taking a
/// mark off a row does not pull the row from under the pointer.
struct Favorites {
    entries: Vec<FileEntry>,
    selected: Option<usize>,
}

/// One tab's navigation context: its own directory history, selection, and
/// search. Playback is global and lives on `SampleBrowser`, not here.
#[derive(Default)]
struct TabState {
    /// The folders of the breadcrumbs, ending in the one shown.
    history: Vec<PathBuf>,
    /// The breadcrumbs of every folder visited, for going back and forward.
    visits: Vec<Vec<PathBuf>>,
    visit: usize,
    /// The favorites, covering the folder while they are listed.
    favorites: Option<Favorites>,
    listing: Option<DirListing>,
    /// Changes whenever browse-row indexes may name different entries.
    listing_revision: u64,
    selected: Option<usize>,
    /// Committed search text, so a tab restores its query when reactivated.
    search_query: String,
    /// The DISPLAY list for results view: text results after the tag filter,
    /// or a library-wide tag query when only tags are active.
    search_results: Option<Vec<FileEntry>>,
    /// Unfiltered text-search output, kept so the tag filter can be toggled
    /// without re-running the search.
    raw_results: Option<Vec<FileEntry>>,
    search_cancel: Option<Arc<AtomicBool>>,
    search_rx: Option<mpsc::Receiver<Result<Vec<FileEntry>, String>>>,
    search_selected: Option<usize>,
    search_selection: Vec<usize>,
    /// Changes whenever search-row indexes may name different results.
    search_revision: u64,
    /// Index into SampleBrowser::libraries when this tab is inside a library
    /// root. Tag IDs are meaningful only relative to that library and are
    /// never persisted outside the session.
    library_idx: Option<usize>,
    /// AND tag filter (active-library tag ids).
    tag_filter: Vec<i64>,
    /// Fact-based filter (instrument/key/bpm range), ANDed with `tag_filter`
    /// and text search exactly the same way.
    fact_filter: FactFilter,
    /// The marked set for batch operations (batch tag today; batch override/
    /// metadata are next-pass consumers). `selected` above stays the *cursor* —
    /// what keyboard nav moves and what plays — and is not itself part of this
    /// set unless the user has explicitly multi-selected.
    selection: Vec<usize>,
    /// A search by sound, covering whatever this tab showed before it.
    similar: Option<SimilarSearch>,
    /// Narrows folders, favorites and searches by name. It stays while browsing.
    filter: ListFilter,
    /// What passes it. The selections above stay indexes into the listing itself.
    filtered: Option<Filtered>,
}

impl Drop for TabState {
    fn drop(&mut self) {
        if let Some(cancel) = &self.search_cancel {
            cancel.store(true, Ordering::Release);
        }
    }
}

/// An opened library plus in-memory display caches, so per-frame UI reads
/// (pills, sidebar counts) never touch SQLite. Caches reload after scans and
/// tag mutations.
struct LibraryContext {
    root: PathBuf,
    lib: Library,
    tags: Vec<TagCount>,
    /// Every non-missing asset, as ready-to-display entries (absolute paths).
    assets: Vec<FileEntry>,
    /// Absolute path -> tag ids.
    asset_tags: HashMap<PathBuf, Vec<i64>>,
    /// Absolute path -> analysis results, filled asynchronously by the worker.
    analysis: HashMap<PathBuf, AnalysisReport>,
    /// Absolute path -> cached embedded scalar fields (Description/Category/
    /// Creator) as `(Field, value)`, the DB's copy of what's in the file.
    /// The health validator drift-checks a fresh file read against this.
    metadata_cache: HashMap<PathBuf, Vec<(Field, String)>>,
    /// Absolute path -> user overrides (metric -> value). Patch the detected
    /// facts above; user data, never regenerated. `None` means the metric is
    /// marked explicitly absent (hides the detected guess, if any).
    overrides: HashMap<PathBuf, HashMap<String, Option<Fact>>>,
    /// Distinct resolved instrument/key values + counts, and the BPM range,
    /// across `assets` — the sidebar's fact-filter facets. Recomputed
    /// whenever `analysis`/`overrides` change (see `recompute_facets`).
    facets: FactFacets,
    scanning: bool,
    scan_rx: Option<mpsc::Receiver<Result<ScanSummary, LibraryError>>>,
    scan_progress: Option<Arc<ScanProgress>>,
    /// Last completed health-check run's results (see
    /// `SampleBrowser::check_library_health`); `None` before the first run.
    health_issues: Option<Vec<HealthIssue>>,
    /// `Some` while a health check is running on its background thread.
    health_rx: Option<mpsc::Receiver<Vec<HealthIssue>>>,
    /// This library's executed-command history (see `command.rs`). One per
    /// library rather than global, so undo always resolves the same
    /// library a command ran against, even after switching tabs.
    undo_stack: UndoStack,
}

/// Live progress of a background scan, shared with the scan thread.
/// `total == 0` means the directory tree is still being walked (count unknown).
#[derive(Default)]
struct ScanProgress {
    total: std::sync::atomic::AtomicUsize,
    done: std::sync::atomic::AtomicUsize,
}

impl LibraryContext {
    fn reload(&mut self) {
        match self.lib.list_tags() {
            Ok(t) => self.tags = t,
            Err(e) => log::warn!("library tag reload: {e}"),
        }
        match self.lib.list_assets() {
            Ok(assets) => {
                self.assets = assets
                    .iter()
                    .map(|a| {
                        let path = self.root.join(&a.relative_path);
                        let name = path
                            .file_name()
                            .map(|n| n.to_string_lossy().into_owned())
                            .unwrap_or_default();
                        let extension = path
                            .extension()
                            .and_then(|e| e.to_str())
                            .unwrap_or("")
                            .to_ascii_lowercase();
                        FileEntry {
                            path,
                            name,
                            extension,
                            size_bytes: a.size,
                            is_directory: false,
                        }
                    })
                    .collect();
            }
            Err(e) => log::warn!("library asset reload: {e}"),
        }
        match self.lib.all_asset_tags() {
            Ok(pairs) => {
                let mut map: HashMap<PathBuf, Vec<i64>> = HashMap::new();
                for (rel, tag_id) in pairs {
                    map.entry(self.root.join(rel)).or_default().push(tag_id);
                }
                self.asset_tags = map;
            }
            Err(e) => log::warn!("library asset-tag reload: {e}"),
        }
        match self.lib.all_facts() {
            Ok(rows) => {
                let mut analysis = HashMap::with_capacity(rows.len());
                let mut metadata_cache = HashMap::new();
                for (path, facts) in rows {
                    // The cached embedded scalar fields, keyed to their
                    // metric name (matches `metric_name` in health.rs).
                    let mut cached: Vec<(Field, String)> = Vec::new();
                    for (metric, field) in [
                        ("description", Field::Description),
                        ("category", Field::Category),
                        ("creator", Field::Creator),
                    ] {
                        if let Some(Fact::Text(v)) = facts
                            .iter()
                            .find(|(m, _)| m == metric)
                            .map(|(_, f)| f.clone())
                        {
                            cached.push((field, v));
                        }
                    }
                    if !cached.is_empty() {
                        metadata_cache.insert(path.clone(), cached);
                    }
                    analysis.insert(path, facts_to_report(facts));
                }
                self.analysis = analysis;
                self.metadata_cache = metadata_cache;
            }
            Err(e) => log::warn!("library analysis reload: {e}"),
        }
        match self.lib.all_overrides() {
            Ok(rows) => {
                self.overrides = rows
                    .into_iter()
                    .map(|(path, facts)| (path, facts.into_iter().collect()))
                    .collect();
            }
            Err(e) => log::warn!("library override reload: {e}"),
        }
        self.recompute_facets();
    }

    /// Rebuild `facets` from the current in-memory `analysis`/`overrides`
    /// caches (no SQL — pure aggregation over what's already loaded). Called
    /// after a full `reload()` and, in `poll()`, once per frame for any
    /// library that had at least one analysis completion land that frame
    /// (batched, not per-asset, so a fast worker finishing many files at once
    /// can't turn this into a per-completion O(library size) scan).
    fn recompute_facets(&mut self) {
        let mut instruments: HashMap<String, usize> = HashMap::new();
        let mut keys: HashMap<String, usize> = HashMap::new();
        let mut bpm_min = f32::MAX;
        let mut bpm_max = f32::MIN;
        let mut has_bpm = false;
        for e in &self.assets {
            let path = &e.path;
            let detected = self.analysis.get(path);
            let overrides = self.overrides.get(path);
            if let Some(Fact::Text(s)) = resolve_fact(detected, overrides, "instrument") {
                *instruments.entry(s).or_insert(0) += 1;
            }
            if let Some(Fact::Text(s)) = resolve_fact(detected, overrides, "key") {
                *keys.entry(s).or_insert(0) += 1;
            }
            if let Some(Fact::Real(b)) = resolve_fact(detected, overrides, "bpm") {
                let b = b as f32;
                has_bpm = true;
                bpm_min = bpm_min.min(b);
                bpm_max = bpm_max.max(b);
            }
        }
        let sorted = |m: HashMap<String, usize>| {
            let mut v: Vec<(String, usize)> = m.into_iter().collect();
            v.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
            v
        };
        self.facets = FactFacets {
            instruments: sorted(instruments),
            keys: sorted(keys),
            bpm_range: has_bpm.then_some((bpm_min, bpm_max)),
        };
    }
}

fn spawn_scan(
    root: PathBuf,
    workers: &mut Workers,
) -> (
    mpsc::Receiver<Result<ScanSummary, LibraryError>>,
    Arc<ScanProgress>,
) {
    use std::sync::atomic::Ordering;
    let progress = Arc::new(ScanProgress::default());
    let (tx, rx) = mpsc::channel();
    let prog = Arc::clone(&progress);
    workers.spawn(move |cancel, wake| {
        // The scan gets its own connection (WAL journal) so the UI thread's
        // reads never block on it.
        let result = Library::open(&root).and_then(|mut lib| {
            let files =
                punks_library::scan_files_cancellable(&root, || cancel.load(Ordering::Acquire))?;
            prog.total.store(files.len(), Ordering::Relaxed);
            let summary = lib.reconcile_cancellable(
                &files,
                |done| {
                    prog.done.store(done, Ordering::Relaxed);
                    if done % 100 == 0 {
                        wake();
                    }
                },
                || cancel.load(Ordering::Acquire),
            )?;
            // Queue analysis for everything present at the current pipeline
            // version (idempotent). The worker drains it after the scan resolves.
            lib.enqueue_all(punks_audio::pipeline_version())?;
            Ok(summary)
        });
        let _ = tx.send(result);
    });
    (rx, progress)
}

/// Bridge: a report's typed facts → the library's storage `Fact`s. The browser
/// is the only place the analysis report and the library's storage vocabulary
/// meet, so `punks_library::Fact` never enters the audio algorithms.
fn report_to_facts(report: &AnalysisReport) -> Vec<(&'static str, Fact)> {
    let mut facts: Vec<(&'static str, Fact)> = report
        .numeric_facts()
        .into_iter()
        .map(|(k, v)| (k, Fact::Real(v)))
        .collect();
    for (k, v) in report.text_facts() {
        facts.push((k, Fact::Text(v)));
    }
    facts
}

/// One detected fact from a report, as a `Fact`, for the correctable metrics.
/// The single place metric-name ⇄ report-field mapping lives; `None` for metrics
/// the report doesn't carry (or that aren't set).
fn detected_fact_of(report: &AnalysisReport, metric: &str) -> Option<Fact> {
    match metric {
        "instrument" => report.instrument.clone().map(Fact::Text),
        "key" => report.key.clone().map(Fact::Text),
        "bpm" => report.bpm.map(|b| Fact::Real(b as f64)),
        _ => None,
    }
}

/// Resolve a fact `user ?? analysis`, three-state: no override row falls back to
/// the detected value; an override row holding a value wins; an override row
/// explicitly marked absent (`None`) hides the metric even if detected guessed
/// something — "this sound has no key" is different from "not corrected yet".
///
/// This is the live two-layer resolver; `punks_audio::metadata::resolve`
/// is a separate four-source (`MetadataSource`) resolver with no callers yet
/// — see its doc comment for why the two aren't merged.
fn resolve_fact(
    detected: Option<&AnalysisReport>,
    overrides: Option<&HashMap<String, Option<Fact>>>,
    metric: &str,
) -> Option<Fact> {
    match overrides.and_then(|o| o.get(metric)) {
        Some(Some(fact)) => Some(fact.clone()),
        Some(None) => None,
        None => detected.and_then(|r| detected_fact_of(r, metric)),
    }
}

/// Index of the most-specific root in `roots` that contains `dir`, matching
/// `library_for_path` when libraries are nested.
fn longest_containing_root_index(dir: &Path, roots: &[PathBuf]) -> Option<usize> {
    roots
        .iter()
        .enumerate()
        .filter(|(_, r)| dir.starts_with(r))
        .max_by_key(|(_, r)| r.as_os_str().len())
        .map(|(i, _)| i)
}

/// Bridge the other way: stored `Fact`s → a typed report for the UI cache. Blob
/// facts are ignored — no report field consumes one yet.
fn facts_to_report(facts: Vec<(String, Fact)>) -> AnalysisReport {
    let mut numeric: Vec<(String, f64)> = Vec::new();
    let mut text: Vec<(String, String)> = Vec::new();
    for (metric, fact) in facts {
        match fact {
            Fact::Real(v) => numeric.push((metric, v)),
            Fact::Text(s) => text.push((metric, s)),
            Fact::Blob(_) => {}
        }
    }
    AnalysisReport::from_facts(&numeric, &text)
}

/// A message to the global analysis worker.
enum AnalysisMsg {
    /// A library root whose backlog should be (re-)drained (e.g. a scan just
    /// finished and enqueued jobs).
    Drain(PathBuf),
    Shutdown,
    /// Jump the backlog for one specific asset — the file the user just
    /// selected/played — so it doesn't wait behind everything queued ahead of
    /// it in FIFO order.
    Priority {
        root: PathBuf,
        path: PathBuf,
    },
}

/// Makes a write again for as long as another program holds the library, until the
/// worker is to stop. Giving up would leave the rest of the queue unmeasured, or
/// lose a result whose job is already marked as running.
fn when_free<T>(
    cancel: &AtomicBool,
    mut write: impl FnMut() -> Result<T, LibraryError>,
) -> Result<T, LibraryError> {
    loop {
        match write() {
            Err(LibraryError::Busy) if !cancel.load(Ordering::Acquire) => {
                std::thread::sleep(std::time::Duration::from_millis(20));
            }
            result => return result,
        }
    }
}

/// Decode, analyze, and store results for one already-claimed asset (its job is
/// already `running`); on decode failure, mark it `error` instead. Shared by
/// both the FIFO backlog loop and priority jumps so claiming and analyzing stay
/// decoupled — only *how* a path was selected differs between callers.
fn analyze_claimed(
    lib: &mut Library,
    path: &Path,
    done_tx: &Completion<PathBuf>,
    cancel: &AtomicBool,
) {
    let t = std::time::Instant::now();
    match decode_file(path) {
        Ok(d) => {
            // Bounded window (decode_file caps long files), so worker memory
            // stays bounded. The context also carries the *true* source length
            // and the file name, so Duration/Filename facts are correct.
            let ctx = AnalysisContext {
                audio: AudioBuffer::new(&d.interleaved, d.sample_rate, d.channels),
                source_duration: d.source_duration,
                file_stem: path
                    .file_stem()
                    .and_then(|s| s.to_str())
                    .unwrap_or_default(),
            };
            let report = punks_audio::run_all(&ctx);
            let dur = t.elapsed().as_millis() as u32;
            let mut facts = report_to_facts(&report);
            // The embedded Description, cached as a fact so it's searchable/
            // displayable without decoding again. Read through the metadata
            // backend (not `d.metadata`, which only ever parsed bext), so
            // FLAC/MP3 descriptions populate the index too. Not an override —
            // it's authored content the file owns, not a correction of a guess —
            // so it rides the plain facts cache and re-populates itself from the
            // file on every re-analysis (the DB is a rebuildable index).
            if let Ok(meta) = Backend::for_path(path).read(path) {
                if let Some(desc) = meta.description {
                    facts.push(("description", Fact::Text(desc)));
                }
                // Category/Creator are cached the same way (rebuildable from
                // the file) so the health validator has a stored copy to
                // drift-check against. Keywords is a Vec — no scalar Fact.
                if let Some(category) = meta.category {
                    facts.push(("category", Fact::Text(category)));
                }
                if let Some(creator) = meta.creator {
                    facts.push(("creator", Fact::Text(creator)));
                }
            }
            match when_free(cancel, || lib.store_analysis(path, &facts, dur)) {
                Ok(()) => {
                    let _ = done_tx.send(path.to_path_buf()); // receiver dropped: app closing
                }
                Err(e) => {
                    log::warn!("analysis store {path:?}: {e}");
                    let _ = done_tx.send(path.to_path_buf());
                }
            }
        }
        Err(e) => {
            if let Err(e2) = when_free(cancel, || lib.fail_analysis(path, &e.to_string())) {
                log::warn!("analysis fail-mark {path:?}: {e2}");
            }
            let _ = done_tx.send(path.to_path_buf());
        }
    }
}

/// Claim-and-analyze a priority path, opening `root` if it isn't already the
/// open connection.
fn handle_priority(
    open: &mut Option<(PathBuf, Library)>,
    root: PathBuf,
    path: PathBuf,
    done_tx: &Completion<PathBuf>,
    cancel: &AtomicBool,
) {
    if open.as_ref().is_none_or(|(r, _)| *r != root) {
        *open = Library::open(&root).ok().map(|lib| (root, lib));
    }
    let Some((_, lib)) = open else { return };
    match when_free(cancel, || lib.claim_path(&path)) {
        Ok(Some(claimed)) => analyze_claimed(lib, &claimed, done_tx, cancel),
        Ok(None) => {} // already done/running/error, or no job — nothing to jump
        Err(e) => log::warn!("analysis priority claim {path:?}: {e}"),
    }
}

/// The global background analysis worker: one app-lifetime thread that drains a
/// library's job queue whenever asked. Fed a durable FIFO of roots (every queued
/// root is drained, unlike the latest-wins peaks `RequestSlot`); reports each
/// finished asset back so the UI can fill it in. Owns its own `Library`
/// connection per drain, so it never contends with the UI thread's handle beyond
/// WAL's normal write serialization.
///
/// [`AnalysisMsg::Priority`] jumps the backlog: checked before every backlog
/// claim, so the file the user is looking at right now is never stuck behind a
/// large library's worth of queued work. `Drain` messages that arrive while a
/// different root's backlog is being processed are queued, not lost.
fn spawn_analysis_worker(
    workers: &mut Workers,
) -> (mpsc::Sender<AnalysisMsg>, mpsc::Receiver<PathBuf>) {
    let (tx, rx) = mpsc::channel::<AnalysisMsg>();
    let (done_tx, done_rx) = Completion::channel(64, workers.wake.clone());
    workers.spawn(move |cancel, _wake| {
        let mut pending_roots: std::collections::VecDeque<PathBuf> =
            std::collections::VecDeque::new();
        loop {
            if cancel.load(Ordering::Acquire) {
                return;
            }
            let root = if let Some(r) = pending_roots.pop_front() {
                r
            } else {
                match rx.recv() {
                    Ok(AnalysisMsg::Shutdown) => return,
                    Ok(AnalysisMsg::Drain(root)) => root,
                    Ok(AnalysisMsg::Priority { root, path }) => {
                        let mut open = None;
                        handle_priority(&mut open, root, path, &done_tx, &cancel);
                        continue;
                    }
                    Err(_) => return, // channel closed: app shutting down
                }
            };

            let Ok(mut lib) = Library::open(&root) else {
                continue;
            };
            loop {
                if cancel.load(Ordering::Acquire) {
                    return;
                }
                // Priority requests jump the backlog: drain them before every
                // claim so a big backlog can't starve the file being looked at.
                let mut priority_lib = None;
                while let Ok(msg) = rx.try_recv() {
                    if cancel.load(Ordering::Acquire) {
                        return;
                    }
                    match msg {
                        AnalysisMsg::Shutdown => return,
                        AnalysisMsg::Priority { root: proot, path } => {
                            if proot == root {
                                if let Ok(Some(claimed)) =
                                    when_free(&cancel, || lib.claim_path(&path))
                                {
                                    analyze_claimed(&mut lib, &claimed, &done_tx, &cancel);
                                }
                            } else {
                                handle_priority(&mut priority_lib, proot, path, &done_tx, &cancel);
                            }
                        }
                        AnalysisMsg::Drain(r) => {
                            if r != root && !pending_roots.contains(&r) {
                                pending_roots.push_back(r)
                            }
                        }
                    }
                }
                match when_free(&cancel, || lib.claim_next_pending()) {
                    Ok(Some(path)) => analyze_claimed(&mut lib, &path, &done_tx, &cancel),
                    Ok(None) => break, // drained
                    Err(e) => {
                        log::warn!("analysis claim ({}): {e}", root.display());
                        break;
                    }
                }
            }
        }
    });
    (tx, done_rx)
}

/// Result of one [`SampleBrowser::poll`] call. See that method's doc comment
/// for why this exists.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct PollOutcome {
    /// Something was applied this call (results arrived, a scan finished,
    /// analysis completed, a waveform loaded, ...) — the caller should
    /// repaint.
    pub changed: bool,
    /// At least one background subsystem still has outstanding work after
    /// this call — the caller should poll again rather than stop.
    pub pending: bool,
}

/// The most recent operation that did not work.
struct Failure {
    message: String,
    /// The sound that could not be loaded, when that is what failed.
    file: Option<PathBuf>,
}

impl From<String> for Failure {
    fn from(message: String) -> Failure {
        Failure {
            message,
            file: None,
        }
    }
}

impl From<&str> for Failure {
    fn from(message: &str) -> Failure {
        Failure::from(message.to_owned())
    }
}

pub struct SampleBrowser {
    tabs: Vec<TabState>,
    active_tab: usize,
    playback: Option<PlaybackEngine>,
    audio_enabled: bool,
    audio_error: Option<String>,
    volume: std::sync::atomic::AtomicU32,
    looping: bool,
    skip_silence: bool,
    workers: Workers,
    last_error: Option<Failure>,
    /// What is auditioned when there is no device to play it on.
    audition: Audition,
    libraries: Vec<LibraryContext>,
    /// Persistent background worker computing full-source waveforms (latest
    /// request wins, so scrolling past files doesn't queue up work).
    peaks_request: Arc<RequestSlot<Option<PathBuf>>>,
    peaks_result_rx: mpsc::Receiver<(PathBuf, Option<WaveformPeaks>)>,
    /// The file we've most recently asked for full peaks, to avoid re-requesting
    /// every frame. Reset when a new clip is played.
    peaks_requested_for: Option<PathBuf>,
    /// Global background analysis worker: send it a root to drain or a specific
    /// path to jump the backlog for; receive each finished asset's path to
    /// refresh its cached results.
    analysis_tx: mpsc::Sender<AnalysisMsg>,
    analysis_done_rx: mpsc::Receiver<PathBuf>,
    sounds: SoundWorker,
    thumbnails: thumbs::Thumbnails,
    lengths: Lengths,
    /// The filtering that lengths are being read for, by its revision.
    lengths_for: Option<u64>,
    filter_revision: u64,
    /// At most one library is indexed for search by sound at a time.
    indexing: Option<Indexing>,
    /// What the last indexing run left out, so a gap is never silent.
    index_report: Option<(PathBuf, IndexReport)>,
    /// A report being read from an index made earlier.
    reading_report: Option<(PathBuf, mpsc::Receiver<Option<IndexReport>>)>,
    freshness: Freshness,
    /// Newest first. Kept in the person's settings, not in a library, so that
    /// marking a sound never creates files among the samples.
    favorites: Vec<PathBuf>,
    favorites_revision: u64,
    /// Lenses kept for later, newest first.
    lenses: Vec<Lens>,
}

/// Max analysis completions folded into caches per frame, so a fast worker
/// finishing thousands of files can't stall a frame. Leftovers arrive next frame.
const ANALYSIS_DRAIN_PER_FRAME: usize = 32;

fn playable_entry(entries: &[FileEntry], selected: Option<usize>) -> Option<&FileEntry> {
    selected
        .and_then(|index| entries.get(index))
        .filter(|entry| !entry.is_directory)
}

impl SampleBrowser {
    /// `cfg` is read once by the caller (`config::load`, called once at
    /// startup) rather than loaded again here, so a single app startup only
    /// touches disk once for config instead of once per component that
    /// needs it.
    pub fn new(cfg: &PunksConfig) -> Result<Self, BrowserError> {
        Self::with_waker(cfg, Arc::new(|| {}))
    }

    pub fn with_waker(cfg: &PunksConfig, wake: WakeCallback) -> Result<Self, BrowserError> {
        Self::new_inner(cfg, wake, true)
    }
    pub fn without_audio(cfg: &PunksConfig, wake: WakeCallback) -> Result<Self, BrowserError> {
        Self::new_inner(cfg, wake, false)
    }
    fn new_inner(
        cfg: &PunksConfig,
        wake: WakeCallback,
        audio_enabled: bool,
    ) -> Result<Self, BrowserError> {
        let mut workers = Workers::new(wake.clone());
        let (mut playback, audio_error) = if audio_enabled {
            match PlaybackEngine::new() {
                Ok(p) => (Some(p), None),
                Err(e) => (None, Some(e.to_string())),
            }
        } else {
            (
                None,
                Some("Audio output is disabled for this session".into()),
            )
        };
        if let Some(p) = playback.as_mut() {
            p.set_waker(wake);
        }

        // Persistent peaks worker: one full-source waveform computation at a
        // time, latest request wins.
        let peaks_request = Arc::new(RequestSlot::<Option<PathBuf>>::new());
        let (peaks_tx, peaks_result_rx) = Completion::channel(1, workers.wake.clone());
        {
            let peaks_request = Arc::clone(&peaks_request);
            workers.spawn(move |cancel, _wake| {
                while let Some(path) = peaks_request.recv() {
                    if cancel.load(Ordering::Acquire) {
                        break;
                    }
                    let peaks = ensure_waveform_cached(&path, &cancel);
                    if peaks_tx.send((path, peaks)).is_err() {
                        break; // receiver dropped
                    }
                }
            });
        }

        let (analysis_tx, analysis_done_rx) = spawn_analysis_worker(&mut workers);
        let audition = Audition::spawn(&mut workers);

        let sounds = SoundWorker::spawn(&mut workers);
        let thumbnails = thumbs::Thumbnails::spawn(&mut workers);
        let lengths = Lengths::spawn(&mut workers);

        let mut browser = SampleBrowser {
            tabs: vec![TabState::default()],
            active_tab: 0,
            playback,
            audio_enabled,
            audio_error,
            volume: std::sync::atomic::AtomicU32::new(cfg.volume.to_bits()),
            looping: false,
            skip_silence: false,
            workers,
            last_error: None,
            audition,
            libraries: Vec::new(),
            peaks_request,
            peaks_result_rx,
            peaks_requested_for: None,
            analysis_tx,
            analysis_done_rx,
            sounds,
            thumbnails,
            lengths,
            lengths_for: None,
            filter_revision: 0,
            indexing: None,
            index_report: None,
            reading_report: None,
            freshness: Freshness::default(),
            favorites: cfg.favorites.clone(),
            favorites_revision: 0,
            lenses: cfg.lenses.clone(),
        };

        browser.set_volume(cfg.volume);
        browser.set_looping(cfg.settings.loop_preview);
        browser.set_skip_silence(cfg.settings.skip_silence);

        let (valid_tabs, active_idx) = restore_tab_plan(&cfg.tabs, cfg.active_tab);
        if valid_tabs.is_empty() {
            // No persisted tab set (fresh install, a config saved before tabs
            // existed, or every saved directory has since vanished): fall
            // back to the single last-opened directory, exactly as before
            // tabs were persisted.
            if let Some(dir) = cfg.last_directory.as_deref().filter(|p| p.is_dir()) {
                let _ = browser.open_directory(dir);
            }
        } else {
            let _ = browser.open_directory(&valid_tabs[0]);
            for dir in &valid_tabs[1..] {
                browser.new_tab(Some(dir));
            }
            browser.switch_tab(active_idx);
        }

        Ok(browser)
    }

    fn active(&self) -> &TabState {
        &self.tabs[self.active_tab]
    }

    fn active_mut(&mut self) -> &mut TabState {
        &mut self.tabs[self.active_tab]
    }

    /// Fold ready worker results into domain state. The caller runs this after
    /// a completion wake, and during active playback for position updates.
    pub fn poll(&mut self) -> PollOutcome {
        let mut changed = false;
        let mut pending = false;

        if let Some(playback) = self.playback.as_mut() {
            let loading = match playback.status() {
                PlaybackStatus::Loading { file } => Some(file),
                _ => None,
            };
            if let Some(err) = playback.poll() {
                self.last_error = Some(Failure {
                    // A device failure is not the file's fault.
                    file: loading.filter(|_| !matches!(err, PlaybackError::DeviceError(_))),
                    message: err.to_string(),
                });
                changed = true;
            }
        }
        let was_loading = self.audition.loading().is_some();
        if let Some((file, message)) = self.audition.poll() {
            self.last_error = Some(Failure {
                message,
                file: Some(file),
            });
        }
        changed |= was_loading && self.audition.loading().is_none();
        if matches!(
            self.playback_status(),
            PlaybackStatus::Playing { .. } | PlaybackStatus::Loading { .. }
        ) {
            pending = true;
        }

        // Drain every tab's search channel, not just the active one, so a
        // search started in a tab still resolves while another tab is focused.
        let mut rebuild: Vec<usize> = Vec::new();
        let mut search_errors: Vec<String> = Vec::new();
        for (i, tab) in self.tabs.iter_mut().enumerate() {
            if let Some(rx) = &tab.search_rx {
                match rx.try_recv() {
                    Ok(Ok(results)) => {
                        tab.raw_results = Some(results);
                        tab.search_rx = None;
                        rebuild.push(i);
                    }
                    Ok(Err(error)) => {
                        tab.raw_results = Some(Vec::new());
                        tab.search_rx = None;
                        search_errors.push(error);
                        rebuild.push(i);
                    }
                    Err(mpsc::TryRecvError::Disconnected) => {
                        tab.raw_results = Some(Vec::new());
                        tab.search_rx = None;
                        search_errors.push("search worker terminated unexpectedly".into());
                        rebuild.push(i);
                    }
                    Err(mpsc::TryRecvError::Empty) => {}
                }
            }
        }
        if !rebuild.is_empty() {
            changed = true;
        }
        for error in search_errors {
            log::error!("{error}");
            self.last_error = Some(Failure::from(error));
        }
        for i in rebuild {
            self.rebuild_tab_results(i);
        }
        if self.tabs.iter().any(|tab| tab.search_rx.is_some()) {
            pending = true;
        }

        // Drain library scans the same way; on completion, reload the display
        // caches and refresh any tab whose results depend on that library.
        let mut scanned: Vec<usize> = Vec::new();
        let mut scan_errors: Vec<String> = Vec::new();
        for (i, ctx) in self.libraries.iter_mut().enumerate() {
            let Some(rx) = &ctx.scan_rx else { continue };
            match rx.try_recv() {
                Ok(result) => {
                    ctx.scan_rx = None;
                    ctx.scanning = false;
                    ctx.scan_progress = None;
                    match result {
                        Ok(s) => {
                            log::info!(
                                "library scan {}: {} added, {} moved, {} modified, {} missing, {} unchanged, {} errors",
                                ctx.root.display(), s.added, s.moved, s.modified, s.missing, s.unchanged, s.errors
                            );
                            ctx.reload();
                            scanned.push(i);
                        }
                        Err(e) => scan_errors.push(e.to_string()),
                    }
                }
                Err(mpsc::TryRecvError::Disconnected) => {
                    ctx.scan_rx = None;
                    ctx.scanning = false;
                    ctx.scan_progress = None;
                    scan_errors.push("scan thread terminated unexpectedly".into());
                }
                Err(mpsc::TryRecvError::Empty) => {}
            }
        }
        if !scanned.is_empty() || !scan_errors.is_empty() {
            changed = true;
        }
        for e in scan_errors {
            log::error!("library scan: {e}");
            self.last_error = Some(Failure::from(format!("library scan: {e}")));
        }
        if !scanned.is_empty() {
            for i in 0..self.tabs.len() {
                if self.tabs[i]
                    .library_idx
                    .is_some_and(|li| scanned.contains(&li))
                {
                    self.rebuild_tab_results(i);
                }
            }
            // Jobs were enqueued during the scan; kick the worker to drain them.
            for &i in &scanned {
                let root = &self.libraries[i].root;
                self.sounds.forget(root);
                self.freshness.check(root.clone(), &mut self.workers);
                let _ = self
                    .analysis_tx
                    .send(AnalysisMsg::Drain(self.libraries[i].root.clone()));
            }
        }
        if self.libraries.iter().any(|ctx| ctx.scan_rx.is_some()) {
            pending = true;
        }

        // Fold in finished analysis, capped per frame so a fast worker can't
        // stall a frame. Each completion refreshes just that asset's cache;
        // facets are recomputed at most once per touched library per frame
        // (not per completion), so a burst of finishes can't turn this into
        // repeated O(library size) work.
        let mut facets_dirty: std::collections::HashSet<usize> = std::collections::HashSet::new();
        let mut analysis_drained = 0usize;
        for _ in 0..ANALYSIS_DRAIN_PER_FRAME {
            match self.analysis_done_rx.try_recv() {
                Ok(path) => {
                    analysis_drained += 1;
                    if let Some(i) = self.apply_analysis_done(&path) {
                        facets_dirty.insert(i);
                    }
                }
                Err(_) => break,
            }
        }
        if analysis_drained > 0 {
            changed = true;
        }
        // Hit the per-frame cap: more completions were likely still queued
        // behind it, so keep polling instead of treating this as settled.
        if analysis_drained == ANALYSIS_DRAIN_PER_FRAME {
            (self.workers.wake)();
            pending = true;
        }
        for i in facets_dirty {
            self.libraries[i].recompute_facets();
        }

        if self.poll_full_peaks() {
            changed = true;
        }
        if self.poll_health_check() {
            changed = true;
        }
        if self.poll_sounds() {
            changed = true;
        }
        if self.freshness.poll(&mut self.workers) {
            changed = true;
        }
        if self.poll_report() {
            changed = true;
        }
        if self.indexing.is_some() || self.reading_report.is_some() || self.freshness.busy() {
            pending = true;
        }
        if self.libraries.iter().any(|ctx| ctx.health_rx.is_some()) {
            pending = true;
        }
        self.refresh_filter();

        PollOutcome { changed, pending }
    }

    /// Fold in a finished health check, if one is running. One-shot (unlike
    /// the scan/analysis workers, there's no partial progress to stream —
    /// the background thread sends its whole `Vec<HealthIssue>` once, when
    /// the walk finishes). Returns whether anything changed.
    fn poll_health_check(&mut self) -> bool {
        let mut changed = false;
        for ctx in &mut self.libraries {
            let Some(rx) = &ctx.health_rx else { continue };
            match rx.try_recv() {
                Ok(issues) => {
                    ctx.health_issues = Some(issues);
                    ctx.health_rx = None;
                    changed = true;
                }
                Err(mpsc::TryRecvError::Disconnected) => {
                    log::error!("health check thread terminated unexpectedly");
                    ctx.health_rx = None;
                    changed = true;
                }
                Err(mpsc::TryRecvError::Empty) => {}
            }
        }
        changed
    }

    /// Kick off / receive the full-source waveform for the current clip. A long
    /// file only shows its preview peaks until this fills in the whole shape,
    /// which is also what makes the entire source scrubbable. Returns whether
    /// a finished waveform was applied.
    fn poll_full_peaks(&mut self) -> bool {
        // Request once per loaded clip. A truncated (long) clip needs this to
        // get its whole-source shape and become fully scrubbable; a short clip's
        // preview peaks are already the full waveform on screen, but we still
        // request it so its waveform gets *persisted* to the cache — the whole
        // point of the cache is zero recompute after restart, and short one-shots
        // are the common case. Deduped by `peaks_requested_for`, latest-wins via
        // the RequestSlot, so rapid scrolling only caches files you dwell on.
        if let Some(file) = self.current_file().map(Path::to_path_buf) {
            if self.peaks_requested_for.as_deref() != Some(&file) {
                self.peaks_requested_for = Some(file.clone());
                self.peaks_request.send(Some(file));
            }
        }

        // Apply any finished waveform to the engine (dropped if it no longer
        // matches the current file — the user moved on).
        let mut changed = false;
        while let Ok((path, peaks)) = self.peaks_result_rx.try_recv() {
            if let Some(peaks) = peaks {
                match self.playback.as_mut() {
                    Some(p) => p.set_full_peaks(&path, peaks),
                    None => self.audition.set_full_peaks(&path, peaks),
                }
                changed = true;
            }
        }
        changed
    }

    pub fn open_directory(&mut self, path: &Path) -> Result<(), BrowserError> {
        let listing = match filesystem::list_directory(path) {
            Ok(listing) => listing,
            Err(error) => {
                self.last_error =
                    Some(Failure::from(format!("open directory {:?}: {error}", path)));
                return Err(error.into());
            }
        };
        {
            let tab = self.active_mut();
            tab.history = vec![path.to_path_buf()];
            tab.listing = Some(listing);
            tab.selected = None;
            tab.selection.clear();
            tab.listing_revision = tab.listing_revision.wrapping_add(1);
            // Browse is a fresh start for this tab: drop the filters too.
            tab.tag_filter.clear();
            tab.fact_filter = FactFilter::default();
        }
        self.last_error = None;
        self.note_visit();
        self.clear_search();
        self.attach_library_for_active();
        // A library being scanned is checked once that is done.
        if self.library_state() != LibraryState::Scanning {
            self.check_index();
        }
        Ok(())
    }

    pub fn navigate_into(&mut self, index: usize) -> Result<(), BrowserError> {
        let path = {
            let entry = self.entries().get(index).ok_or(BrowserError::NoSelection)?;
            if !entry.is_directory {
                return Err(BrowserError::NoSelection);
            }
            entry.path.clone()
        };

        let listing = match filesystem::list_directory(&path) {
            Ok(listing) => listing,
            Err(error) => {
                self.last_error = Some(Failure::from(format!(
                    "enter directory {:?}: {error}",
                    path
                )));
                return Err(error.into());
            }
        };
        let tab = self.active_mut();
        tab.history.push(path);
        tab.listing = Some(listing);
        tab.selected = None;
        tab.selection.clear();
        tab.listing_revision = tab.listing_revision.wrapping_add(1);
        self.last_error = None;
        self.note_visit();
        self.clear_search();
        self.attach_library_for_active();
        Ok(())
    }

    pub fn navigate_up(&mut self) -> Result<(), BrowserError> {
        let Some(path) = self
            .current_directory()
            .and_then(Path::parent)
            .map(Path::to_path_buf)
        else {
            return Ok(());
        };
        let listing = match filesystem::list_directory(&path) {
            Ok(listing) => listing,
            Err(error) => {
                self.last_error = Some(Failure::from(format!("navigate to {:?}: {error}", path)));
                return Err(error.into());
            }
        };
        let tab = self.active_mut();
        // The way down stays in the breadcrumbs when there was one.
        tab.history.pop();
        if tab.history.last() != Some(&path) {
            tab.history = vec![path];
        }
        tab.listing = Some(listing);
        tab.selected = None;
        tab.selection.clear();
        tab.listing_revision = tab.listing_revision.wrapping_add(1);
        self.last_error = None;
        self.note_visit();
        self.clear_search();
        self.attach_library_for_active();
        Ok(())
    }

    pub fn navigate_to_breadcrumb(&mut self, level: usize) -> Result<(), BrowserError> {
        if level >= self.active().history.len() {
            return Ok(());
        }
        let path = self.active().history[level].clone();
        let listing = match filesystem::list_directory(&path) {
            Ok(listing) => listing,
            Err(error) => {
                self.last_error = Some(Failure::from(format!("navigate to {:?}: {error}", path)));
                return Err(error.into());
            }
        };
        let tab = self.active_mut();
        tab.history.truncate(level + 1);
        tab.listing = Some(listing);
        tab.selected = None;
        tab.selection.clear();
        tab.listing_revision = tab.listing_revision.wrapping_add(1);
        self.last_error = None;
        self.note_visit();
        self.clear_search();
        self.attach_library_for_active();
        Ok(())
    }

    /// The folder now shown becomes the newest visit, and any ahead are dropped.
    fn note_visit(&mut self) {
        const KEPT: usize = 100;
        let tab = self.active_mut();
        if tab.visits.get(tab.visit) == Some(&tab.history) {
            return;
        }
        tab.visits.truncate(tab.visit + 1);
        tab.visits.push(tab.history.clone());
        if tab.visits.len() > KEPT {
            tab.visits.remove(0);
        }
        tab.visit = tab.visits.len() - 1;
    }

    pub fn can_go_back(&self) -> bool {
        self.active().visit > 0
    }

    pub fn can_go_forward(&self) -> bool {
        self.active().visit + 1 < self.active().visits.len()
    }

    /// Show the folder visited before this one, or after it again.
    pub fn go_back(&mut self) -> Result<(), BrowserError> {
        self.go_to_visit(self.active().visit.checked_sub(1))
    }

    pub fn go_forward(&mut self) -> Result<(), BrowserError> {
        self.go_to_visit(self.active().visit.checked_add(1))
    }

    fn go_to_visit(&mut self, visit: Option<usize>) -> Result<(), BrowserError> {
        let Some(visit) = visit.filter(|&v| v < self.active().visits.len()) else {
            return Ok(());
        };
        let history = self.active().visits[visit].clone();
        let path = history.last().cloned().unwrap_or_default();
        let listing = match filesystem::list_directory(&path) {
            Ok(listing) => listing,
            Err(error) => {
                self.last_error = Some(Failure::from(format!("return to {path:?}: {error}")));
                return Err(error.into());
            }
        };
        let tab = self.active_mut();
        tab.visit = visit;
        tab.history = history;
        tab.listing = Some(listing);
        tab.selected = None;
        tab.selection.clear();
        tab.listing_revision = tab.listing_revision.wrapping_add(1);
        self.last_error = None;
        self.clear_search();
        self.attach_library_for_active();
        Ok(())
    }

    // --- Favorites ------------------------------------------------------------

    pub fn is_favorite(&self, path: &Path) -> bool {
        self.favorites.iter().any(|f| f == path)
    }

    pub fn favorite_count(&self) -> usize {
        self.favorites.len()
    }

    /// Changes whenever a mark does.
    pub fn favorites_revision(&self) -> u64 {
        self.favorites_revision
    }

    pub fn set_favorite(&mut self, path: &Path, marked: bool) {
        if self.is_favorite(path) == marked {
            return;
        }
        self.favorites.retain(|f| f != path);
        if marked {
            self.favorites.insert(0, path.to_path_buf());
        }
        self.favorites_revision += 1;
    }

    /// List the favorites in place of the folder. Files that cannot be found,
    /// such as those on a drive that is not connected, are left out but kept.
    pub fn show_favorites(&mut self) {
        self.clear_search();
        let entry = |path: &PathBuf| {
            let size_bytes = std::fs::metadata(path).ok().filter(|m| m.is_file())?.len();
            let text = |s: Option<&std::ffi::OsStr>| Some(s?.to_string_lossy().into_owned());
            Some(FileEntry {
                name: text(path.file_name())?,
                extension: text(path.extension())?.to_ascii_lowercase(),
                size_bytes,
                is_directory: false,
                path: path.clone(),
            })
        };
        let entries = self.favorites.iter().filter_map(entry).collect();
        self.active_mut().favorites = Some(Favorites {
            entries,
            selected: None,
        });
    }

    pub fn close_favorites(&mut self) {
        self.active_mut().favorites = None;
    }

    pub fn favorites_listed(&self) -> bool {
        self.active().favorites.is_some()
    }

    pub fn entries(&self) -> &[FileEntry] {
        self.active()
            .listing
            .as_ref()
            .map(|l| l.entries.as_slice())
            .unwrap_or(&[])
    }

    pub fn current_directory(&self) -> Option<&Path> {
        self.active().history.last().map(PathBuf::as_path)
    }

    /// Update the directory portion of persisted settings from the live tabs.
    /// GUI hosts may retain other settings from the loaded configuration.
    pub fn update_config(&self, config: &mut PunksConfig) {
        config.favorites.clone_from(&self.favorites);
        config.lenses.clone_from(&self.lenses);
        config.tabs.clear();
        config.active_tab = 0;
        for (index, tab) in self.tabs.iter().enumerate() {
            if let Some(directory) = tab.history.last() {
                if index == self.active_tab {
                    config.active_tab = config.tabs.len();
                }
                config.tabs.push(directory.clone());
            }
        }
        config.last_directory = config.tabs.get(config.active_tab).cloned();
    }

    pub fn breadcrumbs(&self) -> Vec<String> {
        self.active()
            .history
            .iter()
            .map(|p| {
                p.file_name()
                    .map(|n| n.to_string_lossy().into_owned())
                    .unwrap_or_else(|| p.to_string_lossy().into_owned())
            })
            .collect()
    }
    pub fn can_navigate_up(&self) -> bool {
        self.current_directory().and_then(Path::parent).is_some()
    }

    /// Plain select: cursor and the marked set both collapse to just `index` —
    /// what a keyboard step or an unmodified click does.
    pub fn select(&mut self, index: usize) {
        if index < self.entries().len() {
            self.last_error = None;
            let is_directory = self.entries()[index].is_directory;
            let tab = self.active_mut();
            tab.selected = Some(index);
            tab.selection = if is_directory {
                Vec::new()
            } else {
                vec![index]
            };
        }
    }

    pub fn selected(&self) -> Option<usize> {
        self.active().selected
    }

    /// The marked set for batch operations. Empty until the user multi-selects
    /// (Ctrl/Cmd- or Shift-click); a plain `select` collapses it to one entry.
    pub fn selection(&self) -> &[usize] {
        &self.active().selection
    }

    /// Revision of the active browse listing's index space.
    pub fn browse_revision(&self) -> u64 {
        self.active().listing_revision
    }

    /// Commit application-owned native multi-select state for browse rows.
    /// Directories remain cursor/navigation targets but never batch targets.
    pub fn set_browse_selection(&mut self, mut selection: Vec<usize>, cursor: Option<usize>) {
        let entries = self.entries();
        selection.retain(|&i| entries.get(i).is_some_and(|entry| !entry.is_directory));
        selection.sort_unstable();
        selection.dedup();
        let cursor = cursor.filter(|&i| i < entries.len());
        let tab = self.active_mut();
        tab.selection = selection;
        tab.selected = cursor;
    }

    /// Absolute paths of every marked, non-directory row — the input to batch
    /// operations (batch tag today; batch override/metadata are a next pass).
    pub fn selection_paths(&self) -> Vec<PathBuf> {
        if let Some(results) = self.active().search_results.as_ref() {
            return self
                .active()
                .search_selection
                .iter()
                .filter_map(|&i| results.get(i))
                .map(|entry| entry.path.clone())
                .collect();
        }
        let entries = self.entries();
        self.active()
            .selection
            .iter()
            .filter_map(|&i| entries.get(i))
            .filter(|e| !e.is_directory)
            .map(|e| e.path.clone())
            .collect()
    }

    /// What the active tab lists now: similar sounds, text results or a folder.
    pub fn rows(&self) -> &[FileEntry] {
        if let Some(similar) = self.similar() {
            &similar.entries
        } else if let Some(filtered) = self.filtered() {
            &filtered.entries
        } else {
            self.listing()
        }
    }

    /// The favorites, text results or folder of the active tab, unfiltered.
    pub fn listing(&self) -> &[FileEntry] {
        if let Some(favorites) = &self.active().favorites {
            &favorites.entries
        } else if self.is_in_search_mode() {
            self.search_results().unwrap_or(&[])
        } else {
            self.entries()
        }
    }

    // --- Filter ---------------------------------------------------------------

    pub fn filter(&self) -> &ListFilter {
        &self.active().filter
    }

    pub fn set_filter(&mut self, filter: ListFilter) {
        let tab = self.active_mut();
        if tab.filter != filter {
            tab.filter = filter;
            tab.filtered = None;
        }
        self.refresh_filter();
    }

    /// Changes with the filter and with the listing it is applied to, but not as
    /// rows are added at the end. `None` while nothing is filtered.
    pub fn filter_revision(&self) -> Option<u64> {
        self.filtered().map(|filtered| filtered.revision)
    }

    /// How much of the listing has been filtered, while lengths are being read.
    pub fn filter_progress(&self) -> Option<(usize, usize)> {
        let (done, total) = (self.filtered()?.checked(), self.listing().len());
        (done < total).then_some((done, total))
    }

    /// The index in [`listing`](Self::listing) of a row.
    pub fn listing_index(&self, row: usize) -> Option<usize> {
        match self.filtered() {
            Some(filtered) => filtered.source(row),
            None => Some(row),
        }
    }

    fn filter_base(&self) -> Base {
        let tab = self.active();
        Base {
            listing_revision: tab.listing_revision,
            search_revision: tab.search_revision,
            favorites: tab.favorites.is_some(),
        }
    }

    /// `None` also between a change of the listing and the next
    /// [`refresh_filter`](Self::refresh_filter), so that no index is ever taken
    /// for one into another listing.
    fn filtered(&self) -> Option<&Filtered> {
        let filtered = self.active().filtered.as_ref()?;
        (self.similar().is_none() && filtered.base == self.filter_base()).then_some(filtered)
    }

    /// Apply the filter to what the active tab lists now. [`poll`](Self::poll)
    /// does this; a caller that changes the listing and goes on to use its rows
    /// does too.
    pub fn refresh_filter(&mut self) {
        if self.active().filter.is_empty() {
            self.active_mut().filtered = None;
            if self.lengths_for.take().is_some() {
                self.lengths.request(std::iter::empty());
            }
            return;
        }
        let base = self.filter_base();
        let made = self.active_mut().filtered.take();
        let mut filtered = made.filter(|made| made.base == base).unwrap_or_else(|| {
            self.filter_revision += 1;
            Filtered::new(base, self.filter_revision)
        });
        let listing = self.listing();
        filtered.extend(listing, self.filter(), &self.lengths);
        if filtered.checked() < listing.len() && self.lengths_for != Some(filtered.revision) {
            self.lengths
                .request(filter::unread(listing, filtered.checked(), self.filter()));
            self.lengths_for = Some(filtered.revision);
        }
        self.active_mut().filtered = Some(filtered);
    }

    /// The selected index into [`rows`](Self::rows).
    pub fn selected_row(&self) -> Option<usize> {
        if let Some(similar) = self.similar() {
            return similar.selected;
        }
        let selected = if let Some(favorites) = &self.active().favorites {
            favorites.selected
        } else if self.is_in_search_mode() {
            self.search_selected()
        } else {
            self.selected()
        };
        match self.filtered() {
            Some(filtered) => filtered.row_of(selected?),
            None => selected,
        }
    }

    pub fn select_row(&mut self, index: usize) {
        if self.similar().is_some() {
            let similar = self.active_mut().similar.as_mut().expect("checked above");
            if index < similar.entries.len() {
                similar.selected = Some(index);
                self.last_error = None;
            }
            return;
        }
        let Some(index) = self.listing_index(index) else {
            return;
        };
        if let Some(favorites) = &mut self.active_mut().favorites {
            if index < favorites.entries.len() {
                favorites.selected = Some(index);
                self.last_error = None;
            }
        } else if self.is_in_search_mode() {
            self.select_search_result(index);
        } else {
            self.select(index);
        }
    }

    // --- Row thumbnails -------------------------------------------------------

    /// Ask for thumbnails of the files among `count` rows from `first`, in row
    /// order. Replaces the previous request: rows no longer asked for are not
    /// computed. They arrive on background threads, which call the waker.
    pub fn request_thumbnails(&self, first: usize, count: usize) {
        let files = self.rows().iter().skip(first).take(count);
        let paths = files.filter(|e| !e.is_directory).map(|e| e.path.clone());
        self.thumbnails.request(paths.collect());
    }

    /// `None` until computed.
    pub fn thumbnail(&self, path: &Path) -> Option<Thumbnail> {
        self.thumbnails.get(path)
    }

    /// Changes when any thumbnail does.
    pub fn thumbnail_version(&self) -> u64 {
        self.thumbnails.version()
    }

    /// Whether requested thumbnails are still being worked on.
    pub fn thumbnails_pending(&self) -> bool {
        self.thumbnails.pending()
    }

    // --- Search by sound ------------------------------------------------------

    /// Rank the library around the current folder by likeness to `reference`,
    /// which may be any audio file. Results arrive through [`poll`](Self::poll).
    pub fn find_similar(&mut self, reference: &Path, part: MatchPart) {
        let Some(root) = self.sound_root() else {
            self.last_error = Some(Failure::from("Open a sample folder to search it by sound"));
            return;
        };
        self.last_error = None;
        self.freshness.check_if_old(root.clone(), &mut self.workers);
        let mut next = self.sounds.find(root, reference.to_path_buf(), part);
        if let Some(mut old) = self.active_mut().similar.take() {
            old.mark_step();
            // Another part of the same sound ranks the same choice anew.
            if old.reference == reference {
                next.keep_selected();
            }
            next.keep_showing(old);
        }
        let here = next.trail.get(next.at).map(|s| s.reference.as_path());
        if here != Some(reference) {
            next.trail.truncate(next.at + 1);
            next.trail.push(sounds::Step {
                reference: reference.to_path_buf(),
                part,
                selected: None,
            });
            next.at = next.trail.len() - 1;
        }
        self.active_mut().similar = Some(next);
    }

    /// Hold every later search up for this long, to see what is shown meanwhile. For
    /// tests and pictures of the interface.
    pub fn hold_searches(&mut self, held: Duration) {
        self.sounds.held = held;
    }

    /// Return to the sound searched with before this one, with the result that
    /// was chosen there, or forward again.
    pub fn similar_back(&mut self) {
        self.similar_to(|at| at.checked_sub(1));
    }

    pub fn similar_forward(&mut self) {
        self.similar_to(|at| at.checked_add(1));
    }

    fn similar_to(&mut self, to: impl Fn(usize) -> Option<usize>) {
        let Some(old) = &mut self.active_mut().similar else {
            return;
        };
        let Some(at) = to(old.at).filter(|&at| at < old.trail.len()) else {
            return;
        };
        old.mark_step();
        let step = old.trail[at].clone();
        let root = old.root.clone();
        self.last_error = None;
        let mut next = self.sounds.find(root, step.reference, step.part);
        let old = self.active_mut().similar.take().expect("checked above");
        next.keep_showing(old);
        next.at = at;
        next.reselect = step.selected;
        self.active_mut().similar = Some(next);
    }

    pub fn close_similar(&mut self) {
        self.last_error = None;
        self.active_mut().similar = None;
    }

    pub fn similar(&self) -> Option<&SimilarSearch> {
        self.active().similar.as_ref()
    }

    /// List only these of the sounds [found](SimilarSearch::found), by their rank,
    /// or all of them again for none. Selects the file given, if it is among them.
    pub fn pick_similar(&mut self, ranks: &[usize], select: Option<PathBuf>) {
        if self.similar().is_some() {
            let similar = self.active_mut().similar.as_mut().expect("checked above");
            similar.pick(ranks, select);
        }
    }

    /// Select a sound by its rank among those found, listed or not.
    pub fn choose_similar(&mut self, rank: usize) {
        if self.similar().is_some() {
            let similar = self.active_mut().similar.as_mut().expect("checked above");
            similar.choose(rank);
            self.last_error = None;
        }
    }

    /// Put the sounds found in the order of a lens, or closest first again.
    pub fn set_lens(&mut self, lens: Lens) {
        if self.similar().is_some() {
            let similar = self.active_mut().similar.as_mut().expect("checked above");
            similar.set_lens(lens);
        }
    }

    pub fn lenses(&self) -> &[Lens] {
        &self.lenses
    }

    /// Keep a lens for later searches, or keep it no longer. One that leans the same
    /// way takes the place of the old one.
    pub fn keep_lens(&mut self, lens: Lens, keep: bool) {
        let lens = lens.sane();
        self.lenses.retain(|kept| !kept.same_direction(&lens));
        if keep && lens != Lens::default() {
            self.lenses.insert(0, lens);
            self.lenses.truncate(LENSES_KEPT);
        }
    }

    /// Similar sounds behind [`rows`](Self::rows), when that is what it lists: from the
    /// moment a search is asked for, before there are any, until it is closed.
    pub fn similar_rows(&self) -> Option<&[SimilarSound]> {
        self.similar().map(SimilarSearch::sounds)
    }

    /// The library that a search by sound covers, or the folder that would
    /// become one.
    pub fn sound_root(&self) -> Option<PathBuf> {
        if let Some(i) = self.active().library_idx {
            return Some(self.libraries[i].root.clone());
        }
        self.current_directory().map(Path::to_path_buf)
    }

    /// Prepare the current folder's library for search by sound, creating the
    /// library if there is none. Like [`init_library`](Self::init_library), this
    /// must stay behind a clearly labelled action.
    pub fn index_sounds(&mut self) {
        if self.indexing.is_some() {
            self.last_error = Some(Failure::from("Another folder is still being indexed"));
        } else if let Some(root) = self.sound_root() {
            self.last_error = None;
            self.index_report = None;
            self.reading_report = None;
            self.indexing = Some(Indexing::start(root, &mut self.workers));
        }
    }

    /// How many files of the current library its search index does not reflect:
    /// new, changed or removed. [`index_sounds`](Self::index_sounds) brings it
    /// up to date. 0 when there is no index. Looked up in the background when a
    /// folder is opened, searched or indexed.
    pub fn stale_files(&self) -> usize {
        let root = self.sound_root();
        root.map_or(0, |r| self.freshness.stale_files(&r))
    }

    /// Whether the current library can be searched by sound.
    pub fn is_indexed(&self) -> bool {
        self.sound_root()
            .is_some_and(|r| self.freshness.indexed(&r))
    }

    fn check_index(&mut self) {
        if let Some(root) = self.sound_root() {
            self.freshness.check(root, &mut self.workers);
        }
    }

    /// The library being indexed, with `(done, total)`. The total is 0 while its
    /// files are being listed.
    pub fn index_progress(&self) -> Option<(&Path, usize, usize)> {
        let indexing = self.indexing.as_ref()?;
        let (done, total) = indexing.progress();
        Some((&indexing.root, done, total))
    }

    pub fn index_report(&self) -> Option<&(PathBuf, IndexReport)> {
        self.index_report.as_ref()
    }

    /// Have [`index_report`](Self::index_report) say what the current library's
    /// index holds, also when it was made by an earlier run of the program.
    pub fn read_index_report(&mut self) {
        let Some(root) = self.sound_root() else {
            return;
        };
        let known = |r: &Path| r == root;
        if self.indexing.is_some()
            || self.index_report.as_ref().is_some_and(|r| known(&r.0))
            || self.reading_report.as_ref().is_some_and(|r| known(&r.0))
        {
            return;
        }
        let (tx, rx) = Completion::channel(1, self.workers.wake.clone());
        let folder = root.clone();
        self.workers.spawn(move |_cancel, _wake| {
            let report = similarity::report(&folder);
            if let Err(e) = &report {
                log::info!("no index report for {}: {e}", folder.display());
            }
            let _ = tx.send(report.ok());
        });
        self.reading_report = Some((root, rx));
    }

    fn poll_report(&mut self) -> bool {
        let Some((_, rx)) = &self.reading_report else {
            return false;
        };
        let found = match rx.try_recv() {
            Err(mpsc::TryRecvError::Empty) => return false,
            found => found.ok().flatten(),
        };
        let (root, _) = self.reading_report.take().expect("read above");
        match found {
            Some(report) => {
                self.index_report = Some((root, report));
                true
            }
            None => false,
        }
    }

    fn poll_sounds(&mut self) -> bool {
        let mut changed = false;
        while let Ok(answer) = self.sounds.rx.try_recv() {
            let ticket = match &answer {
                sounds::Answer::Reference { ticket, .. } => *ticket,
                sounds::Answer::Found(found) => found.ticket,
                sounds::Answer::Shapes { ticket, .. } => *ticket,
            };
            let mut open = self.tabs.iter_mut().filter_map(|t| t.similar.as_mut());
            if let Some(similar) = open.find(|s| s.ticket == ticket) {
                match answer {
                    sounds::Answer::Reference { sound, .. } => similar.set_reference(sound),
                    sounds::Answer::Found(found) => similar.apply(found),
                    sounds::Answer::Shapes { shapes, .. } => {
                        similar.set_shapes(shapes);
                    }
                }
                changed = true;
            }
        }
        for similar in self.tabs.iter_mut().filter_map(|t| t.similar.as_mut()) {
            changed |= similar.stage_changed();
        }
        let Some(result) = self.indexing.as_ref().and_then(Indexing::finished) else {
            return changed;
        };
        let root = self.indexing.take().expect("finished above").root;
        match result {
            Ok(report) => {
                self.index_report = Some((root.clone(), report));
                self.sounds.forget(&root);
                self.freshness.check(root.clone(), &mut self.workers);
                // Indexing may have created the library or changed its files.
                if let Some(i) = self.libraries.iter().position(|c| c.root == root) {
                    self.libraries[i].reload();
                } else {
                    self.attach_library_for_active();
                }
                for tab in &mut self.tabs {
                    // Searches waiting for an index, and results from the old one.
                    if let Some(old) = tab.similar.take_if(|s| s.root == root) {
                        let reference = old.reference.clone();
                        let mut next = self.sounds.find(root.clone(), reference, old.part);
                        next.keep_showing(old);
                        next.keep_selected();
                        tab.similar = Some(next);
                    }
                }
            }
            Err(e) => {
                self.last_error = Some(Failure::from(format!("Indexing {}: {e}", root.display())))
            }
        }
        true
    }

    pub fn play_selected(&mut self) {
        let path = playable_entry(self.rows(), self.selected_row()).map(|entry| entry.path.clone());

        if let Some(path) = path {
            self.play_file(&path);
        }
    }

    /// Open the folder a sound is in, with the sound selected there.
    pub fn reveal(&mut self, path: &Path) -> Result<(), BrowserError> {
        let folder = path.parent().ok_or(BrowserError::NoSelection)?;
        self.open_directory(folder)?;
        if let Some(index) = self.entries().iter().position(|e| e.path == path) {
            self.select(index);
        }
        Ok(())
    }

    /// Play the selected sound from `seconds` into it.
    pub fn play_selected_from(&mut self, seconds: f64) {
        let path = playable_entry(self.rows(), self.selected_row()).map(|entry| entry.path.clone());
        if let Some(path) = path {
            self.play_from(&path, seconds);
        }
    }

    pub fn play_file(&mut self, path: &Path) {
        self.play_from(path, 0.0);
    }

    fn play_from(&mut self, path: &Path, seconds: f64) {
        self.last_error = None;
        self.peaks_requested_for = None;
        self.prioritize_analysis(path);
        if self.playback.is_none() && self.audio_enabled {
            match PlaybackEngine::new() {
                Ok(mut p) => {
                    p.set_waker(self.workers.wake.clone());
                    p.set_volume(self.volume());
                    p.set_looping(self.looping);
                    p.set_skip_silence(self.skip_silence);
                    self.playback = Some(p);
                    self.audio_error = None;
                }
                Err(e) => self.audio_error = Some(e.to_string()),
            }
        }
        if let Some(p) = self.playback.as_mut() {
            // Until just now there may have been no device.
            self.audition.clear();
            p.play_from(path, Duration::from_secs_f64(seconds.clamp(0.0, 1e9)));
        } else {
            self.last_error = self.audio_error.clone().map(Failure::from);
            self.audition.load(path);
        }
    }

    /// Ask the analysis worker to jump its backlog for `path` — the file the
    /// user just selected — so its facts don't wait behind a large library's
    /// FIFO queue. A no-op outside a library or once already analyzed.
    fn prioritize_analysis(&self, path: &Path) {
        if let Some(root) = self.library_for_path(path).map(|c| c.root.clone()) {
            let _ = self.analysis_tx.send(AnalysisMsg::Priority {
                root,
                path: path.to_path_buf(),
            });
        }
    }

    pub fn stop(&mut self) {
        if let Some(p) = self.playback.as_mut() {
            p.stop();
        }
    }

    pub fn pause(&mut self) {
        if let Some(p) = self.playback.as_mut() {
            p.pause();
        }
    }

    pub fn resume(&mut self) {
        if let Some(p) = self.playback.as_mut() {
            p.resume();
        }
    }

    pub fn playback_status(&self) -> PlaybackStatus {
        match &self.playback {
            Some(p) => p.status(),
            None => match self.audition.loading() {
                Some(file) => PlaybackStatus::Loading {
                    file: file.to_path_buf(),
                },
                None => PlaybackStatus::Idle,
            },
        }
    }

    /// Whether the active browse/search selection names a playable file.
    /// Directories and stale selections deliberately return false so the
    /// transport cannot advertise a Play action that will no-op.
    pub fn has_playable_selection(&self) -> bool {
        if let Some(results) = self.active().search_results.as_ref() {
            return playable_entry(results, self.active().search_selected).is_some();
        }
        playable_entry(self.entries(), self.active().selected).is_some()
    }

    pub fn last_error(&self) -> Option<&str> {
        Some(&self.last_error.as_ref()?.message)
    }

    /// The sound [`last_error`](Self::last_error) is about, when it could not be
    /// loaded.
    pub fn error_file(&self) -> Option<&Path> {
        self.last_error.as_ref()?.file.as_deref()
    }

    pub fn waveform_peaks(&self) -> Option<&WaveformPeaks> {
        match &self.playback {
            Some(p) => p.waveform_peaks(),
            None => self.audition.peaks(),
        }
    }

    /// Container metadata + preview info for the current track (global, like
    /// playback). `None` when nothing is loaded.
    pub fn current_track_info(&self) -> Option<&TrackInfo> {
        match &self.playback {
            Some(p) => p.current_info(),
            None => self.audition.info(),
        }
    }

    /// The loaded track's path, or `None` when nothing is loaded.
    pub fn current_file(&self) -> Option<&Path> {
        match &self.playback {
            Some(p) => p.current_file(),
            None => self.audition.file(),
        }
    }
    pub fn audio_available(&self) -> bool {
        self.playback.is_some()
    }
    pub fn audio_error(&self) -> Option<&str> {
        self.audio_error.as_deref()
    }
    pub fn asset_identity(&self, path: &Path) -> String {
        if let Some(ctx) = self.library_for_path(path) {
            if let Ok(Some(uuid)) = ctx.lib.asset_uuid_for(path) {
                return format!("asset:{uuid}");
            }
        }
        Self::path_identity(path)
    }

    /// Whether `identity` was given for `path`. A scan puts the library's own
    /// identity in the place of the path's, and a listing made before that is
    /// still right about which file a row is.
    pub fn is_identity(&self, path: &Path, identity: &str) -> bool {
        identity == Self::path_identity(path) || identity == self.asset_identity(path)
    }

    fn path_identity(path: &Path) -> String {
        use sha2::{Digest, Sha256};

        let digest = Sha256::digest(path.as_os_str().as_encoded_bytes());
        let mut identity = String::with_capacity(5 + digest.len() * 2);
        identity.push_str("path:");
        for byte in digest {
            use std::fmt::Write as _;
            let _ = write!(identity, "{byte:02x}");
        }
        identity
    }

    /// The most-specific library owning `path`, if any (longest matching root, so
    /// a nested library wins over its parent).
    fn library_for_path(&self, path: &Path) -> Option<&LibraryContext> {
        self.libraries
            .iter()
            .filter(|c| path.starts_with(&c.root))
            .max_by_key(|c| c.root.as_os_str().len())
    }

    /// Analysis results for the loaded track, once the worker has computed them.
    /// This is the raw *detected* report (drives the levels line + pending state);
    /// the categorical facts line resolves overrides via [`current_resolved`].
    /// `None` outside a library or before results land.
    pub fn current_analysis(&self) -> Option<AnalysisReport> {
        let path = self.current_file()?;
        self.library_for_path(path)?.analysis.get(path).cloned()
    }

    /// The raw analyzer value for `metric` on `path` (no override applied).
    pub fn detected_fact(&self, path: &Path, metric: &str) -> Option<Fact> {
        let ctx = self.library_for_path(path)?;
        detected_fact_of(ctx.analysis.get(path)?, metric)
    }

    /// The stored override row for `metric` on `path`, if any: `Some(None)`
    /// means explicitly marked absent (e.g. atonal/non-metrical); `Some(Some(f))`
    /// is a value override; `None` means no override row (falls back to
    /// detected). Mirrors [`Library::overrides`](punks_library::Library) exactly,
    /// so the popup can tell "no override" from "marked N/A" apart.
    pub fn override_state(&self, path: &Path, metric: &str) -> Option<Option<Fact>> {
        let ctx = self.library_for_path(path)?;
        ctx.overrides.get(path)?.get(metric).cloned()
    }

    /// The effective value for `metric` on `path`: override wins, else detected.
    pub fn resolved_fact(&self, path: &Path, metric: &str) -> Option<Fact> {
        let ctx = self.library_for_path(path)?;
        resolve_fact(ctx.analysis.get(path), ctx.overrides.get(path), metric)
    }

    /// The effective value for `metric` on the loaded track (for the readout).
    pub fn current_resolved(&self, metric: &str) -> Option<Fact> {
        let path = self.current_file()?;
        self.resolved_fact(path, metric)
    }

    /// Set a user override for `metric` on `path` and refresh the caches so the
    /// UI reflects it next frame. Undoable (see `command.rs`). No-op outside a
    /// library.
    pub fn set_override(&mut self, path: &Path, metric: &str, value: Fact) {
        let Some(li) = self.library_index_for(path) else {
            return;
        };
        let cmd = SetOverrideCommand::new(path.to_path_buf(), metric, OverrideAction::Set(value));
        self.execute_command(li, Box::new(cmd));
    }

    /// Mark `metric` on `path` explicitly absent (e.g. "this sound has no key") —
    /// hides the detected guess, unlike [`clear_override`](Self::clear_override)
    /// which reveals it. Undoable. No-op outside a library.
    pub fn mark_absent(&mut self, path: &Path, metric: &str) {
        let Some(li) = self.library_index_for(path) else {
            return;
        };
        let cmd = SetOverrideCommand::new(path.to_path_buf(), metric, OverrideAction::MarkAbsent);
        self.execute_command(li, Box::new(cmd));
    }

    /// Clear a user override (a value override or an absent mark) for `metric`
    /// on `path`; the value falls back to detected. Undoable. No-op outside a
    /// library.
    pub fn clear_override(&mut self, path: &Path, metric: &str) {
        let Some(li) = self.library_index_for(path) else {
            return;
        };
        let cmd = SetOverrideCommand::new(path.to_path_buf(), metric, OverrideAction::Clear);
        self.execute_command(li, Box::new(cmd));
    }

    /// Per-field write status for the metadata panel: whether `field` can be
    /// written to `path` and the byte limit it's truncated to if the format
    /// bounds it (`None` = unbounded or not writable). One backend build (a
    /// file-header read for WAV) — callers that poll every frame should cache
    /// the result themselves. Outside a library nothing is writable.
    pub fn metadata_field_status(&self, path: &Path, field: Field) -> (Capability, Option<usize>) {
        if self.library_for_path(path).is_none() {
            return (Capability::Unsupported, None);
        }
        let backend = Backend::for_path(path);
        (backend.capability(field), backend.max_len(field))
    }

    /// The embedded metadata for `path`, each field tagged with its
    /// [`MetadataSource`] (today all `Embedded` — the file's own tags). The
    /// metadata panel seeds *and* labels its fields from this, one file read
    /// per selection. `None` outside a library.
    pub fn read_resolved_metadata(&self, path: &Path) -> Option<ResolvedMetadata> {
        self.library_for_path(path)?;
        Backend::for_path(path).read_resolved(path).ok()
    }

    /// Write `m`'s set fields into `path`'s embedded metadata (the file is
    /// authoritative) as a read-modify-write that preserves everything else,
    /// then refresh the cached facts so the UI/health reflect it without
    /// waiting for the next analysis pass — normalized exactly as the backend
    /// stored it, so the cache can't disagree with disk. Undoable as one "edit
    /// metadata" step (see `command.rs`). No-op outside a library; sets
    /// `last_error` on failure.
    pub fn set_metadata(&mut self, path: &Path, m: Metadata) {
        let Some(li) = self.library_index_for(path) else {
            return;
        };
        let cmd = WriteMetadataCommand::new(path.to_path_buf(), m);
        self.execute_command(li, Box::new(cmd));
    }

    /// Convenience over [`set_metadata`](Self::set_metadata) for a
    /// Description-only edit (kept for existing callers).
    pub fn set_description(&mut self, path: &Path, description: &str) {
        self.set_metadata(
            path,
            Metadata {
                description: Some(description.to_string()),
                ..Default::default()
            },
        );
    }

    /// Run `cmd` against library `li`'s `Library`, push it onto that
    /// library's undo stack, and refresh caches. Every undoable write in
    /// this module goes through here — see `command.rs`.
    fn execute_command(&mut self, li: usize, mut cmd: Box<dyn Command>) {
        {
            let mut ctx = CommandContext {
                lib: &mut self.libraries[li].lib,
            };
            if let Err(e) = cmd.execute(&mut ctx) {
                self.last_error = Some(Failure::from(e.to_string()));
            }
        }
        // Inside a transaction the command only accumulates (grouped into one
        // undo step at commit) and we defer the reload to commit, so a batch of
        // N mutations reloads the cache once, not N times.
        let in_txn = self.libraries[li].undo_stack.in_transaction();
        self.libraries[li].undo_stack.record(cmd);
        if !in_txn {
            self.libraries[li].reload();
        }
    }

    /// Open a grouping transaction on library `li`: commands executed until
    /// [`commit_transaction`](Self::commit_transaction) collapse into one undo
    /// step and trigger a single cache reload. See `command.rs`.
    fn begin_transaction(&mut self, li: usize, label: impl Into<String>) {
        self.libraries[li].undo_stack.begin_transaction(label);
    }

    /// Close library `li`'s transaction (folding its commands into one undo
    /// step) and reload its cache once.
    fn commit_transaction(&mut self, li: usize) {
        self.libraries[li].undo_stack.commit_transaction();
        self.libraries[li].reload();
    }

    /// Undo the active library's most recently executed command, if any.
    /// No-op outside a library or with nothing to undo.
    pub fn undo(&mut self) {
        let Some(li) = self.active().library_idx else {
            return;
        };
        let ctx_lib = &mut self.libraries[li];
        let mut ctx = CommandContext {
            lib: &mut ctx_lib.lib,
        };
        match ctx_lib.undo_stack.undo(&mut ctx) {
            Some(Ok(())) => self.libraries[li].reload(),
            Some(Err(e)) => {
                self.last_error = Some(Failure::from(e.to_string()));
                self.libraries[li].reload();
            }
            None => {}
        }
    }

    /// Whether the active library has anything to [`undo`](Self::undo).
    pub fn can_undo(&self) -> bool {
        self.active()
            .library_idx
            .is_some_and(|li| self.libraries[li].undo_stack.can_undo())
    }

    /// Label for the command [`undo`](Self::undo) would undo next, for an
    /// "Undo: {description}" UI affordance. `None` if there's nothing to undo.
    pub fn undo_description(&self) -> Option<String> {
        let li = self.active().library_idx?;
        self.libraries[li].undo_stack.next_undo_description()
    }

    /// Re-apply the active library's most recently undone command, if any.
    /// No-op outside a library or with nothing to redo.
    pub fn redo(&mut self) {
        let Some(li) = self.active().library_idx else {
            return;
        };
        let ctx_lib = &mut self.libraries[li];
        let mut ctx = CommandContext {
            lib: &mut ctx_lib.lib,
        };
        match ctx_lib.undo_stack.redo(&mut ctx) {
            Some(Ok(())) => self.libraries[li].reload(),
            Some(Err(e)) => {
                self.last_error = Some(Failure::from(e.to_string()));
                self.libraries[li].reload();
            }
            None => {}
        }
    }

    /// Whether the active library has anything to [`redo`](Self::redo).
    pub fn can_redo(&self) -> bool {
        self.active()
            .library_idx
            .is_some_and(|li| self.libraries[li].undo_stack.can_redo())
    }

    /// Label for the command [`redo`](Self::redo) would re-apply next, for a
    /// "Redo: {description}" UI affordance. `None` if there's nothing to redo.
    pub fn redo_description(&self) -> Option<String> {
        let li = self.active().library_idx?;
        self.libraries[li].undo_stack.next_redo_description()
    }

    /// Index of the most-specific library owning `path` (mutable-friendly twin of
    /// [`library_for_path`](Self::library_for_path)).
    fn library_index_for(&self, path: &Path) -> Option<usize> {
        self.libraries
            .iter()
            .enumerate()
            .filter(|(_, c)| path.starts_with(&c.root))
            .max_by_key(|(_, c)| c.root.as_os_str().len())
            .map(|(i, _)| i)
    }

    /// Whether the loaded track's analysis is still in flight (queued or running),
    /// so the UI can show an "analyzing…" placeholder until [`current_analysis`]
    /// fills in. Reads one indexed job row for the single loaded file.
    pub fn current_analysis_pending(&self) -> bool {
        let Some(path) = self.current_file() else {
            return false;
        };
        let Some(ctx) = self.library_for_path(path) else {
            return false;
        };
        if ctx.analysis.contains_key(path) {
            return false;
        }
        matches!(
            ctx.lib.job_status(path).ok().flatten().as_deref(),
            Some("pending") | Some("running")
        )
    }

    /// Fold one finished analysis into its library's cache, refreshing just that
    /// asset so the next draw reflects it. Picks the most-specific owning
    /// library and returns its index (so callers batching per-library follow-up
    /// work, e.g. facet recompute, know which libraries were touched this
    /// frame); `None` if `path` isn't inside any open library.
    fn apply_analysis_done(&mut self, path: &Path) -> Option<usize> {
        let i = self.library_index_for(path)?;
        let ctx = &mut self.libraries[i];
        match ctx.lib.facts(path) {
            Ok(facts) => {
                // Matches the cached-fields loop in `reload` (see
                // `metric_name` in health.rs) so a fresh analysis and a full
                // reload agree on what the health validator drift-checks
                // against.
                let mut cached: Vec<(Field, String)> = Vec::new();
                for (metric, field) in [
                    ("description", Field::Description),
                    ("category", Field::Category),
                    ("creator", Field::Creator),
                ] {
                    if let Some(Fact::Text(v)) = facts
                        .iter()
                        .find(|(m, _)| m == metric)
                        .map(|(_, f)| f.clone())
                    {
                        cached.push((field, v));
                    }
                }
                if cached.is_empty() {
                    ctx.metadata_cache.remove(path);
                } else {
                    ctx.metadata_cache.insert(path.to_path_buf(), cached);
                }
                ctx.analysis
                    .insert(path.to_path_buf(), facts_to_report(facts));
            }
            Err(e) => log::warn!("analysis refresh {path:?}: {e}"),
        }
        Some(i)
    }

    /// The `(start, duration)` in source seconds the displayed waveform spans,
    /// or `None` when nothing is loaded. The UI maps the playhead and scrub
    /// clicks against this.
    /// While a sound plays: what is heard, when, and how it goes on.
    pub fn play_clock(&self) -> Option<punks_audio::PlayClock> {
        self.playback.as_ref()?.play_clock()
    }

    pub fn waveform_axis(&self) -> Option<(f64, f64)> {
        match &self.playback {
            Some(p) => p.waveform_axis(),
            None => self.audition.axis(),
        }
    }

    /// Seek to `target` seconds into the source and play from there (decoding
    /// an on-demand window if it's past the loaded region).
    pub fn seek_to(&mut self, target: Duration) {
        if let Some(p) = self.playback.as_mut() {
            p.seek_to(target);
        }
    }

    /// Whether playback stops, or starts again, once a sound has faded instead of
    /// at the end of its file.
    pub fn set_skip_silence(&mut self, skip: bool) {
        self.skip_silence = skip;
        if let Some(p) = self.playback.as_mut() {
            p.set_skip_silence(skip);
        }
    }

    /// Play and repeat only this part of the current file, in seconds. It lasts
    /// until another file is played.
    pub fn set_play_selection(&mut self, selection: Option<(f64, f64)>) {
        if let Some(p) = self.playback.as_mut() {
            p.set_selection(selection);
        }
    }

    /// Whether a sound starts again when it ends.
    pub fn set_looping(&mut self, looping: bool) {
        self.looping = looping;
        if let Some(p) = self.playback.as_ref() {
            p.set_looping(looping);
        }
    }

    pub fn set_volume(&self, v: f32) {
        self.volume
            .store(v.clamp(0.0, 1.0).to_bits(), Ordering::Relaxed);
        if let Some(p) = self.playback.as_ref() {
            p.set_volume(v);
        }
    }

    pub fn volume(&self) -> f32 {
        f32::from_bits(self.volume.load(Ordering::Relaxed))
    }

    pub fn search(&mut self, query: &str) {
        let root = match self.current_directory() {
            Some(p) => p.to_path_buf(),
            None => return,
        };
        self.close_similar();
        self.close_favorites();
        let query = query.to_string();
        let (tx, rx) = mpsc::channel();
        if let Some(old) = self.active_mut().search_cancel.take() {
            old.store(true, Ordering::Release);
        }
        let search_cancel = Arc::new(AtomicBool::new(false));
        self.active_mut().search_cancel = Some(search_cancel.clone());
        let thread_query = query.clone();
        self.workers.spawn(move |cancel, _wake| {
            let results = filesystem::search_directory_cancellable(
                &root,
                &thread_query,
                SUPPORTED_EXTENSIONS,
                || cancel.load(Ordering::Acquire) || search_cancel.load(Ordering::Acquire),
            )
            .map_err(|e| format!("search in {}: {e}", root.display()));
            let _ = tx.send(results);
        });
        let tab = self.active_mut();
        tab.search_rx = Some(rx);
        tab.search_results = None;
        tab.raw_results = None;
        tab.search_selected = None;
        tab.search_selection.clear();
        tab.search_revision = tab.search_revision.wrapping_add(1);
        tab.search_query = query;
    }

    /// Clear the text search. An active tag filter stays; the results view
    /// falls back to the library-wide tag query if one is set.
    pub fn clear_search(&mut self) {
        self.close_similar();
        self.close_favorites();
        let tab = self.active_mut();
        if let Some(cancel) = tab.search_cancel.take() {
            cancel.store(true, Ordering::Release);
        }
        tab.search_results = None;
        tab.raw_results = None;
        tab.search_rx = None;
        tab.search_selected = None;
        tab.search_selection.clear();
        tab.search_revision = tab.search_revision.wrapping_add(1);
        tab.search_query = String::new();
        let i = self.active_tab;
        self.rebuild_tab_results(i);
    }

    pub fn is_searching(&self) -> bool {
        self.active().search_rx.is_some()
    }

    pub fn is_in_search_mode(&self) -> bool {
        self.active().search_results.is_some() || self.active().search_rx.is_some()
    }

    pub fn search_results(&self) -> Option<&[FileEntry]> {
        self.active().search_results.as_deref()
    }

    pub fn search_selected(&self) -> Option<usize> {
        self.active().search_selected
    }

    pub fn search_selection(&self) -> &[usize] {
        &self.active().search_selection
    }

    /// Revision of the active search result index space.
    pub fn search_revision(&self) -> u64 {
        self.active().search_revision
    }

    pub fn select_search_result(&mut self, index: usize) {
        let valid = self
            .active()
            .search_results
            .as_ref()
            .is_some_and(|r| index < r.len());
        if valid {
            self.last_error = None;
            let tab = self.active_mut();
            tab.search_selected = Some(index);
            tab.search_selection = vec![index];
        }
    }

    /// Commit application-owned native multi-select state for search rows.
    pub fn set_search_selection(&mut self, mut selection: Vec<usize>, cursor: Option<usize>) {
        let len = self.active().search_results.as_ref().map_or(0, Vec::len);
        selection.retain(|&i| i < len);
        selection.sort_unstable();
        selection.dedup();
        let cursor = cursor.filter(|&i| i < len);
        let tab = self.active_mut();
        tab.search_selection = selection;
        tab.search_selected = cursor;
    }

    // --- Library / tags -----------------------------------------------------

    /// Rebuild the active display list from (raw text results) AND (tag
    /// filter) AND (fact filter). Called on state changes only — never per
    /// frame.
    fn rebuild_tab_results(&mut self, tab_idx: usize) {
        let filter = self.tabs[tab_idx].tag_filter.clone();
        let fact_filter = self.tabs[tab_idx].fact_filter.clone();
        let lib_idx = self.tabs[tab_idx].library_idx;
        let any_filter = !filter.is_empty() || !fact_filter.is_empty();

        let display: Option<Vec<FileEntry>> = match (lib_idx, any_filter) {
            (_, false) | (None, _) => self.tabs[tab_idx].raw_results.clone(),
            (Some(li), true) => {
                let ctx = &self.libraries[li];
                let passes = |path: &Path| {
                    let tags_ok = filter.is_empty()
                        || ctx
                            .asset_tags
                            .get(path)
                            .is_some_and(|ids| filter.iter().all(|t| ids.contains(t)));
                    let facts_ok = fact_filter.is_empty()
                        || fact_filter_matches(
                            resolve_fact(
                                ctx.analysis.get(path),
                                ctx.overrides.get(path),
                                "instrument",
                            )
                            .as_ref(),
                            resolve_fact(ctx.analysis.get(path), ctx.overrides.get(path), "key")
                                .as_ref(),
                            resolve_fact(ctx.analysis.get(path), ctx.overrides.get(path), "bpm")
                                .as_ref(),
                            &fact_filter,
                        );
                    tags_ok && facts_ok
                };
                let base: Vec<FileEntry> = match &self.tabs[tab_idx].raw_results {
                    // Text search active: AND the tag/fact filters into its results.
                    Some(raw) => raw.iter().filter(|e| passes(&e.path)).cloned().collect(),
                    // Filter only: a library-wide query shown as results.
                    None => ctx
                        .assets
                        .iter()
                        .filter(|e| passes(&e.path))
                        .cloned()
                        .collect(),
                };
                Some(base)
            }
        };

        let tab = &mut self.tabs[tab_idx];
        if tab.library_idx.is_none() {
            // A filter without a library is meaningless.
            tab.tag_filter.clear();
            tab.fact_filter = FactFilter::default();
        }
        // No results before or after, as when a scan ends while a folder is
        // listed: nothing moved, and a press on a row must still count.
        if display.is_none() && tab.search_results.is_none() {
            return;
        }
        tab.search_results = display;
        // A rebuilt or reordered result list invalidates every index-based
        // selection request and range source. Start a new ImGui ID scope.
        tab.search_selected = None;
        tab.search_selection.clear();
        tab.search_revision = tab.search_revision.wrapping_add(1);
    }

    /// Bind the active tab to the library owning its current directory, if
    /// any. Attaching an EXISTING library is automatic (its presence is proof
    /// of a prior deliberate choice); creating one is never implicit — see
    /// [`init_library`](Self::init_library).
    fn attach_library_for_active(&mut self) {
        let dir = self.current_directory().map(Path::to_path_buf);
        let idx = dir.as_deref().and_then(|d| self.find_or_open_library(d));
        if self.active().library_idx != idx {
            let tab = self.active_mut();
            tab.library_idx = idx;
            tab.tag_filter.clear();
            tab.fact_filter = FactFilter::default();
            let i = self.active_tab;
            self.rebuild_tab_results(i);
        }
    }

    fn find_or_open_library(&mut self, dir: &Path) -> Option<usize> {
        // Longest-root match among already-open libraries, mirroring
        // `library_for_path` — a nested library must win over an already-open
        // ancestor, not just whichever happened to be opened first.
        let open_roots: Vec<PathBuf> = self.libraries.iter().map(|c| c.root.clone()).collect();
        let open_match = longest_containing_root_index(dir, &open_roots);
        let open_root_len = open_match
            .map(|i| self.libraries[i].root.as_os_str().len())
            .unwrap_or(0);

        // A closer `.punks` root can exist on disk without being open yet
        // (e.g. a nested library created after its parent was already
        // attached) — open it instead when it's more specific than what's
        // already open.
        let on_disk = Library::find_root(dir);
        let more_specific_on_disk = on_disk
            .as_ref()
            .is_some_and(|r| r.as_os_str().len() > open_root_len);
        if !more_specific_on_disk {
            return open_match;
        }

        let root = on_disk.unwrap();
        match Library::open(&root) {
            Ok(lib) => Some(self.push_library(lib)),
            Err(e) => {
                log::warn!("failed to open library at {}: {e}", root.display());
                open_match
            }
        }
    }

    /// Register an opened library: load whatever a previous session stored so
    /// tags show immediately, then freshen against the disk in the background.
    fn push_library(&mut self, lib: Library) -> usize {
        let root = lib.root().to_path_buf();
        let mut ctx = LibraryContext {
            root: root.clone(),
            lib,
            tags: Vec::new(),
            assets: Vec::new(),
            asset_tags: HashMap::new(),
            analysis: HashMap::new(),
            metadata_cache: HashMap::new(),
            overrides: HashMap::new(),
            facets: FactFacets::default(),
            scanning: true,
            scan_rx: None,
            scan_progress: None,
            health_issues: None,
            health_rx: None,
            undo_stack: UndoStack::default(),
        };
        ctx.reload();
        let (rx, progress) = spawn_scan(root, &mut self.workers);
        ctx.scan_rx = Some(rx);
        ctx.scan_progress = Some(progress);
        self.libraries.push(ctx);
        self.libraries.len() - 1
    }

    pub fn library_state(&self) -> LibraryState {
        match self.active().library_idx {
            None => LibraryState::NotALibrary,
            Some(i) if self.libraries[i].scanning => LibraryState::Scanning,
            Some(_) => LibraryState::Ready,
        }
    }

    /// Live scan progress `(done, total)` for the active library, or `None` when
    /// not scanning. `total == 0` means the tree is still being walked.
    pub fn scan_progress(&self) -> Option<(usize, usize)> {
        use std::sync::atomic::Ordering;
        let ctx = &self.libraries[self.active().library_idx?];
        let p = ctx.scan_progress.as_ref()?;
        ctx.scanning.then(|| {
            (
                p.done.load(Ordering::Relaxed),
                p.total.load(Ordering::Relaxed),
            )
        })
    }

    /// Explicitly create a library rooted at the current directory. The only
    /// path that ever writes a `.punks` folder — must stay behind a clearly
    /// labelled user action.
    pub fn init_library(&mut self) {
        if self.active().library_idx.is_some() {
            return;
        }
        let Some(dir) = self.current_directory().map(Path::to_path_buf) else {
            return;
        };
        match Library::create(&dir) {
            Ok(lib) => {
                let idx = self.push_library(lib);
                self.active_mut().library_idx = Some(idx);
            }
            Err(e) => self.last_error = Some(Failure::from(e.to_string())),
        }
    }

    /// Delete the active tab's library store (`.punks/`) from disk. This is
    /// destructive and irreversible; the UI requires confirmation.
    pub fn delete_active_library(&mut self) {
        let Some(li) = self.active().library_idx else {
            return;
        };
        let root = self.libraries[li].root.clone();
        // Drop the LibraryContext (closing its SQLite connection and the scan
        // receiver) before touching the folder on disk.
        self.libraries.remove(li);
        // Re-point tabs, same shift logic as closing a tab: those inside the
        // removed library detach; those after it shift down one.
        for tab in &mut self.tabs {
            match tab.library_idx {
                Some(x) if x == li => {
                    tab.library_idx = None;
                    tab.tag_filter.clear();
                    tab.fact_filter = FactFilter::default();
                }
                Some(x) if x > li => tab.library_idx = Some(x - 1),
                _ => {}
            }
        }
        // On Windows, an open worker connection can prevent this directory
        // from being removed.
        if let Err(e) = std::fs::remove_dir_all(root.join(".punks")) {
            self.last_error = Some(Failure::from(format!("delete library: {e}")));
        }
        for i in 0..self.tabs.len() {
            self.rebuild_tab_results(i);
        }
    }

    /// Tags of the active tab's library, with usage counts (empty if none).
    pub fn library_tags(&self) -> &[TagCount] {
        self.active()
            .library_idx
            .map(|i| self.libraries[i].tags.as_slice())
            .unwrap_or(&[])
    }

    pub fn tag_filter(&self) -> &[i64] {
        &self.active().tag_filter
    }

    pub fn toggle_tag_filter(&mut self, tag_id: i64) {
        let tab = self.active_mut();
        if let Some(pos) = tab.tag_filter.iter().position(|&t| t == tag_id) {
            tab.tag_filter.remove(pos);
        } else {
            tab.tag_filter.push(tag_id);
        }
        let i = self.active_tab;
        self.rebuild_tab_results(i);
    }

    pub fn clear_tag_filter(&mut self) {
        self.active_mut().tag_filter.clear();
        let i = self.active_tab;
        self.rebuild_tab_results(i);
    }

    /// Distinct resolved instrument/key values (with counts) and the BPM
    /// range across the active library's present assets — the sidebar's
    /// fact-filter facets. `None` outside a library.
    pub fn library_fact_facets(&self) -> Option<&FactFacets> {
        self.active().library_idx.map(|i| &self.libraries[i].facets)
    }

    /// The active library's last completed metadata health-check results
    /// (`None` if it's never been run). See [`check_library_health`]
    /// (Self::check_library_health).
    pub fn health_issues(&self) -> Option<&[HealthIssue]> {
        let i = self.active().library_idx?;
        self.libraries[i].health_issues.as_deref()
    }

    /// Whether a health check is currently running for the active library.
    pub fn health_check_running(&self) -> bool {
        self.active()
            .library_idx
            .is_some_and(|i| self.libraries[i].health_rx.is_some())
    }

    /// Kick off a metadata health check over the active library's assets on
    /// a background thread. Each file gets a fresh metadata read, so the
    /// check must not block the UI. The worker receives snapshots of the
    /// caches it needs and sends one result back over a channel. No-op
    /// outside a library or while a check is already running.
    pub fn check_library_health(&mut self) {
        let Some(i) = self.active().library_idx else {
            return;
        };
        if self.libraries[i].health_rx.is_some() {
            return;
        }
        let ctx = &self.libraries[i];
        let assets: Vec<PathBuf> = ctx.assets.iter().map(|e| e.path.clone()).collect();
        let cached = ctx.metadata_cache.clone();
        let overrides = ctx.overrides.clone();

        let (tx, rx) = mpsc::channel();
        self.workers.spawn(move |cancel, _wake| {
            let issues = health::scan_assets_cancellable(&assets, &cached, &overrides, || {
                cancel.load(Ordering::Acquire)
            });
            let _ = tx.send(issues); // receiver dropped: app closing
        });
        self.libraries[i].health_rx = Some(rx);
    }

    pub fn fact_filter(&self) -> &FactFilter {
        &self.active().fact_filter
    }

    /// Filter by resolved instrument, or clear that constraint with `None`.
    pub fn set_instrument_filter(&mut self, instrument: Option<String>) {
        self.active_mut().fact_filter.instrument = instrument;
        let i = self.active_tab;
        self.rebuild_tab_results(i);
    }

    /// Filter by resolved key, or clear that constraint with `None`.
    pub fn set_key_filter(&mut self, key: Option<String>) {
        self.active_mut().fact_filter.key = key;
        let i = self.active_tab;
        self.rebuild_tab_results(i);
    }

    /// Filter by resolved BPM range (inclusive); `None` on either bound
    /// leaves that side unconstrained.
    pub fn set_bpm_filter(&mut self, min: Option<f32>, max: Option<f32>) {
        let tab = self.active_mut();
        tab.fact_filter.bpm_min = min;
        tab.fact_filter.bpm_max = max;
        let i = self.active_tab;
        self.rebuild_tab_results(i);
    }

    pub fn clear_fact_filter(&mut self) {
        self.active_mut().fact_filter = FactFilter::default();
        let i = self.active_tab;
        self.rebuild_tab_results(i);
    }

    /// Tag names for a file, for inline pill display (cache lookup, no DB).
    pub fn tag_names_for_path(&self, path: &Path) -> Vec<String> {
        let Some(li) = self.active().library_idx else {
            return Vec::new();
        };
        let ctx = &self.libraries[li];
        let Some(ids) = ctx.asset_tags.get(path) else {
            return Vec::new();
        };
        ids.iter()
            .filter_map(|id| ctx.tags.iter().find(|t| t.id == *id))
            .map(|t| t.name.clone())
            .collect()
    }

    pub fn tag_ids_for_path(&self, path: &Path) -> Vec<i64> {
        self.active()
            .library_idx
            .and_then(|li| self.libraries[li].asset_tags.get(path).cloned())
            .unwrap_or_default()
    }

    pub fn create_tag(&mut self, name: &str) {
        let Some(li) = self.active().library_idx else {
            return;
        };
        if let Err(e) = self.libraries[li].lib.create_tag(name) {
            self.last_error = Some(Failure::from(e.to_string()));
        }
        self.after_tag_mutation(li);
    }

    /// Display name for `tag_id` in library `li` (its cached tag list),
    /// for a command's undo label. Falls back to the id itself — this
    /// should always find a real name in practice (a tag_id only ever
    /// comes from a tag that exists), so the fallback is defensive, not a
    /// path any caller should hit.
    fn tag_name(&self, li: usize, tag_id: i64) -> String {
        self.libraries[li]
            .tags
            .iter()
            .find(|t| t.id == tag_id)
            .map(|t| t.name.clone())
            .unwrap_or_else(|| format!("#{tag_id}"))
    }

    /// Undoable. See [`assign_tag_batch`](Self::assign_tag_batch) for the
    /// multi-select version.
    pub fn assign_tag(&mut self, path: &Path, tag_id: i64) {
        let Some(li) = self.active().library_idx else {
            return;
        };
        let tag_name = self.tag_name(li, tag_id);
        let cmd = AssignTagCommand {
            path: path.to_path_buf(),
            tag_id,
            tag_name,
        };
        self.execute_command(li, Box::new(cmd));
        self.rebuild_tag_filtered_tabs(li);
    }

    /// Undoable. See [`unassign_tag_batch`](Self::unassign_tag_batch).
    pub fn unassign_tag(&mut self, path: &Path, tag_id: i64) {
        let Some(li) = self.active().library_idx else {
            return;
        };
        let tag_name = self.tag_name(li, tag_id);
        let cmd = UnassignTagCommand {
            path: path.to_path_buf(),
            tag_id,
            tag_name,
        };
        self.execute_command(li, Box::new(cmd));
        self.rebuild_tag_filtered_tabs(li);
    }

    /// Creates `name` (or reuses it if it exists), then assigns it — only
    /// the assignment is undoable (see `command.rs`'s module doc for why
    /// tag creation itself isn't: undoing it could delete a tag something
    /// else has since used).
    pub fn create_and_assign_tag(&mut self, path: &Path, name: &str) {
        let Some(li) = self.active().library_idx else {
            return;
        };
        match self.libraries[li].lib.create_tag(name) {
            Ok(tag) => {
                let cmd = AssignTagCommand {
                    path: path.to_path_buf(),
                    tag_id: tag.id,
                    tag_name: tag.name,
                };
                self.execute_command(li, Box::new(cmd));
                self.rebuild_tag_filtered_tabs(li);
            }
            Err(e) => {
                self.last_error = Some(Failure::from(e.to_string()));
                self.after_tag_mutation(li);
            }
        }
    }

    /// Assign `tag_id` to every path in `paths` — the multi-select consumer
    /// that exercises [`selection_paths`](Self::selection_paths). Pushed as
    /// one [`BatchCommand`], so it undoes as a single step, not N.
    pub fn assign_tag_batch(&mut self, paths: &[PathBuf], tag_id: i64) {
        let Some(li) = self.active().library_idx else {
            return;
        };
        let tag_name = self.tag_name(li, tag_id);
        self.begin_transaction(
            li,
            format!("assign \"{tag_name}\" to {} file(s)", paths.len()),
        );
        for path in paths {
            self.execute_command(
                li,
                Box::new(AssignTagCommand {
                    path: path.clone(),
                    tag_id,
                    tag_name: tag_name.clone(),
                }),
            );
        }
        self.commit_transaction(li);
        self.rebuild_tag_filtered_tabs(li);
    }

    /// Remove `tag_id` from every path in `paths`. See
    /// [`assign_tag_batch`](Self::assign_tag_batch) — same one-step undo.
    pub fn unassign_tag_batch(&mut self, paths: &[PathBuf], tag_id: i64) {
        let Some(li) = self.active().library_idx else {
            return;
        };
        let tag_name = self.tag_name(li, tag_id);
        self.begin_transaction(
            li,
            format!("remove \"{tag_name}\" from {} file(s)", paths.len()),
        );
        for path in paths {
            self.execute_command(
                li,
                Box::new(UnassignTagCommand {
                    path: path.clone(),
                    tag_id,
                    tag_name: tag_name.clone(),
                }),
            );
        }
        self.commit_transaction(li);
        self.rebuild_tag_filtered_tabs(li);
    }

    /// Create `name` (or reuse it if it exists) and assign it to every path in
    /// `paths`. Only the assignments are undoable — see
    /// [`create_and_assign_tag`](Self::create_and_assign_tag).
    pub fn create_and_assign_tag_batch(&mut self, paths: &[PathBuf], name: &str) {
        let Some(li) = self.active().library_idx else {
            return;
        };
        match self.libraries[li].lib.create_tag(name) {
            Ok(tag) => {
                // The tag creation itself is not undoable (structural); only the
                // assignments are, grouped into one transaction step.
                self.begin_transaction(
                    li,
                    format!("assign \"{}\" to {} file(s)", tag.name, paths.len()),
                );
                for path in paths {
                    self.execute_command(
                        li,
                        Box::new(AssignTagCommand {
                            path: path.clone(),
                            tag_id: tag.id,
                            tag_name: tag.name.clone(),
                        }),
                    );
                }
                self.commit_transaction(li);
                self.rebuild_tag_filtered_tabs(li);
            }
            Err(e) => {
                self.last_error = Some(Failure::from(e.to_string()));
                self.after_tag_mutation(li);
            }
        }
    }

    pub fn delete_tag(&mut self, tag_id: i64) {
        let Some(li) = self.active().library_idx else {
            return;
        };
        if let Err(e) = self.libraries[li].lib.delete_tag(tag_id) {
            self.last_error = Some(Failure::from(e.to_string()));
        }
        for tab in &mut self.tabs {
            tab.tag_filter.retain(|&t| t != tag_id);
        }
        self.after_tag_mutation(li);
    }

    fn after_tag_mutation(&mut self, li: usize) {
        self.libraries[li].reload();
        self.rebuild_tag_filtered_tabs(li);
    }

    /// Re-run search/results for any tab on library `li` with an active tag
    /// filter, so a tag mutation (assign/unassign/create/delete) is
    /// reflected in an already-filtered list without the user re-clicking
    /// the filter. Split out from [`after_tag_mutation`](Self::after_tag_mutation)
    /// so tag-assignment commands (which already call
    /// [`execute_command`](Self::execute_command) for the reload half) can
    /// call just this half.
    fn rebuild_tag_filtered_tabs(&mut self, li: usize) {
        for i in 0..self.tabs.len() {
            if self.tabs[i].library_idx == Some(li) && !self.tabs[i].tag_filter.is_empty() {
                self.rebuild_tab_results(i);
            }
        }
    }

    // --- Tab management ---------------------------------------------------

    /// Create a new tab and make it active. `start` selects its initial
    /// directory: `Some(dir)` opens that directory in the new tab, `None`
    /// leaves it blank. The caller owns the policy (clone current / blank /
    /// last-saved) so it can be made pref-driven later.
    pub fn new_tab(&mut self, start: Option<&Path>) {
        self.last_error = None;
        self.tabs.push(TabState::default());
        self.active_tab = self.tabs.len() - 1;
        if let Some(dir) = start {
            let _ = self.open_directory(dir);
        }
    }

    /// Close the tab at `index`. No-op if only one tab remains.
    pub fn close_tab(&mut self, index: usize) {
        if self.tabs.len() <= 1 || index >= self.tabs.len() {
            return;
        }
        self.last_error = None;
        self.tabs.remove(index);
        self.active_tab = adjust_active_after_close(self.active_tab, index, self.tabs.len());
    }

    /// Make `index` the active tab (no-op if out of range).
    pub fn switch_tab(&mut self, index: usize) {
        if index < self.tabs.len() {
            self.last_error = None;
            self.active_tab = index;
        }
    }

    /// Move the tab at `from` to position `to`, keeping the same logical tab
    /// active. Used by drag-to-reorder.
    pub fn reorder_tab(&mut self, from: usize, to: usize) {
        if from == to || from >= self.tabs.len() || to >= self.tabs.len() {
            return;
        }
        let tab = self.tabs.remove(from);
        self.tabs.insert(to, tab);
        self.active_tab = adjust_active_after_reorder(self.active_tab, from, to);
    }

    pub fn tab_count(&self) -> usize {
        self.tabs.len()
    }

    pub fn active_tab(&self) -> usize {
        self.active_tab
    }

    /// Title for the tab at `index`: its current directory's name, falling
    /// back to the full path, or "New Tab" when no folder is open.
    pub fn tab_title(&self, index: usize) -> String {
        match self.tabs.get(index).and_then(|t| t.history.last()) {
            Some(p) => p
                .file_name()
                .map(|n| n.to_string_lossy().into_owned())
                .unwrap_or_else(|| p.to_string_lossy().into_owned()),
            None => "New Tab".to_string(),
        }
    }

    /// The folder of a tab. A new tab has none.
    pub fn tab_directory(&self, index: usize) -> Option<&Path> {
        self.tabs.get(index)?.history.last().map(PathBuf::as_path)
    }

    /// The active tab's committed search text (for the UI search box to
    /// restore on tab switch).
    pub fn search_query(&self) -> &str {
        &self.active().search_query
    }

    /// Each tab's current directory, in tab order, blank tabs omitted. Used
    /// by the UI to detect changes and persist the open tab set.
    pub fn tab_directories(&self) -> Vec<PathBuf> {
        self.tabs
            .iter()
            .filter_map(|t| t.history.last().cloned())
            .collect()
    }
}

/// Which of `saved_tabs` to restore, and which one was active: keeps only
/// paths that still exist as directories (a moved/deleted folder is silently
/// dropped rather than restored as an error), preserving order, and clamps
/// `saved_active` into range.
fn restore_tab_plan(saved_tabs: &[PathBuf], saved_active: usize) -> (Vec<PathBuf>, usize) {
    let valid: Vec<PathBuf> = saved_tabs.iter().filter(|p| p.is_dir()).cloned().collect();
    if valid.is_empty() {
        return (Vec::new(), 0);
    }
    let active = saved_active.min(valid.len() - 1);
    (valid, active)
}

/// Active-tab index after removing the tab at `removed`. `new_len` is the tab
/// count *after* removal (>= 1). Closing a tab left of the active one shifts it
/// down; closing the active tab focuses the tab that slid into its slot,
/// clamped to the last tab.
fn adjust_active_after_close(active: usize, removed: usize, new_len: usize) -> usize {
    if active > removed {
        active - 1
    } else if active == removed {
        active.min(new_len - 1)
    } else {
        active
    }
}

/// Active-tab index after moving a tab from `from` to `to`, keeping the same
/// logical tab focused.
fn adjust_active_after_reorder(active: usize, from: usize, to: usize) -> usize {
    if active == from {
        to
    } else {
        let mut a = active;
        if from < a {
            a -= 1;
        }
        if to <= a {
            a += 1;
        }
        a
    }
}

impl Drop for SampleBrowser {
    fn drop(&mut self) {
        self.workers.cancel.store(true, Ordering::Release);
        for tab in &self.tabs {
            if let Some(c) = &tab.search_cancel {
                c.store(true, Ordering::Release);
            }
        }
        self.peaks_request.send(None);
        let _ = self.analysis_tx.send(AnalysisMsg::Shutdown);
        let (_, rx) = mpsc::channel();
        drop(std::mem::replace(&mut self.peaks_result_rx, rx));
        let (_, rx) = mpsc::channel();
        drop(std::mem::replace(&mut self.analysis_done_rx, rx));
        self.sounds.shutdown();
        self.thumbnails.shutdown();
        self.lengths.shutdown();
        self.audition.shutdown();
        self.workers.shutdown();
        self.playback.take();
    }
}
