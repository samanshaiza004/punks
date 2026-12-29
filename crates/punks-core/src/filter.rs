//! Narrowing a listing to some kinds of file and a range of lengths.
//!
//! A kind is known at once. Lengths are read from the files' headers on a
//! background thread, in the order of the listing. The rows shown end at the
//! first file whose length is still to come, so rows are only ever added at the
//! end and an index into them keeps its meaning.

use std::collections::{HashMap, VecDeque};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};
use std::sync::atomic::Ordering;
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use crate::filesystem::FileEntry;
use crate::thumbs::MAX_SECONDS;
use crate::worker::Workers;

/// How often lengths are reported while more are being read.
const REPORT_EVERY: Duration = Duration::from_millis(100);

#[derive(Clone, Debug, Default, PartialEq)]
pub struct ListFilter {
    /// Lowercase extensions to keep. Empty keeps every kind.
    pub kinds: Vec<String>,
    /// Keep sounds of at least the first and less than the second, in seconds.
    pub seconds: Option<(f64, f64)>,
}

impl ListFilter {
    pub fn is_empty(&self) -> bool {
        self.kinds.is_empty() && self.seconds.is_none()
    }

    fn keeps_kind(&self, entry: &FileEntry) -> bool {
        self.kinds.is_empty() || self.kinds.contains(&entry.extension)
    }
}

/// Which listing a [`Filtered`] was made from.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) struct Base {
    pub listing_revision: u64,
    pub search_revision: u64,
    pub favorites: bool,
}

/// The rows of a listing that pass its tab's filter. Folders always do, so that
/// a filter never stands in the way of browsing.
pub(crate) struct Filtered {
    pub base: Base,
    /// Differs between any two filterings of a session.
    pub revision: u64,
    pub entries: Vec<FileEntry>,
    /// The index of each row in the listing, ascending.
    source: Vec<usize>,
    /// How much of the listing has been gone through.
    checked: usize,
}

impl Filtered {
    pub fn new(base: Base, revision: u64) -> Self {
        Self {
            base,
            revision,
            entries: Vec::new(),
            source: Vec::new(),
            checked: 0,
        }
    }

    pub fn source(&self, row: usize) -> Option<usize> {
        self.source.get(row).copied()
    }

    pub fn row_of(&self, source: usize) -> Option<usize> {
        self.source.binary_search(&source).ok()
    }

    pub fn checked(&self) -> usize {
        self.checked
    }

    /// Go on through `listing` as far as lengths are known.
    pub fn extend(&mut self, listing: &[FileEntry], filter: &ListFilter, lengths: &Lengths) {
        if self.checked >= listing.len() {
            return;
        }
        let state = lengths.shared.lock();
        for (index, entry) in listing.iter().enumerate().skip(self.checked) {
            let keep = if entry.is_directory {
                true
            } else if !filter.keeps_kind(entry) {
                false
            } else if let Some((min, max)) = filter.seconds {
                match state.known(entry) {
                    Some(Some(seconds)) => seconds >= min && seconds < max,
                    // It could not be read.
                    Some(None) => false,
                    None => break,
                }
            } else {
                true
            };
            if keep {
                self.entries.push(entry.clone());
                self.source.push(index);
            }
            self.checked = index + 1;
        }
    }
}

struct State {
    wanted: VecDeque<(PathBuf, u64)>,
    /// By path, with the size the file had. `None` for one that cannot be read.
    done: HashMap<PathBuf, (u64, Option<f64>)>,
    stop: bool,
}

impl State {
    fn known(&self, entry: &FileEntry) -> Option<Option<f64>> {
        let (size, seconds) = self.done.get(&entry.path)?;
        (*size == entry.size_bytes).then_some(*seconds)
    }
}

struct Shared {
    state: Mutex<State>,
    ready: Condvar,
}

impl Shared {
    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }
}

/// Reads the lengths of files, and keeps them for the session.
pub(crate) struct Lengths {
    shared: Arc<Shared>,
}

impl Lengths {
    pub fn spawn(workers: &mut Workers) -> Self {
        let shared = Arc::new(Shared {
            state: Mutex::new(State {
                wanted: VecDeque::new(),
                done: HashMap::new(),
                stop: false,
            }),
            ready: Condvar::new(),
        });
        let worker = shared.clone();
        workers.spawn(move |cancel, wake| {
            let mut reported = Instant::now();
            let mut state = worker.lock();
            loop {
                if state.stop {
                    return;
                }
                let Some((path, size)) = state.wanted.pop_front() else {
                    state = worker.ready.wait(state).unwrap_or_else(|e| e.into_inner());
                    continue;
                };
                drop(state);
                let seconds = length(&path, || cancel.load(Ordering::Acquire));
                state = worker.lock();
                state.done.insert(path, (size, seconds));
                if state.wanted.is_empty() || reported.elapsed() >= REPORT_EVERY {
                    reported = Instant::now();
                    wake();
                }
            }
        });
        Self { shared }
    }

    /// Read the lengths of these that are not known, first first, instead of
    /// whatever was still waiting.
    pub fn request<'a>(&self, entries: impl Iterator<Item = &'a FileEntry>) {
        let mut state = self.shared.lock();
        let wanted = entries
            .filter(|entry| state.known(entry).is_none())
            .map(|entry| (entry.path.clone(), entry.size_bytes))
            .collect();
        state.wanted = wanted;
        drop(state);
        self.shared.ready.notify_all();
    }

    pub fn shutdown(&self) {
        self.shared.lock().stop = true;
        self.shared.ready.notify_all();
    }
}

/// What a filter needs of the files in `listing` from `first` on.
pub(crate) fn unread<'a>(
    listing: &'a [FileEntry],
    first: usize,
    filter: &'a ListFilter,
) -> impl Iterator<Item = &'a FileEntry> {
    listing
        .iter()
        .skip(first)
        .filter(|entry| !entry.is_directory && filter.keeps_kind(entry))
}

/// The header tells the length of most files. One whose header does not is
/// decoded, up to the length of a sound that gets a waveform; past that it is
/// only known to be long.
fn length(path: &Path, cancelled: impl Fn() -> bool) -> Option<f64> {
    let read = |limit| {
        // A decoder that panics on a damaged file must not end the thread.
        catch_unwind(AssertUnwindSafe(|| {
            punks_audio::overview(path, 1, limit, &cancelled)
        }))
        .ok()?
        .ok()
    };
    match read(0.0)?.seconds {
        Some(seconds) => Some(seconds),
        None => Some(read(MAX_SECONDS)?.seconds.unwrap_or(f64::MAX)),
    }
}
