//! Search by sound for an interactive client: an index that stays in memory, a
//! worker that answers one search at a time, and indexing in the background.
//! What is compared and how is [`crate::similarity`]'s business.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{mpsc, Arc};
use std::time::{Duration, Instant};

use linda::Analyzer;
use punks_audio::{compute_peaks, decode_file, WaveformPeaks};
use punks_library::SimilarityStore;

use crate::similarity::{
    self, IndexReport, MatchPart, PreparedQuery, Progress, Query, SearchMethod, SimilarityError,
    SoundIndex,
};
use crate::worker::{Completion, Workers};
use crate::FileEntry;

/// Enough to audition from, and far more than anyone steps through.
const LIMIT: usize = 200;
const REFERENCE_BUCKETS: usize = 256;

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
}

/// A tab's search by sound. It covers the tab's browsing or text results, which
/// come back when it is closed.
pub struct SimilarSearch {
    pub reference: PathBuf,
    pub part: MatchPart,
    pub root: PathBuf,
    pub status: SimilarStatus,
    pub reference_peaks: Option<WaveformPeaks>,
    pub(crate) sounds: Vec<SimilarSound>,
    pub(crate) entries: Vec<FileEntry>,
    pub(crate) selected: Option<usize>,
    /// Whether there are results to list. Until then the tab shows what it did.
    pub(crate) showing: bool,
    pub(crate) ticket: u64,
    cancelled: Arc<AtomicBool>,
    /// The same search again over a refreshed index, so the selection stays.
    refreshing: bool,
}

impl SimilarSearch {
    pub fn sounds(&self) -> &[SimilarSound] {
        &self.sounds
    }

    /// Changes whenever the listed results may have.
    pub fn revision(&self) -> (u64, bool) {
        (self.ticket, self.status == SimilarStatus::Ready)
    }

    /// Keep the selected sound selected in the results that replace these.
    pub(crate) fn refreshing(&mut self) {
        self.refreshing = true;
    }

    /// Leave the previous results up while this search runs.
    pub(crate) fn keep_showing(&mut self, mut old: SimilarSearch) {
        self.sounds = std::mem::take(&mut old.sounds);
        self.entries = std::mem::take(&mut old.entries);
        self.selected = old.selected;
        self.showing = old.showing;
        if old.reference == self.reference {
            self.reference_peaks = old.reference_peaks.take();
        }
    }

    pub(crate) fn apply(&mut self, found: Found) {
        if found.peaks.is_some() {
            self.reference_peaks = found.peaks;
        }
        let selected = self.selected.take().filter(|_| self.refreshing);
        let selected = selected.and_then(|i| Some(self.entries.get(i)?.path.clone()));
        self.showing = found.result.is_ok();
        match found.result {
            Ok(sounds) => {
                self.entries = sounds.iter().map(|s| s.entry.clone()).collect();
                self.sounds = sounds;
                self.selected =
                    selected.and_then(|path| self.entries.iter().position(|e| e.path == path));
                self.status = SimilarStatus::Ready;
            }
            Err(status) => {
                self.entries.clear();
                self.sounds.clear();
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
    peaks: Option<WaveformPeaks>,
    result: Result<Vec<SimilarSound>, SimilarStatus>,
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
    pub rx: mpsc::Receiver<Found>,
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
                        if done.send(searcher.find(&find)).is_err() {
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
            sounds: Vec::new(),
            entries: Vec::new(),
            selected: None,
            showing: false,
            ticket: self.last_ticket,
            cancelled,
            refreshing: false,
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

#[derive(Default)]
struct Searcher {
    linda: Option<Analyzer>,
    indexes: HashMap<PathBuf, SoundIndex>,
    /// The last reference, so that matching another part of it is immediate.
    query: Option<(PathBuf, PreparedQuery, WaveformPeaks)>,
}

impl Searcher {
    fn find(&mut self, find: &Find) -> Found {
        let result = self.search(find).map_err(|e| match e {
            SimilarityError::NotIndexed(_) => SimilarStatus::NotIndexed,
            SimilarityError::TooLong(_) => SimilarStatus::Failed(format!(
                "Longer than {} seconds. Punks can play this sound but not search by it yet.",
                linda::MAX_SECONDS
            )),
            e => SimilarStatus::Failed(e.to_string()),
        });
        let peaks = self.query.as_ref().filter(|q| q.0 == find.reference);
        Found {
            ticket: find.ticket,
            peaks: peaks.map(|q| q.2.clone()),
            result,
        }
    }

    fn search(&mut self, find: &Find) -> Result<Vec<SimilarSound>, SimilarityError> {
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
            let peaks = compute_peaks(
                &audio.interleaved,
                audio.channels as usize,
                REFERENCE_BUCKETS,
            );
            self.query = Some((find.reference.clone(), prepared, peaks));
        }
        if !self.indexes.contains_key(&find.root) {
            let index = SoundIndex::open(&find.root)?;
            self.indexes.insert(find.root.clone(), index);
        }
        let (_, prepared, _) = self.query.as_ref().expect("prepared above");
        let index = self.indexes.get_mut(&find.root).expect("opened above");
        let found = index.search(prepared, SearchMethod::Compact, find.part, None, LIMIT)?;
        Ok(found
            .into_iter()
            .map(|m| {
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
