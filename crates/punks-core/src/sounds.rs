//! Search by sound for an interactive client: an index that stays in memory, a
//! worker that answers one search at a time, and indexing in the background.
//! What is compared and how is [`crate::similarity`]'s business.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{mpsc, Arc};
use std::time::{Duration, Instant};

use linda::Analyzer;
use punks_audio::{compute_peaks, decode_file, WaveformPeaks};
use punks_library::{Shape, SimilarityStore};

use crate::lens::{self, Lens, QUALITIES};
use crate::similarity::{
    self, IndexReport, Match, MatchPart, PreparedQuery, Progress, Query, SearchMethod,
    SimilarityError, SoundIndex,
};
use crate::worker::{Completion, Workers};
use crate::{shape, FileEntry};

/// Enough to audition from, and far more than anyone steps through.
const LIMIT: usize = 200;
const REFERENCE_BUCKETS: usize = 8192;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum SimilarStatus {
    Searching,
    Ready,
    /// The folder has no search index yet. See `SampleBrowser::index_sounds`.
    NotIndexed,
    /// Why this sound cannot be searched for.
    Failed(String),
}

/// One result, closest first.
#[derive(Clone, Debug)]
pub struct SimilarSound {
    pub entry: FileEntry,
    /// The folder it is in, relative to the library.
    pub folder: String,
    /// Length of its sounding part.
    pub active_ms: f64,
    /// How it starts and fades. An older index may need a moment to add it.
    pub shape: Option<Shape>,
    /// The share of the others found that have less of each quality of a [`Lens`],
    /// from 0 to 1. None until it is measured.
    pub standing: Option<[f32; QUALITIES]>,
}

/// One stop of an exploration: the sound searched with, and what was chosen
/// among its results.
#[derive(Clone, Debug)]
pub(crate) struct Step {
    pub reference: PathBuf,
    pub part: MatchPart,
    pub selected: Option<PathBuf>,
}

/// A tab's search by sound. It covers the tab's browsing or text results, which
/// come back when it is closed.
pub struct SimilarSearch {
    pub reference: PathBuf,
    pub part: MatchPart,
    pub root: PathBuf,
    pub status: SimilarStatus,
    pub reference_peaks: Option<WaveformPeaks>,
    /// How long the reference is.
    pub reference_seconds: f64,
    pub reference_shape: Option<Shape>,
    /// Length of its sounding part.
    pub reference_active_ms: f64,
    /// Everything found, closest first.
    pub(crate) found: Vec<SimilarSound>,
    /// The only ones listed, if the person picked some. See [`pick`](Self::pick).
    picked: Option<HashSet<PathBuf>>,
    /// What puts them in another order than closest first. It stays from reference
    /// to reference, until the search is closed.
    lens: Lens,
    /// What is listed, and where each is in `found`.
    pub(crate) sounds: Vec<SimilarSound>,
    ranks: Vec<usize>,
    /// Changes when other sounds of those found are listed.
    arranged: u32,
    pub(crate) entries: Vec<FileEntry>,
    pub(crate) selected: Option<usize>,
    /// Whether there are results to list. Until then the tab shows what it did.
    pub(crate) showing: bool,
    pub(crate) ticket: u64,
    cancelled: Arc<AtomicBool>,
    /// The same reference again, matched by another part or over a refreshed
    /// index, so the selection stays.
    keep_selected: bool,
    /// Select this sound when the results arrive, if it is among them.
    pub(crate) reselect: Option<PathBuf>,
    /// Every reference on the way here and, after going back, the ones ahead.
    pub(crate) trail: Vec<Step>,
    pub(crate) at: usize,
    /// Changes when shapes arrive for results already listed.
    pub(crate) shapes_revision: u32,
}

impl SimilarSearch {
    /// What is listed, in that order.
    pub fn sounds(&self) -> &[SimilarSound] {
        &self.sounds
    }

    /// Everything found, closest first, whatever is listed of it.
    pub fn found(&self) -> &[SimilarSound] {
        &self.found
    }

    /// The row of each sound in [`found`](Self::found), if it is listed.
    pub fn rows_of_found(&self) -> Vec<Option<usize>> {
        let mut rows = vec![None; self.found.len()];
        for (row, &rank) in self.ranks.iter().enumerate() {
            rows[rank] = Some(row);
        }
        rows
    }

    pub fn lens(&self) -> Lens {
        self.lens
    }

    /// What is selected stays selected, wherever it goes. Those picked are listed
    /// whatever their length.
    pub(crate) fn set_lens(&mut self, lens: Lens) {
        let lens = lens.sane();
        if self.lens != lens {
            self.lens = lens;
            self.arrange(None);
        }
    }

    /// The shapes that an older index lacked, in the order of [`found`](Self::found).
    pub(crate) fn set_shapes(&mut self, shapes: Vec<Option<Shape>>) {
        for (sound, shape) in self.found.iter_mut().zip(shapes) {
            sound.shape = shape;
        }
        lens::stand(&mut self.found);
        self.shapes_revision += 1;
        self.arrange(None);
    }

    /// How many the person picked. `None` lists everything.
    pub fn picked(&self) -> Option<usize> {
        self.picked.as_ref().map(|_| self.sounds.len())
    }

    /// List only these of [`found`](Self::found), or everything again for none.
    /// They are kept by file, so they outlive another ranking of the same search.
    pub(crate) fn pick(&mut self, ranks: &[usize], select: Option<PathBuf>) {
        let paths = ranks.iter().filter_map(|&i| self.found.get(i));
        let paths: HashSet<PathBuf> = paths.map(|s| s.entry.path.clone()).collect();
        self.picked = (!paths.is_empty()).then_some(paths);
        self.arrange(select);
    }

    /// Select a sound of [`found`](Self::found). One that is not listed ends the
    /// picking, as a click beside a selection does.
    pub(crate) fn choose(&mut self, rank: usize) {
        let Some(sound) = self.found.get(rank) else {
            return;
        };
        let path = sound.entry.path.clone();
        if self.picked.as_ref().is_some_and(|p| !p.contains(&path)) {
            self.picked = None;
        }
        if self.picked.is_none() && !self.lens.admits(sound) {
            self.lens.longest_ms = 0.0;
        }
        if self.picked.is_none() && !self.ranks.contains(&rank) {
            self.arrange(Some(path));
        } else {
            self.selected = self.ranks.iter().position(|&r| r == rank);
        }
    }

    /// Bring the rows in line with what was found and picked. What was selected
    /// stays so if it is listed; otherwise the closest is, unheard.
    fn arrange(&mut self, select: Option<PathBuf>) {
        let selected = self.selected.and_then(|i| self.entries.get(i));
        let selected = select.or(selected.map(|e| e.path.clone()));
        self.ranks = self.lens.order(&self.found);
        self.ranks.retain(|&rank| {
            let sound = &self.found[rank];
            match &self.picked {
                Some(picked) => picked.contains(&sound.entry.path),
                None => self.lens.admits(sound),
            }
        });
        let listed = self.ranks.iter().map(|&rank| self.found[rank].clone());
        self.sounds = listed.collect();
        self.entries = self.sounds.iter().map(|s| s.entry.clone()).collect();
        self.selected = selected
            .and_then(|path| self.entries.iter().position(|e| e.path == path))
            .or((!self.entries.is_empty()).then_some(0));
        self.arranged = self.arranged.wrapping_add(1);
    }

    pub fn can_go_back(&self) -> bool {
        self.at > 0
    }

    pub fn can_go_forward(&self) -> bool {
        self.at + 1 < self.trail.len()
    }

    /// Changes with [`revision`](Self::revision) or when a sound's shape arrives.
    pub fn shapes_revision(&self) -> (u64, bool, u32, u32) {
        let (ticket, ready, arranged) = self.revision();
        (ticket, ready, arranged, self.shapes_revision)
    }

    /// Note what is selected now, for when the person comes back here.
    pub(crate) fn mark_step(&mut self) {
        let selected = self.selected.and_then(|i| self.entries.get(i));
        let selected = selected.map(|e| e.path.clone());
        if let Some(step) = self.trail.get_mut(self.at) {
            step.part = self.part;
            step.selected = selected;
        }
    }

    /// Changes whenever the listed results may have.
    pub fn revision(&self) -> (u64, bool, u32) {
        let ready = self.status == SimilarStatus::Ready;
        (self.ticket, ready, self.arranged)
    }

    /// Keep the selected sound selected in the results that replace these.
    pub(crate) fn keep_selected(&mut self) {
        self.keep_selected = true;
    }

    /// Leave the previous results up while this search runs.
    pub(crate) fn keep_showing(&mut self, mut old: SimilarSearch) {
        self.found = std::mem::take(&mut old.found);
        self.picked = old.picked.take();
        self.lens = old.lens;
        self.sounds = std::mem::take(&mut old.sounds);
        self.ranks = std::mem::take(&mut old.ranks);
        self.entries = std::mem::take(&mut old.entries);
        self.selected = old.selected;
        self.showing = old.showing;
        self.trail = std::mem::take(&mut old.trail);
        self.at = old.at;
        if old.reference == self.reference {
            self.reference_peaks = old.reference_peaks.take();
            self.reference_seconds = old.reference_seconds;
            self.reference_shape = old.reference_shape.take();
            self.reference_active_ms = old.reference_active_ms;
        }
    }

    pub(crate) fn apply(&mut self, found: Found) {
        if let Some((peaks, seconds)) = found.peaks {
            self.reference_peaks = Some(peaks);
            self.reference_seconds = seconds;
            self.reference_shape = found.shape;
            self.reference_active_ms = found.active_ms;
        }
        let selected = self.selected.take().filter(|_| self.keep_selected);
        let selected = selected.and_then(|i| Some(self.entries.get(i)?.path.clone()));
        let selected = selected.or(self.reselect.take());
        self.showing = found.result.is_ok();
        match found.result {
            Ok(sounds) => {
                // Of the same reference those picked stay, as far as they are found.
                self.picked = self.picked.take().filter(|p| {
                    self.keep_selected && sounds.iter().any(|s| p.contains(&s.entry.path))
                });
                self.found = sounds;
                lens::stand(&mut self.found);
                // With nothing chosen before, the closest match is, unheard.
                self.arrange(selected);
                self.status = SimilarStatus::Ready;
            }
            Err(status) => {
                self.picked = None;
                self.found.clear();
                self.arrange(None);
                self.status = status;
            }
        }
    }
}

impl Drop for SimilarSearch {
    fn drop(&mut self) {
        self.cancelled.store(true, Ordering::Release);
    }
}

struct Find {
    ticket: u64,
    root: PathBuf,
    reference: PathBuf,
    part: MatchPart,
    cancelled: Arc<AtomicBool>,
}

enum Message {
    Find(Find),
    /// The files or the index of this library changed on disk.
    Forget(PathBuf),
    Shutdown,
}

pub(crate) struct Found {
    pub ticket: u64,
    /// The reference drawn, and how long it is in seconds.
    peaks: Option<(WaveformPeaks, f64)>,
    shape: Option<Shape>,
    active_ms: f64,
    result: Result<Vec<SimilarSound>, SimilarStatus>,
}

/// What the worker sends: results, then the shapes an older index lacked.
pub(crate) enum Answer {
    Found(Found),
    Shapes {
        ticket: u64,
        shapes: Vec<Option<Shape>>,
    },
}

/// Background indexing of one library.
pub(crate) struct Indexing {
    pub root: PathBuf,
    progress: Arc<[AtomicUsize; 2]>,
    rx: mpsc::Receiver<Result<IndexReport, String>>,
}

impl Indexing {
    /// `(done, total)`. The total is 0 while files are still being listed.
    pub fn progress(&self) -> (usize, usize) {
        let [done, total] = &*self.progress;
        (done.load(Ordering::Relaxed), total.load(Ordering::Relaxed))
    }

    pub fn finished(&self) -> Option<Result<IndexReport, String>> {
        match self.rx.try_recv() {
            Ok(result) => Some(result),
            Err(mpsc::TryRecvError::Empty) => None,
            Err(mpsc::TryRecvError::Disconnected) => Some(Err("indexing stopped".into())),
        }
    }

    pub fn start(root: PathBuf, workers: &mut Workers) -> Indexing {
        let progress = Arc::new([AtomicUsize::new(0), AtomicUsize::new(0)]);
        let (tx, rx) = mpsc::channel();
        let (shared, folder) = (progress.clone(), root.clone());
        workers.spawn(move |cancel, wake| {
            let result = similarity::index(
                &folder,
                &mut |p| {
                    if let Progress::Analyzing { done, total } = p {
                        shared[1].store(total, Ordering::Relaxed);
                        shared[0].store(done.min(total), Ordering::Relaxed);
                        wake();
                    }
                },
                &|| cancel.load(Ordering::Acquire),
            );
            // The worker wakes its owner once this has been sent.
            let _ = tx.send(result.map(|(_, report)| report).map_err(|e| e.to_string()));
        });
        Indexing { root, progress, rx }
    }
}

/// How far each library's search index is behind its folder, looked up in the
/// background when something asks, never on a timer.
#[derive(Default)]
pub(crate) struct Freshness {
    counts: HashMap<PathBuf, usize>,
    running: Option<(PathBuf, mpsc::Receiver<Option<usize>>)>,
    /// Asked for while another look was running.
    waiting: Vec<PathBuf>,
    checked: HashMap<PathBuf, Instant>,
}

impl Freshness {
    pub fn stale_files(&self, root: &Path) -> usize {
        self.counts.get(root).copied().unwrap_or(0)
    }

    /// Whether the library has a search index, as far as anyone has looked.
    pub fn indexed(&self, root: &Path) -> bool {
        self.counts.contains_key(root)
    }

    pub fn busy(&self) -> bool {
        self.running.is_some()
    }

    pub fn check(&mut self, root: PathBuf, workers: &mut Workers) {
        if !self.waiting.contains(&root) {
            self.waiting.push(root);
        }
        self.start(workers);
    }

    /// Look again unless it was done recently. Listing a large library is too much
    /// work to repeat for every search.
    pub fn check_if_old(&mut self, root: PathBuf, workers: &mut Workers) {
        let recent = |at: &Instant| at.elapsed() < Duration::from_secs(60);
        if !self.checked.get(&root).is_some_and(recent) {
            self.check(root, workers);
        }
    }

    fn start(&mut self, workers: &mut Workers) {
        while self.running.is_none() && !self.waiting.is_empty() {
            let root = self.waiting.remove(0);
            if !SimilarityStore::exists(&root) {
                self.counts.remove(&root);
                continue;
            }
            self.checked.insert(root.clone(), Instant::now());
            let (tx, rx) = Completion::channel(1, workers.wake.clone());
            let folder = root.clone();
            workers.spawn(move |cancel, _wake| {
                let stale = similarity::stale(&folder, &|| cancel.load(Ordering::Acquire));
                if let Err(e) = &stale {
                    log::warn!("checking the index of {}: {e}", folder.display());
                }
                let _ = tx.send(stale.ok().map(|s| s.total()));
            });
            self.running = Some((root, rx));
        }
    }

    /// Whether a count changed.
    pub fn poll(&mut self, workers: &mut Workers) -> bool {
        let Some((root, rx)) = &self.running else {
            return false;
        };
        let found = match rx.try_recv() {
            Err(mpsc::TryRecvError::Empty) => return false,
            found => found.ok().flatten(),
        };
        let changed = found.is_some_and(|n| self.counts.insert(root.clone(), n).unwrap_or(0) != n);
        self.running = None;
        self.start(workers);
        changed
    }
}

pub(crate) struct SoundWorker {
    tx: mpsc::Sender<Message>,
    pub rx: mpsc::Receiver<Answer>,
    last_ticket: u64,
}

impl SoundWorker {
    pub fn spawn(workers: &mut Workers) -> SoundWorker {
        let (tx, requests) = mpsc::channel();
        let (done, rx) = Completion::channel(8, workers.wake.clone());
        workers.spawn(move |cancel, _wake| {
            let mut searcher = Searcher::default();
            while let Ok(message) = requests.recv() {
                if cancel.load(Ordering::Acquire) {
                    return;
                }
                match message {
                    Message::Find(find) if find.cancelled.load(Ordering::Acquire) => {}
                    Message::Find(find) => {
                        let (found, matches) = searcher.find(&find);
                        if done.send(Answer::Found(found)).is_err() {
                            return;
                        }
                        let Some(shapes) = searcher.missing_shapes(&find, &matches) else {
                            continue;
                        };
                        let ticket = find.ticket;
                        if done.send(Answer::Shapes { ticket, shapes }).is_err() {
                            return;
                        }
                    }
                    Message::Forget(root) => {
                        searcher.indexes.remove(&root);
                        // The reference may have changed too. A deleted one is
                        // kept, so that its search can still be repeated.
                        searcher.query.take_if(|q| q.0.is_file());
                    }
                    Message::Shutdown => return,
                }
            }
        });
        SoundWorker {
            tx,
            rx,
            last_ticket: 0,
        }
    }

    pub fn find(&mut self, root: PathBuf, reference: PathBuf, part: MatchPart) -> SimilarSearch {
        self.last_ticket += 1;
        let cancelled = Arc::new(AtomicBool::new(false));
        let _ = self.tx.send(Message::Find(Find {
            ticket: self.last_ticket,
            root: root.clone(),
            reference: reference.clone(),
            part,
            cancelled: cancelled.clone(),
        }));
        SimilarSearch {
            reference,
            part,
            root,
            status: SimilarStatus::Searching,
            reference_peaks: None,
            reference_seconds: 0.0,
            reference_shape: None,
            reference_active_ms: 0.0,
            found: Vec::new(),
            picked: None,
            lens: Lens::default(),
            ranks: Vec::new(),
            arranged: 0,
            sounds: Vec::new(),
            entries: Vec::new(),
            selected: None,
            showing: false,
            ticket: self.last_ticket,
            cancelled,
            keep_selected: false,
            reselect: None,
            trail: Vec::new(),
            at: 0,
            shapes_revision: 0,
        }
    }

    pub fn forget(&self, root: &Path) {
        let _ = self.tx.send(Message::Forget(root.to_path_buf()));
    }

    pub fn shutdown(&mut self) {
        let _ = self.tx.send(Message::Shutdown);
        // A worker blocked on a full channel must see it close.
        let (_, rx) = mpsc::channel();
        drop(std::mem::replace(&mut self.rx, rx));
    }
}

/// The sound searched with: its file, what it is compared by, its waveform and
/// length in seconds, and its shape.
type Reference = (PathBuf, PreparedQuery, (WaveformPeaks, f64), Option<Shape>);

#[derive(Default)]
struct Searcher {
    linda: Option<Analyzer>,
    indexes: HashMap<PathBuf, SoundIndex>,
    /// The last reference, so that matching another part of it is immediate.
    query: Option<Reference>,
}

impl Searcher {
    fn find(&mut self, find: &Find) -> (Found, Vec<Match>) {
        let mut matches = Vec::new();
        let result = self.search(find, &mut matches).map_err(|e| match e {
            SimilarityError::NotIndexed(_) => SimilarStatus::NotIndexed,
            SimilarityError::TooLong(_) => SimilarStatus::Failed(format!(
                "Longer than {} seconds. Punks can play this sound but not search by it yet.",
                linda::MAX_SECONDS
            )),
            e => SimilarStatus::Failed(e.to_string()),
        });
        let query = self.query.as_ref().filter(|q| q.0 == find.reference);
        let found = Found {
            ticket: find.ticket,
            peaks: query.map(|q| q.2.clone()),
            shape: query.and_then(|q| q.3.clone()),
            active_ms: query.map_or(0.0, |q| q.1.active_ms),
            result,
        };
        (found, matches)
    }

    /// Shapes for the results that had none, read from their files.
    fn missing_shapes(&mut self, find: &Find, matches: &[Match]) -> Option<Vec<Option<Shape>>> {
        let index = self.indexes.get_mut(&find.root)?;
        let mut shapes = index.shapes(matches);
        if shapes.iter().all(Option::is_some) {
            return None;
        }
        let cancelled = || find.cancelled.load(Ordering::Acquire);
        index.measure_shapes(matches, &mut shapes, &cancelled);
        (!cancelled()).then_some(shapes)
    }

    fn search(
        &mut self,
        find: &Find,
        matches: &mut Vec<Match>,
    ) -> Result<Vec<SimilarSound>, SimilarityError> {
        if self.query.as_ref().is_none_or(|q| q.0 != find.reference) {
            self.query = None;
            let linda = self.linda.get_or_insert_with(Analyzer::new);
            let query = Query {
                path: find.reference.clone(),
                selection: None,
            };
            let prepared = query.prepare(linda)?;
            let audio =
                decode_file(&find.reference).map_err(|e| SimilarityError::Query(e.to_string()))?;
            let samples = audio.interleaved.len() / audio.channels.max(1) as usize;
            let peaks = compute_peaks(
                &audio.interleaved,
                audio.channels as usize,
                REFERENCE_BUCKETS.min(samples),
            );
            let seconds = samples as f64 / audio.sample_rate.max(1) as f64;
            let shape = shape::measure(&audio);
            self.query = Some((find.reference.clone(), prepared, (peaks, seconds), shape));
        }
        if !self.indexes.contains_key(&find.root) {
            let index = SoundIndex::open(&find.root)?;
            self.indexes.insert(find.root.clone(), index);
        }
        let (_, prepared, ..) = self.query.as_ref().expect("prepared above");
        let index = self.indexes.get_mut(&find.root).expect("opened above");
        let found = index.search(prepared, SearchMethod::Compact, find.part, None, LIMIT)?;
        let shapes = index.shapes(&found);
        *matches = found.clone();
        Ok(found
            .into_iter()
            .zip(shapes)
            .map(|(m, shape)| {
                let text = |s: Option<&std::ffi::OsStr>| {
                    s.map(|s| s.to_string_lossy().into_owned())
                        .unwrap_or_default()
                };
                let folder = m.path.parent().unwrap_or(&m.path);
                SimilarSound {
                    folder: folder
                        .strip_prefix(&find.root)
                        .unwrap_or(folder)
                        .to_string_lossy()
                        .into_owned(),
                    active_ms: m.active_ms,
                    shape,
                    standing: None,
                    entry: FileEntry {
                        name: text(m.path.file_name()),
                        extension: text(m.path.extension()).to_ascii_lowercase(),
                        size_bytes: m.size,
                        is_directory: false,
                        path: m.path,
                    },
                }
            })
            .collect())
    }
}
