//! The sound being auditioned when there is no output device to load it for, so
//! that it can still be seen. With a device the playback engine holds this.

use std::path::{Path, PathBuf};
use std::sync::atomic::Ordering;
use std::sync::{mpsc, Arc};

use punks_audio::{
    compute_peaks, decode_file, peaks, sounding, RequestSlot, TrackInfo, WaveformPeaks,
};

use crate::worker::{Completion, Workers};

struct Loaded {
    /// Of the decoded start of the file, which is all of it unless it is long.
    peaks: WaveformPeaks,
    seconds: f64,
    info: TrackInfo,
    full_peaks: Option<WaveformPeaks>,
}

type Decoded = Result<Loaded, String>;

pub(crate) struct Audition {
    requests: Arc<RequestSlot<Option<(u64, PathBuf)>>>,
    results: mpsc::Receiver<(u64, Decoded)>,
    /// Which request is current, so that an older one arriving late is dropped.
    ticket: u64,
    file: Option<PathBuf>,
    loaded: Option<Loaded>,
    pending: bool,
}

impl Audition {
    pub fn spawn(workers: &mut Workers) -> Audition {
        let requests = Arc::new(RequestSlot::<Option<(u64, PathBuf)>>::new());
        let (tx, results) = Completion::channel(1, workers.wake.clone());
        let slot = requests.clone();
        workers.spawn(move |cancel, _wake| {
            while let Some((ticket, path)) = slot.recv() {
                if cancel.load(Ordering::Acquire) || tx.send((ticket, load(&path))).is_err() {
                    break;
                }
            }
        });
        Audition {
            requests,
            results,
            ticket: 0,
            file: None,
            loaded: None,
            pending: false,
        }
    }

    pub fn load(&mut self, path: &Path) {
        if self.file.as_deref() == Some(path) && (self.pending || self.loaded.is_some()) {
            return;
        }
        self.ticket += 1;
        self.file = Some(path.to_path_buf());
        self.loaded = None;
        self.pending = true;
        self.requests.send(Some((self.ticket, path.to_path_buf())));
    }

    /// Forget the current file. What is still being decoded for it is dropped.
    pub fn clear(&mut self) {
        self.ticket += 1;
        self.file = None;
        self.loaded = None;
        self.pending = false;
    }

    /// The file that failed to load and why, if the current one just did.
    pub fn poll(&mut self) -> Option<(PathBuf, String)> {
        while let Ok((ticket, decoded)) = self.results.try_recv() {
            if ticket != self.ticket {
                continue;
            }
            self.pending = false;
            match decoded {
                Ok(loaded) => self.loaded = Some(loaded),
                Err(why) => return Some((self.file.clone()?, why)),
            }
        }
        None
    }

    pub fn loading(&self) -> Option<&Path> {
        self.file.as_deref().filter(|_| self.pending)
    }

    /// The file, once its waveform is here.
    pub fn file(&self) -> Option<&Path> {
        self.loaded.as_ref()?;
        self.file.as_deref()
    }

    pub fn info(&self) -> Option<&TrackInfo> {
        Some(&self.loaded.as_ref()?.info)
    }

    pub fn peaks(&self) -> Option<&WaveformPeaks> {
        let loaded = self.loaded.as_ref()?;
        Some(loaded.full_peaks.as_ref().unwrap_or(&loaded.peaks))
    }

    /// The `(start, duration)` in seconds that [`peaks`](Self::peaks) cover.
    pub fn axis(&self) -> Option<(f64, f64)> {
        let loaded = self.loaded.as_ref()?;
        let seconds = match loaded.full_peaks {
            Some(_) => loaded.info.source_duration.as_secs_f64(),
            None => loaded.seconds,
        };
        Some((0.0, seconds.max(1e-9)))
    }

    pub fn set_full_peaks(&mut self, path: &Path, peaks: WaveformPeaks) {
        if self.file.as_deref() == Some(path) {
            if let Some(loaded) = &mut self.loaded {
                loaded.full_peaks = Some(peaks);
            }
        }
    }

    pub fn shutdown(&mut self) {
        self.requests.send(None);
        // A worker blocked on a full channel must see it close.
        let (_, results) = mpsc::channel();
        drop(std::mem::replace(&mut self.results, results));
    }
}

/// Like the playback engine, decode only the start of a long file.
fn load(path: &Path) -> Decoded {
    let audio = decode_file(path).map_err(|e| e.to_string())?;
    let channels = (audio.channels as usize).max(1);
    Ok(Loaded {
        peaks: compute_peaks(&audio.interleaved, channels, peaks::DEFAULT_NUM_BUCKETS),
        seconds: (audio.interleaved.len() / channels) as f64 / audio.sample_rate.max(1) as f64,
        info: TrackInfo {
            source_sample_rate: audio.sample_rate,
            source_duration: audio.source_duration,
            truncated: audio.truncated,
            sound: (!audio.truncated)
                .then(|| sounding(&audio.interleaved, channels, audio.sample_rate))
                .flatten(),
            metadata: audio.metadata,
        },
        full_peaks: None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_cleared_file_reports_nothing_when_its_decode_fails() {
        let mut workers = Workers::new(Arc::new(|| {}));
        let mut audition = Audition::spawn(&mut workers);
        let missing = std::env::temp_dir().join("punks-no-such-file.wav");
        audition.load(&missing);
        audition.clear();
        assert!(audition.loading().is_none());
        // Its failure is ahead of this one, so it has been drained by then.
        audition.load(&missing.with_extension("aiff"));
        let failed = loop {
            if let Some(failed) = audition.poll() {
                break failed;
            }
            std::thread::sleep(std::time::Duration::from_millis(1));
        };
        assert_eq!(failed.0, missing.with_extension("aiff"));
        audition.shutdown();
        workers.shutdown();
    }
}
