//! Small waveforms for the rows of a listing: a level per stretch of each file,
//! and its length, computed on two background threads.
//!
//! Only what was last asked for is queued. Results stay in memory, checked
//! against the file's size and modification time whenever they are asked for
//! again. Nothing is written to disk.

use std::collections::{HashSet, VecDeque};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::time::SystemTime;

use lru::LruCache;

use crate::worker::{WakeCallback, Workers};

pub const BUCKETS: usize = 160;
/// Longer files get a length and no waveform.
pub const MAX_SECONDS: f64 = 30.0;
const CAPACITY: usize = 4096;
const WORKERS: usize = 2;

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Thumbnail {
    /// Length of the whole file. `None` if it could not be read.
    pub seconds: Option<f64>,
    /// Peak amplitude of each of [`BUCKETS`] equal stretches of the whole file,
    /// 255 being full scale. `None` if there is nothing to draw.
    pub levels: Option<[u8; BUCKETS]>,
}

/// Size and modification time, or `None` for a file that cannot be found.
type Stamp = Option<(u64, Option<SystemTime>)>;

struct State {
    wanted: VecDeque<PathBuf>,
    busy: HashSet<PathBuf>,
    done: LruCache<PathBuf, (Stamp, Thumbnail)>,
    version: u64,
    stop: bool,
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

pub(crate) struct Thumbnails {
    shared: Arc<Shared>,
}

impl Thumbnails {
    pub fn spawn(workers: &mut Workers) -> Thumbnails {
        Self::with_capacity(workers, CAPACITY)
    }

    fn with_capacity(workers: &mut Workers, capacity: usize) -> Thumbnails {
        let shared = Arc::new(Shared {
            state: Mutex::new(State {
                wanted: VecDeque::new(),
                busy: HashSet::new(),
                done: LruCache::new(capacity.try_into().expect("not zero")),
                version: 0,
                stop: false,
            }),
            ready: Condvar::new(),
        });
        for _ in 0..WORKERS {
            let shared = shared.clone();
            workers.spawn(move |cancel, wake| work(&shared, &cancel, &wake));
        }
        Thumbnails { shared }
    }

    /// Compute these, first first, instead of whatever was still waiting.
    pub fn request(&self, paths: Vec<PathBuf>) {
        self.shared.lock().wanted = paths.into();
        self.shared.ready.notify_all();
    }

    pub fn get(&self, path: &Path) -> Option<Thumbnail> {
        self.shared.lock().done.get(path).map(|found| found.1)
    }

    pub fn version(&self) -> u64 {
        self.shared.lock().version
    }

    pub fn pending(&self) -> bool {
        let state = self.shared.lock();
        !state.wanted.is_empty() || !state.busy.is_empty()
    }

    pub fn shutdown(&self) {
        self.shared.lock().stop = true;
        self.shared.ready.notify_all();
    }
}

fn work(shared: &Shared, cancel: &AtomicBool, wake: &WakeCallback) {
    let mut state = shared.lock();
    loop {
        if state.stop {
            return;
        }
        let Some(path) = state.wanted.pop_front() else {
            state = shared.ready.wait(state).unwrap_or_else(|e| e.into_inner());
            continue;
        };
        // The other thread has it.
        if !state.busy.insert(path.clone()) {
            continue;
        }
        let known = state.done.peek(&path).copied();
        drop(state);

        let stamp = std::fs::metadata(&path)
            .ok()
            .map(|m| (m.len(), m.modified().ok()));
        let kept = known.filter(|known| known.0 == stamp);
        let thumbnail = kept.map_or_else(|| make(&path, cancel), |known| known.1);

        state = shared.lock();
        state.busy.remove(&path);
        // It may have been dropped to make room while the lock was released.
        if kept.is_none() || !state.done.contains(&path) {
            state.done.put(path, (stamp, thumbnail));
            state.version += 1;
        }
        if state.wanted.is_empty() && state.busy.is_empty() {
            wake();
        }
    }
}

fn make(path: &Path, cancel: &AtomicBool) -> Thumbnail {
    let cancelled = || cancel.load(Ordering::Acquire);
    // A decoder that panics on a damaged file must not end the thread.
    let read = catch_unwind(AssertUnwindSafe(|| {
        punks_audio::overview(path, BUCKETS, MAX_SECONDS, cancelled)
    }));
    match read {
        Ok(Ok(overview)) => Thumbnail {
            seconds: overview.seconds,
            levels: overview
                .envelope
                .map(|envelope| std::array::from_fn(|i| (envelope[i] * 255.0).round() as u8)),
        },
        _ => Thumbnail {
            seconds: None,
            levels: None,
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{Duration, Instant};

    const RATE: u32 = 8000;

    /// A mono 16-bit WAV of `frames` samples.
    fn wav(path: &Path, frames: usize, sample: impl Fn(usize) -> f32) {
        let data: Vec<u8> = (0..frames)
            .flat_map(|i| ((sample(i) * 32767.0) as i16).to_le_bytes())
            .collect();
        let mut out = b"RIFF".to_vec();
        out.extend((36 + data.len() as u32).to_le_bytes());
        out.extend(b"WAVEfmt \x10\0\0\0\x01\0\x01\0");
        out.extend(RATE.to_le_bytes());
        out.extend((RATE * 2).to_le_bytes());
        out.extend(b"\x02\0\x10\0data");
        out.extend((data.len() as u32).to_le_bytes());
        out.extend(data);
        std::fs::write(path, out).unwrap();
    }

    struct Fixture(PathBuf);
    impl Fixture {
        fn new(name: &str) -> Self {
            let p =
                std::env::temp_dir().join(format!("punks-thumbs-{name}-{}", std::process::id()));
            std::fs::create_dir_all(&p).unwrap();
            Self(p)
        }
    }
    impl Drop for Fixture {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    fn settle(thumbnails: &Thumbnails) {
        let deadline = Instant::now() + Duration::from_secs(20);
        while thumbnails.pending() {
            assert!(Instant::now() < deadline, "thumbnails never finished");
            std::thread::sleep(Duration::from_millis(2));
        }
    }

    fn with(capacity: usize, test: impl FnOnce(&Thumbnails)) {
        let mut workers = Workers::new(Arc::new(|| {}));
        let thumbnails = Thumbnails::with_capacity(&mut workers, capacity);
        test(&thumbnails);
        thumbnails.shutdown();
        workers.shutdown();
    }

    #[test]
    fn levels_follow_the_signal_over_the_whole_file() {
        let f = Fixture::new("levels");
        let path = f.0.join("steps.wav");
        // Half scale, then silence, then a quarter, a third of the file each.
        wav(&path, 4800, |i| [0.5, 0.0, -0.25][i / 1600]);
        with(8, |t| {
            t.request(vec![path.clone()]);
            settle(t);
            let found = t.get(&path).unwrap();
            assert!((found.seconds.unwrap() - 0.6).abs() < 1e-9);
            let levels = found.levels.unwrap();
            // A bucket on a boundary may take either side.
            let (one, two) = (BUCKETS / 3, 2 * BUCKETS / 3);
            assert!(levels[..one - 1].iter().all(|&v| v == 127), "{levels:?}");
            assert!(
                levels[one + 1..two - 1].iter().all(|&v| v == 0),
                "{levels:?}"
            );
            assert!(levels[two + 1..].iter().all(|&v| v == 64), "{levels:?}");
        });
    }

    #[test]
    fn long_and_undecodable_files_have_a_definite_answer_that_is_kept() {
        let f = Fixture::new("none");
        let long = f.0.join("long.wav");
        wav(&long, RATE as usize * 31, |_| 0.1);
        let broken = f.0.join("broken.wav");
        std::fs::write(&broken, b"not audio").unwrap();
        let missing = f.0.join("missing.wav");
        with(8, |t| {
            let paths = vec![long.clone(), broken.clone(), missing.clone()];
            t.request(paths.clone());
            settle(t);
            let found = t.get(&long).unwrap();
            assert_eq!((found.seconds, found.levels), (Some(31.0), None));
            for path in [&broken, &missing] {
                let found = t.get(path).unwrap();
                assert_eq!((found.seconds, found.levels), (None, None));
            }
            let version = t.version();
            t.request(paths);
            settle(t);
            assert_eq!(t.version(), version, "nothing is tried again");
        });
    }

    #[test]
    fn a_changed_file_is_read_again() {
        let f = Fixture::new("changed");
        let path = f.0.join("a.wav");
        wav(&path, 800, |_| 0.5);
        with(8, |t| {
            t.request(vec![path.clone()]);
            settle(t);
            wav(&path, 1600, |_| 1.0);
            t.request(vec![path.clone()]);
            settle(t);
            let found = t.get(&path).unwrap();
            assert_eq!(found.seconds, Some(0.2));
            assert_eq!(found.levels.unwrap()[0], 255);
        });
    }

    #[test]
    fn the_least_recently_used_are_dropped() {
        let f = Fixture::new("evict");
        let paths: Vec<_> = (0..3).map(|i| f.0.join(format!("{i}.wav"))).collect();
        paths.iter().for_each(|p| wav(p, 80, |_| 0.5));
        with(2, |t| {
            for path in &paths {
                t.request(vec![path.clone()]);
                settle(t);
            }
            assert!(t.get(&paths[0]).is_none());
            assert!(t.get(&paths[1]).is_some() && t.get(&paths[2]).is_some());
        });
    }

    #[test]
    fn a_new_request_drops_what_was_still_waiting() {
        let f = Fixture::new("cancel");
        let paths: Vec<_> = (0..200).map(|i| f.0.join(format!("{i}.wav"))).collect();
        paths
            .iter()
            .for_each(|p| wav(p, RATE as usize * 5, |_| 0.5));
        with(512, |t| {
            t.request(paths[..199].to_vec());
            t.request(paths[199..].to_vec());
            settle(t);
            assert!(t.get(&paths[199]).is_some());
            // Only what the threads took between the two requests.
            let early = paths[..199].iter().filter(|p| t.get(p).is_some()).count();
            assert!(early < 20, "{early} were still computed");
        });
    }
}
