use clock::Stamp;
pub use clock::{clock_ns, PlayClock};
use std::fmt;
use std::num::NonZeroUsize;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicPtr, AtomicU32, AtomicU64, AtomicUsize, Ordering};
use std::sync::mpsc;
use std::sync::{Arc, Condvar, Mutex};
use std::time::Duration;

use lru::LruCache;

use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use cpal::{SampleFormat, StreamConfig};

mod analysis;
mod clock;
mod decode;
pub mod metadata;
pub mod peaks;
mod resample;
mod sound;

pub use analysis::{
    amp_to_dbfs, instrument_from_path, pipeline_version, run_all, AnalysisContext, AnalysisReport,
    AudioBuffer,
};
pub use decode::{
    compute_source_peaks, compute_source_peaks_cancellable, decode_file, decode_window, overview,
    AudioMetadata, DecodedAudio, Overview,
};
pub use metadata::{
    resolve, Backend, Capability, Field, Metadata, MetadataBackend, MetadataError, MetadataSource,
    ResolvedMetadata, Sourced,
};
pub use peaks::{compute_peaks, WaveformPeaks};
pub use sound::sounding;

/// Container-level info about the currently loaded track: free-text metadata,
/// its true source length, and whether only a preview window was decoded.
#[derive(Debug, Clone)]
pub struct TrackInfo {
    pub metadata: AudioMetadata,
    pub source_sample_rate: u32,
    pub source_duration: Duration,
    pub truncated: bool,
    /// Where the sound is, in seconds: see [`sounding`]. `None` for silence and
    /// for a long file, whose end has not been read.
    pub sound: Option<(f64, f64)>,
}

#[derive(Debug, Clone)]
pub enum PlaybackStatus {
    Idle,
    Loading {
        file: PathBuf,
    },
    Playing {
        file: PathBuf,
        position: Duration,
        duration: Duration,
    },
    Paused {
        file: PathBuf,
        position: Duration,
        duration: Duration,
    },
}

#[derive(Debug)]
pub enum PlaybackError {
    DecodeError(String),
    DeviceError(String),
    UnsupportedFormat,
}

impl fmt::Display for PlaybackError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            PlaybackError::DecodeError(e) => write!(f, "decode error: {e}"),
            PlaybackError::DeviceError(e) => write!(f, "device error: {e}"),
            PlaybackError::UnsupportedFormat => write!(f, "unsupported audio format"),
        }
    }
}

impl std::error::Error for PlaybackError {}

struct SharedState {
    /// Raw pointer to the control-owned published buffer. The callback only
    /// borrows this pointer between `callback_users` increment/decrement;
    /// `PlaybackEngine` retains the owning `Box` until that count is zero.
    published: AtomicPtr<PublishedAudio>,
    volume: AtomicU32,
    looping: AtomicBool,
    callback_users: AtomicUsize,
    acknowledged_generation: AtomicU64,
    stream_failed: AtomicBool,
}

struct DecodeTarget {
    sample_rate: AtomicU32,
    channels: AtomicUsize,
}

#[derive(Clone)]
struct PreparedAudio {
    samples: Vec<f32>,
    total_frames: usize,
    file: PathBuf,
    peaks: WaveformPeaks,
    info: TrackInfo,
    /// Where in the source this buffer starts (0 for a from-the-start preview).
    window_start: Duration,
    device_rate: u32,
}

/// The published sample object visible to the CPAL callback. Its sample data
/// and metadata are immutable; only its per-buffer atomics change during
/// playback. Its `Arc` is cloned and dropped only by the control side.
struct PublishedAudio {
    generation: u64,
    audio: Arc<PreparedAudio>,
    cursor: AtomicUsize,
    playing: AtomicBool,
    /// The samples to play and repeat. An end of 0 means all of them. Read apart
    /// from each other, so a callback may see one of them a moment early.
    span_start: AtomicUsize,
    span_end: AtomicUsize,
    stamp: Stamp,
}

/// What is left on after a sound that is cut short, and before one that repeats.
const SOUND_LEAD: f64 = 0.02;
const SOUND_MARGIN: f64 = 0.15;
/// The fade at an edge that is not the file's own, so that it does not click.
const EDGE_FADE: f64 = 0.003;

impl SharedState {
    fn new() -> Self {
        Self {
            published: AtomicPtr::new(std::ptr::null_mut()),
            volume: AtomicU32::new(1.0f32.to_bits()),
            looping: AtomicBool::new(false),
            callback_users: AtomicUsize::new(0),
            acknowledged_generation: AtomicU64::new(0),
            stream_failed: AtomicBool::new(false),
        }
    }
}

fn build_stream(
    device: &cpal::Device,
    config: &StreamConfig,
    shared: &Arc<SharedState>,
) -> Result<cpal::Stream, PlaybackError> {
    let callback_shared = Arc::clone(shared);
    let error_shared = Arc::clone(shared);
    let stream = device
        .build_output_stream(
            config,
            move |data: &mut [f32], info: &cpal::OutputCallbackInfo| {
                let times = info.timestamp();
                let ahead = times.playback.duration_since(&times.callback);
                let heard_at = clock_ns() + ahead.map_or(0, |ahead| ahead.as_nanos() as i64);
                audio_callback(data, &callback_shared, heard_at);
            },
            move |_err| {
                // CPAL invokes this outside the data callback. Keep it to an
                // atomic fault signal; control-side `poll()` owns recovery and
                // user-visible error creation.
                error_shared.stream_failed.store(true, Ordering::Release);
            },
            None,
        )
        .map_err(|e| PlaybackError::DeviceError(e.to_string()))?;
    stream
        .play()
        .map_err(|e| PlaybackError::DeviceError(e.to_string()))?;
    Ok(stream)
}

/// A "latest wins" single-slot mailbox: `send` replaces whatever is waiting
/// (if anything), `recv` blocks until a value is available. This coalesces
/// rapid requests into a single persistent worker thread — if several `send`s
/// land before the worker is free, only the most recent one is ever received.
/// Reused by both the decode worker (here) and the browser's peaks worker.
pub struct RequestSlot<T> {
    slot: Mutex<Option<T>>,
    cv: Condvar,
}

impl<T> RequestSlot<T> {
    pub fn new() -> Self {
        RequestSlot {
            slot: Mutex::new(None),
            cv: Condvar::new(),
        }
    }

    pub fn send(&self, value: T) {
        let mut guard = self.slot.lock().unwrap_or_else(|e| e.into_inner());
        *guard = Some(value);
        self.cv.notify_one();
    }

    pub fn recv(&self) -> T {
        let mut guard = self.slot.lock().unwrap_or_else(|e| e.into_inner());
        loop {
            if let Some(value) = guard.take() {
                return value;
            }
            guard = self.cv.wait(guard).unwrap_or_else(|e| e.into_inner());
        }
    }
}

impl<T> Default for RequestSlot<T> {
    fn default() -> Self {
        Self::new()
    }
}

const CACHE_CAPACITY: usize = 10;
/// Length of an on-demand window decoded when scrubbing past the loaded region
/// of a long file. Matches the initial preview window for a consistent feel.
const WINDOW: Duration = Duration::from_secs(120);

/// What the decode worker should produce.
enum DecodeRequest {
    /// From-the-start preview (or the whole file, if short).
    Full(PathBuf),
    /// A bounded window starting `start` into the source (scrub target).
    Window {
        path: PathBuf,
        start: Duration,
    },
    Shutdown,
}

impl DecodeRequest {
    fn path(&self) -> &Path {
        match self {
            DecodeRequest::Full(p) => p,
            DecodeRequest::Window { path, .. } => path,
            DecodeRequest::Shutdown => unreachable!("shutdown has no path"),
        }
    }
    fn window(&self) -> Option<Duration> {
        match self {
            DecodeRequest::Full(_) => None,
            DecodeRequest::Window { start, .. } => Some(*start),
            DecodeRequest::Shutdown => None,
        }
    }
}

/// A decode we're awaiting: its request id (to drop results superseded by a
/// later request) and the file, for `status()`'s Loading state.
struct PendingReq {
    id: u64,
    file: PathBuf,
}

pub type WakeCallback = Arc<dyn Fn() + Send + Sync + 'static>;

pub struct PlaybackEngine {
    shared: Arc<SharedState>,
    stream: Option<cpal::Stream>,
    device_sample_rate: u32,
    device_channels: u16,
    current_file: Option<PathBuf>,
    current_peaks: Option<WaveformPeaks>,
    /// Full-source waveform (path it belongs to + peaks), computed in the
    /// background for long files. Preferred over `current_peaks` when it's for
    /// the current file; lets the waveform show the whole source, not just the
    /// loaded window.
    current_full_peaks: Option<(PathBuf, WaveformPeaks)>,
    current_info: Option<TrackInfo>,
    /// Where the loaded buffer starts in the source (0 unless a window was
    /// decoded on demand).
    current_window_start: Duration,
    active_buffer: Option<Box<PublishedAudio>>,
    retired_buffer: Option<Box<PublishedAudio>>,
    pending_buffer: Option<Arc<PreparedAudio>>,
    next_buffer_generation: u64,
    /// The decode we're awaiting, if any.
    pending: Option<PendingReq>,
    paused: bool,
    /// Where the sound asked for is to start, until it does.
    start_at: Duration,
    /// Stop after the sound rather than at the end of the file.
    skip_silence: bool,
    /// The part of the current file to play and repeat, in seconds. It is what
    /// the person chose, so it goes before what was detected.
    selection: Option<(f64, f64)>,
    next_request_id: u64,
    cache: LruCache<PathBuf, Arc<PreparedAudio>>,
    decode_request: Arc<RequestSlot<(u64, DecodeRequest)>>,
    decode_target: Arc<DecodeTarget>,
    decode_result_rx: Option<mpsc::Receiver<(u64, Result<PreparedAudio, PlaybackError>)>>,
    decode_thread: Option<std::thread::JoinHandle<()>>,
    /// Control-side guard for the current stream-failure episode. A successful
    /// rebuild starts a healthy stream and clears it; a failed rebuild leaves
    /// it set until the next explicit `play()` retry.
    recovery_attempted: bool,
    pending_stream_error: Option<PlaybackError>,
    decode_wake: Arc<Mutex<Option<WakeCallback>>>,
}

impl PlaybackEngine {
    pub fn new() -> Result<Self, PlaybackError> {
        let host = cpal::default_host();
        let device = host
            .default_output_device()
            .ok_or_else(|| PlaybackError::DeviceError("no output device found".into()))?;

        let supported_config = device
            .default_output_config()
            .map_err(|e| PlaybackError::DeviceError(e.to_string()))?;

        if supported_config.sample_format() != SampleFormat::F32 {
            return Err(PlaybackError::UnsupportedFormat);
        }

        let sample_rate = supported_config.sample_rate();
        let channels = supported_config.channels();

        let config: StreamConfig = supported_config.into();

        let shared = Arc::new(SharedState::new());
        let stream = build_stream(&device, &config, &shared)?;

        // One persistent decode worker for the engine's lifetime, instead of a
        // thread per play() call. Rapid navigation (holding W/S) now coalesces
        // into a single in-flight decode via RequestSlot rather than spawning
        // and fully decoding a thread per keypress.
        let decode_request = Arc::new(RequestSlot::<(u64, DecodeRequest)>::new());
        let decode_target = Arc::new(DecodeTarget {
            sample_rate: AtomicU32::new(sample_rate),
            channels: AtomicUsize::new(channels as usize),
        });
        let (result_tx, result_rx) = mpsc::sync_channel(1);
        let decode_thread;
        let decode_wake: Arc<Mutex<Option<WakeCallback>>> = Arc::new(Mutex::new(None));
        {
            let decode_wake = decode_wake.clone();
            let decode_request = Arc::clone(&decode_request);
            let decode_target = Arc::clone(&decode_target);
            decode_thread = std::thread::spawn(move || loop {
                let (id, req) = decode_request.recv();
                if matches!(&req, DecodeRequest::Shutdown) {
                    break;
                }
                let target_channels = decode_target.channels.load(Ordering::Acquire);
                let target_rate = decode_target.sample_rate.load(Ordering::Acquire);
                let result =
                    decode_and_prepare(req.path(), target_channels, target_rate, req.window());
                // This bounded send may wait for control-side `poll()`, never
                // the CPAL callback. `Drop` disconnects the receiver before
                // joining, which wakes this send during shutdown.
                if result_tx.send((id, result)).is_err() {
                    break;
                }
                let wake = decode_wake
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .clone();
                if let Some(wake) = wake {
                    wake();
                }
            });
        }

        Ok(PlaybackEngine {
            shared,
            stream: Some(stream),
            device_sample_rate: sample_rate,
            device_channels: channels,
            current_file: None,
            current_peaks: None,
            current_full_peaks: None,
            current_info: None,
            current_window_start: Duration::ZERO,
            active_buffer: None,
            retired_buffer: None,
            pending_buffer: None,
            next_buffer_generation: 0,
            pending: None,
            paused: false,
            start_at: Duration::ZERO,
            skip_silence: false,
            selection: None,
            next_request_id: 0,
            cache: LruCache::new(NonZeroUsize::new(CACHE_CAPACITY).unwrap()),
            decode_request,
            decode_target,
            decode_result_rx: Some(result_rx),
            decode_thread: Some(decode_thread),
            recovery_attempted: false,
            pending_stream_error: None,
            decode_wake,
        })
    }

    /// Called only by the non-real-time decoder after handing off a result.
    pub fn set_waker(&mut self, wake: WakeCallback) {
        *self.decode_wake.lock().unwrap_or_else(|e| e.into_inner()) = Some(wake);
    }

    fn alloc_id(&mut self) -> u64 {
        let id = self.next_request_id;
        self.next_request_id = self.next_request_id.wrapping_add(1);
        id
    }

    /// Where a new buffer starts: at the point asked for, if it holds that.
    fn start_cursor(&mut self, audio: &PreparedAudio) -> usize {
        let mut start = std::mem::take(&mut self.start_at).as_secs_f64();
        if start == 0.0 {
            start = self.selection.map_or(0.0, |(from, _)| from);
        }
        let within = start - audio.window_start.as_secs_f64();
        let frame = (within.max(0.0) * self.device_sample_rate as f64) as usize;
        if frame < audio.total_frames {
            frame * self.device_channels.max(1) as usize
        } else {
            0
        }
    }

    /// The samples of a buffer to play and repeat, or `(0, 0)` for all.
    fn span(&self, audio: &PreparedAudio) -> (usize, usize) {
        let rate = self.device_sample_rate as f64;
        let length = audio.total_frames as f64 / rate;
        let offset = audio.window_start.as_secs_f64();
        let (from, to) = match (self.selection, audio.info.sound) {
            (Some((from, to)), _) => (from - offset, to - offset),
            (None, Some((from, to))) if self.skip_silence => (from - SOUND_LEAD, to + SOUND_MARGIN),
            _ => return (0, 0),
        };
        // A selection that is not all in this window cannot be repeated from it.
        if self.selection.is_some() && (from < 0.0 || to > length + 1.0 / rate) {
            return (0, 0);
        }
        let channels = self.device_channels.max(1) as usize;
        let sample =
            |seconds: f64| ((seconds.max(0.0) * rate) as usize).min(audio.total_frames) * channels;
        let (from, to) = (sample(from), sample(to));
        if from < to {
            (from, to)
        } else {
            (0, 0)
        }
    }

    fn update_span(&self) {
        if let Some(active) = self.active_buffer.as_ref() {
            let (start, end) = self.span(&active.audio);
            active.span_start.store(start, Ordering::Relaxed);
            active.span_end.store(end, Ordering::Relaxed);
        }
    }

    /// Whether playback stops shortly after the sound does, and repeats from
    /// where it starts, instead of going on to the end of the file.
    pub fn set_skip_silence(&mut self, skip: bool) {
        self.skip_silence = skip;
        self.update_span();
    }

    /// Play and repeat only this part of the current file, in seconds.
    pub fn set_selection(&mut self, selection: Option<(f64, f64)>) {
        self.selection = selection;
        self.update_span();
    }

    fn publish_now(&mut self, audio: Arc<PreparedAudio>) {
        self.next_buffer_generation = self.next_buffer_generation.wrapping_add(1);
        let (span_start, span_end) = self.span(&audio);
        let published = Box::new(PublishedAudio {
            span_start: AtomicUsize::new(span_start),
            span_end: AtomicUsize::new(span_end),
            generation: self.next_buffer_generation,
            audio: Arc::clone(&audio),
            cursor: AtomicUsize::new(self.start_cursor(&audio)),
            playing: AtomicBool::new(!self.paused),
            stamp: Stamp::default(),
        });
        let old = self.active_buffer.replace(published);
        let new_ptr = self
            .active_buffer
            .as_ref()
            .map_or(std::ptr::null_mut(), |buffer| {
                (&**buffer) as *const PublishedAudio as *mut PublishedAudio
            });

        // The new Box is already owned by `active_buffer` before publication.
        // The old Box stays alive in this stack variable until it is either
        // retired or dropped after the callback-user count proves safety.
        self.shared.published.store(new_ptr, Ordering::Release);

        if let Some(old) = old {
            if self.shared.callback_users.load(Ordering::SeqCst) == 0 {
                drop(old);
            } else {
                debug_assert!(self.retired_buffer.is_none());
                self.retired_buffer = Some(old);
            }
        }

        self.current_file = Some(audio.file.clone());
        self.current_peaks = Some(audio.peaks.clone());
        self.current_info = Some(audio.info.clone());
        self.current_window_start = audio.window_start;
    }

    /// Drop a superseded published buffer only after every callback that could
    /// have loaded its pointer has finished. A callback increments the count
    /// before loading the pointer; a callback starting after the publication
    /// sees the new pointer, so a zero count is the retirement acknowledgement.
    fn advance_handoff(&mut self) {
        if self.retired_buffer.is_some() {
            if self.shared.callback_users.load(Ordering::SeqCst) != 0 {
                return;
            }
            self.retired_buffer.take();
        }

        if let Some(audio) = self.pending_buffer.take() {
            self.publish_now(audio);
        }
    }

    fn commit(&mut self, audio: &Arc<PreparedAudio>) {
        self.pending_buffer = Some(Arc::clone(audio));
        self.advance_handoff();
    }

    fn stop_stream_and_clear_handoff(&mut self) {
        self.set_active_playing(false);
        drop(self.stream.take());
        while self.shared.callback_users.load(Ordering::SeqCst) != 0 {
            std::thread::yield_now();
        }

        // No future callback can run after the stream is dropped and all
        // in-flight callbacks have acknowledged. The control side may now
        // clear the published pointer and destroy every owned buffer.
        self.shared
            .published
            .store(std::ptr::null_mut(), Ordering::SeqCst);
        self.active_buffer = None;
        self.retired_buffer = None;
        self.pending_buffer = None;
    }

    fn request_full_decode(&mut self, path: PathBuf) {
        let id = self.alloc_id();
        self.pending = Some(PendingReq {
            id,
            file: path.clone(),
        });
        self.decode_request.send((id, DecodeRequest::Full(path)));
    }

    fn set_active_playing(&self, playing: bool) {
        if let Some(active) = self.active_buffer.as_ref() {
            active.playing.store(playing, Ordering::SeqCst);
        }
    }

    fn restart_stream(&mut self) -> Result<(), PlaybackError> {
        let current_file = self.current_file.clone();
        self.stop_stream_and_clear_handoff();

        let host = cpal::default_host();
        let device = host
            .default_output_device()
            .ok_or_else(|| PlaybackError::DeviceError("no output device found".into()))?;
        let supported_config = device
            .default_output_config()
            .map_err(|e| PlaybackError::DeviceError(e.to_string()))?;
        if supported_config.sample_format() != SampleFormat::F32 {
            return Err(PlaybackError::UnsupportedFormat);
        }

        self.device_sample_rate = supported_config.sample_rate();
        self.device_channels = supported_config.channels();
        self.decode_target
            .sample_rate
            .store(self.device_sample_rate, Ordering::Release);
        self.decode_target
            .channels
            .store(self.device_channels as usize, Ordering::Release);
        self.stream = Some(build_stream(
            &device,
            &supported_config.into(),
            &self.shared,
        )?);

        // Prepared samples are normalized to the device format by the decode
        // worker. Re-decode after any stream restart instead of reusing a
        // buffer prepared for a device that may have a different rate/channel
        // layout. Clearing the cache also prevents a stale-format cache hit.
        self.cache.clear();
        self.current_peaks = None;
        self.current_info = None;
        if let Some(path) = current_file {
            self.request_full_decode(path);
        }
        Ok(())
    }

    fn poll_stream_failure(&mut self) -> Option<PlaybackError> {
        if !self.shared.stream_failed.swap(false, Ordering::AcqRel) {
            return None;
        }

        self.set_active_playing(false);
        if self.recovery_attempted {
            return Some(PlaybackError::DeviceError(
                "audio stream failed again; press Play to retry".into(),
            ));
        }

        self.recovery_attempted = true;
        match self.restart_stream() {
            Ok(()) => {
                // The replacement stream is a new healthy failure episode.
                self.recovery_attempted = false;
                None
            }
            Err(error) => {
                self.pending = None;
                Some(error)
            }
        }
    }

    /// Begin loading and playing a file. If the file was recently decoded it
    /// is served from an in-memory cache and playback starts immediately.
    /// Otherwise the request is handed to the persistent decode worker and
    /// this returns immediately. Call [`poll`] each frame to check for
    /// completion and commit the audio buffer.
    pub fn play(&mut self, path: &Path) {
        self.play_from(path, Duration::ZERO);
    }

    /// [`play`](Self::play), starting `start` into the file.
    pub fn play_from(&mut self, path: &Path, start: Duration) {
        self.start_at = start;
        let same = match &self.pending {
            Some(pending) => pending.file == path,
            None => self.current_file.as_deref() == Some(path),
        };
        if !same {
            self.selection = None;
        }
        self.paused = false;
        self.set_active_playing(false);
        self.pending_buffer = None;
        self.recovery_attempted = false;
        self.pending_stream_error = None;

        if self.stream.is_none() {
            if let Err(error) = self.restart_stream() {
                self.pending = None;
                self.pending_stream_error = Some(error);
                return;
            }
        }

        let path_buf = path.to_path_buf();
        // New clip: drop the previous file's full-source waveform.
        self.current_full_peaks = None;

        if let Some(cached) = self.cache.get(&path_buf) {
            let cached = Arc::clone(cached);
            self.pending = None;
            self.commit(&cached);
            return;
        }

        self.current_peaks = None;
        self.current_info = None;

        // If a decode is already in flight, this replaces the queued request —
        // RequestSlot coalesces to the latest — so rapid navigation collapses
        // into a single decode instead of spawning a thread per keypress.
        self.request_full_decode(path_buf);
    }

    pub fn poll(&mut self) -> Option<PlaybackError> {
        if let Some(error) = self.poll_stream_failure() {
            return Some(error);
        }

        self.advance_handoff();
        if self.pending.is_none() {
            return self.pending_stream_error.take();
        }

        let result_rx = self
            .decode_result_rx
            .as_ref()
            .expect("decode result receiver lives until PlaybackEngine::drop");
        loop {
            match result_rx.try_recv() {
                Ok((id, result)) => {
                    // A result for a request superseded by a later play()/seek
                    // (or abandoned for a cache hit) — discard and keep draining.
                    if self.pending.as_ref().map(|p| p.id) != Some(id) {
                        continue;
                    }
                    return match result {
                        Ok(audio) => {
                            self.pending = None;
                            let arc = Arc::new(audio);
                            // Previews/windows of long files are large and
                            // re-auditioned rarely; keep them out of the cache
                            // so it stays full of small one-shots.
                            if !arc.info.truncated {
                                self.cache.put(arc.file.clone(), Arc::clone(&arc));
                            }
                            self.commit(&arc);
                            None
                        }
                        Err(e) => {
                            self.pending = None;
                            Some(e)
                        }
                    };
                }
                Err(mpsc::TryRecvError::Empty) => return None,
                Err(mpsc::TryRecvError::Disconnected) => {
                    self.pending = None;
                    return Some(PlaybackError::DecodeError(
                        "decode worker terminated unexpectedly".into(),
                    ));
                }
            }
        }
    }

    pub fn stop(&mut self) {
        self.paused = false;
        self.set_active_playing(false);
        self.pending = None;
        self.pending_buffer = None;
        if let Some(active) = self.active_buffer.as_ref() {
            active.cursor.store(0, Ordering::SeqCst);
        }
        // Keep current_file / current_info and the decoded buffer for the
        // waveform, but Stop always returns the playhead to the beginning.
    }

    pub fn pause(&mut self) {
        self.paused = true;
        self.set_active_playing(false);
    }

    pub fn resume(&mut self) {
        self.paused = false;
        // A pending decode belongs to the newly selected file. Do not restart
        // the old buffer while it completes; publish_now will start the new one.
        if self.pending.is_none() {
            self.set_active_playing(true);
        }
    }

    pub fn status(&self) -> PlaybackStatus {
        if let Some(p) = &self.pending {
            return PlaybackStatus::Loading {
                file: p.file.clone(),
            };
        }
        // Decoded, and waiting for the callback to let go of the last sound.
        // `poll` publishes it, so this must not look like nothing to do.
        if let Some(audio) = &self.pending_buffer {
            return PlaybackStatus::Loading {
                file: audio.file.clone(),
            };
        }

        match &self.current_file {
            Some(file) => {
                let playing = self
                    .active_buffer
                    .as_ref()
                    .is_some_and(|buffer| buffer.playing.load(Ordering::Relaxed));
                if !playing && !self.paused {
                    return PlaybackStatus::Idle;
                }
                let position = self.current_position();
                let duration = self
                    .current_info
                    .as_ref()
                    .map(|i| i.source_duration)
                    .unwrap_or_else(|| {
                        Duration::from_secs_f64(
                            self.loaded_total_frames() as f64 / self.device_sample_rate as f64,
                        )
                    });

                if self.paused {
                    PlaybackStatus::Paused {
                        file: file.clone(),
                        position,
                        duration,
                    }
                } else if playing {
                    PlaybackStatus::Playing {
                        file: file.clone(),
                        position,
                        duration,
                    }
                } else {
                    PlaybackStatus::Idle
                }
            }
            None => PlaybackStatus::Idle,
        }
    }

    /// While a sound plays: what is heard, when, and how it goes on.
    pub fn play_clock(&self) -> Option<PlayClock> {
        let active = self.active_buffer.as_ref()?;
        if self.pending.is_some()
            || self.pending_buffer.is_some()
            || !active.playing.load(Ordering::Acquire)
        {
            return None;
        }
        let cursor = active.cursor.load(Ordering::Relaxed);
        let (from, heard_at) = active
            .stamp
            .read(cursor)
            .unwrap_or_else(|| (cursor, clock_ns()));
        let samples = active.audio.samples.len();
        let (start, end) = (
            active.span_start.load(Ordering::Relaxed),
            active.span_end.load(Ordering::Relaxed),
        );
        // As the callback has it.
        let spanned = start < end && end <= samples;
        let whole = active.audio.window_start.is_zero() && !active.audio.info.truncated;
        let stop = if spanned && from < end { end } else { samples };
        let loops = (whole || stop < samples) && self.shared.looping.load(Ordering::Relaxed);
        let seconds = |sample: usize| {
            let frame = sample / self.device_channels.max(1) as usize;
            self.current_window_start.as_secs_f64()
                + frame as f64 / self.device_sample_rate.max(1) as f64
        };
        Some(PlayClock {
            position: seconds(from),
            heard_at,
            first: if spanned && loops {
                seconds(start)
            } else {
                seconds(0)
            },
            last: seconds(stop),
            loops,
        })
    }

    fn current_position(&self) -> Duration {
        let cursor = self
            .active_buffer
            .as_ref()
            .map(|buffer| buffer.cursor.load(Ordering::Relaxed))
            .unwrap_or(0);
        let channels = self.device_channels.max(1) as usize;
        let frame = cursor / channels;
        let within = frame as f64 / self.device_sample_rate.max(1) as f64;
        self.current_window_start + Duration::from_secs_f64(within)
    }

    pub fn current_file(&self) -> Option<&Path> {
        self.current_file.as_deref()
    }

    /// True when the full-source waveform for the current file is available and
    /// shown (so the waveform axis spans the whole source, not just a window).
    fn showing_full(&self) -> bool {
        matches!(
            (&self.current_full_peaks, &self.current_file),
            (Some((p, _)), Some(f)) if p == f
        )
    }

    pub fn waveform_peaks(&self) -> Option<&WaveformPeaks> {
        if let (Some((p, peaks)), Some(f)) = (&self.current_full_peaks, &self.current_file) {
            if p == f {
                return Some(peaks);
            }
        }
        self.current_peaks.as_ref()
    }

    /// The `(start, duration)` region of the SOURCE, in seconds, that the
    /// waveform returned by [`waveform_peaks`] represents. The UI maps the
    /// playhead and scrub clicks against this. `None` when nothing is loaded.
    pub fn waveform_axis(&self) -> Option<(f64, f64)> {
        let info = self.current_info.as_ref()?;
        if self.showing_full() {
            Some((0.0, info.source_duration.as_secs_f64().max(1e-9)))
        } else {
            let total = self.loaded_total_frames();
            if total == 0 {
                return None;
            }
            let loaded = (total as f64 / self.device_sample_rate as f64).max(1e-9);
            Some((self.current_window_start.as_secs_f64(), loaded))
        }
    }

    pub fn current_info(&self) -> Option<&TrackInfo> {
        self.current_info.as_ref()
    }

    fn loaded_total_frames(&self) -> usize {
        self.active_buffer
            .as_ref()
            .map(|buffer| buffer.audio.total_frames)
            .unwrap_or(0)
    }

    /// Attach a full-source waveform for `path`, if it's still the current file
    /// (a scan that finished after the user moved on is dropped).
    pub fn set_full_peaks(&mut self, path: &Path, peaks: WaveformPeaks) {
        if self.current_file.as_deref() == Some(path) {
            self.current_full_peaks = Some((path.to_path_buf(), peaks));
        }
    }

    /// Seek to `target` seconds into the SOURCE, preserving transport state. If the
    /// loaded buffer already covers `target`, this just moves the cursor
    /// (instant). Otherwise it requests an on-demand window decode at `target`
    /// (scrubbing a long file past its loaded region). The replacement window
    /// commits via [`poll`] and remains paused if the user was inspecting it.
    ///
    /// `&mut self` because the out-of-window case enqueues a decode. The
    /// in-window fast path is atomics only; its cursor store is published by
    /// the `Release` store of that buffer's playing flag, which the callback
    /// loads with `Acquire`, so a seek never reads a stale position.
    pub fn seek_to(&mut self, target: Duration) {
        let total = self.loaded_total_frames();
        if total == 0 {
            return;
        }
        self.start_at = Duration::ZERO;
        let rate = self.device_sample_rate as f64;
        let playing = !self.paused
            && (self.pending.is_some()
                || self
                    .active_buffer
                    .as_ref()
                    .is_some_and(|buffer| buffer.playing.load(Ordering::Acquire)));
        self.paused = !playing;
        let target = self
            .current_info
            .as_ref()
            .map(|info| {
                target.min(
                    info.source_duration
                        .saturating_sub(Duration::from_secs_f64(1.0 / rate)),
                )
            })
            .unwrap_or(target);
        let loaded = total as f64 / rate;
        let ws = self.current_window_start.as_secs_f64();
        let t = target.as_secs_f64();

        if t >= ws && t < ws + loaded {
            // A scrub back into the prepared window supersedes an outstanding
            // out-of-window decode, just as a newer decode request does.
            self.pending = None;
            self.pending_buffer = None;
            let within = t - ws;
            let frame = ((within * rate) as usize).min(total - 1);
            let channels = self.device_channels.max(1) as usize;
            if let Some(active) = self.active_buffer.as_ref() {
                active.cursor.store(frame * channels, Ordering::SeqCst);
                active.playing.store(playing, Ordering::Release);
            }
            return;
        }

        let Some(file) = self.current_file.clone() else {
            return;
        };
        self.set_active_playing(false);
        self.pending_buffer = None;
        let id = self.alloc_id();
        self.pending = Some(PendingReq {
            id,
            file: file.clone(),
        });
        self.decode_request.send((
            id,
            DecodeRequest::Window {
                path: file,
                start: target,
            },
        ));
    }

    /// Whether a sound that is loaded whole starts again when it ends.
    pub fn set_looping(&self, looping: bool) {
        self.shared.looping.store(looping, Ordering::Relaxed);
    }

    pub fn set_volume(&self, v: f32) {
        self.shared
            .volume
            .store(v.clamp(0.0, 1.0).to_bits(), Ordering::Relaxed);
    }

    pub fn volume(&self) -> f32 {
        f32::from_bits(self.shared.volume.load(Ordering::Relaxed))
    }
}

impl Drop for PlaybackEngine {
    fn drop(&mut self) {
        self.stop_stream_and_clear_handoff();
        // Disconnect a possibly-full result mailbox before joining the worker;
        // a worker blocked in its bounded send then exits instead of deadlocking
        // shutdown.
        self.decode_result_rx.take();
        self.decode_request
            .send((u64::MAX, DecodeRequest::Shutdown));
        if let Some(thread) = self.decode_thread.take() {
            let _ = thread.join();
        }
    }
}

fn decode_and_prepare(
    path: &Path,
    target_channels: usize,
    target_rate: u32,
    window: Option<Duration>,
) -> Result<PreparedAudio, PlaybackError> {
    let decoded = match window {
        None => decode::decode_file(path)?,
        Some(start) => decode::decode_window(path, start, WINDOW)?,
    };

    let waveform_peaks = peaks::compute_peaks(
        &decoded.interleaved,
        decoded.channels as usize,
        peaks::DEFAULT_NUM_BUCKETS,
    );

    let samples = adapt_channels(
        &decoded.interleaved,
        decoded.channels as usize,
        target_channels,
    );

    let samples = if decoded.sample_rate != target_rate {
        resample::resample(&samples, target_channels, decoded.sample_rate, target_rate)?
    } else {
        samples
    };

    let total_frames = samples.len() / target_channels;

    let info = TrackInfo {
        source_sample_rate: decoded.sample_rate,
        source_duration: decoded.source_duration,
        truncated: decoded.truncated,
        metadata: decoded.metadata,
        sound: if decoded.truncated {
            None
        } else {
            sounding(
                &decoded.interleaved,
                decoded.channels as usize,
                decoded.sample_rate,
            )
        },
    };

    Ok(PreparedAudio {
        samples,
        total_frames,
        file: path.to_path_buf(),
        peaks: waveform_peaks,
        info,
        window_start: decoded.window_start,
        device_rate: target_rate,
    })
}

fn audio_callback(data: &mut [f32], shared: &SharedState, heard_at: i64) {
    // This counter is the callback's lifetime acknowledgement. It is updated
    // before the pointer load and after the last sample read, so control-side
    // retirement can never destroy a buffer that this invocation can touch.
    shared.callback_users.fetch_add(1, Ordering::SeqCst);

    let ptr = shared.published.load(Ordering::Acquire);
    if ptr.is_null() {
        data.fill(0.0);
        shared.callback_users.fetch_sub(1, Ordering::SeqCst);
        return;
    }

    // SAFETY: `PlaybackEngine` publishes only heap-stable `PublishedAudio`
    // pointers and retains their owning Box until `callback_users` reaches
    // zero after this invocation. The callback never clones/drops the Arc.
    let published = unsafe { &*ptr };
    if !published.playing.load(Ordering::Acquire) {
        data.fill(0.0);
        shared.callback_users.fetch_sub(1, Ordering::SeqCst);
        return;
    }
    let audio = &published.audio;
    let samples = &audio.samples;
    let cursor = published.cursor.load(Ordering::Relaxed);
    let volume = f32::from_bits(shared.volume.load(Ordering::Relaxed));

    // The span ends playback only for a playhead before its end: someone who
    // seeks past it wants to hear what is there.
    let (from, to) = (
        published.span_start.load(Ordering::Relaxed),
        published.span_end.load(Ordering::Relaxed),
    );
    let spanned = from < to && to <= samples.len();
    let stop = if spanned && cursor < to {
        to
    } else {
        samples.len()
    };
    let to_copy = stop.saturating_sub(cursor).min(data.len());
    let channels = (samples.len() / audio.total_frames.max(1)).max(1);
    let rate = audio.device_rate;
    let fade = ((EDGE_FADE * rate as f64) as usize).max(1) * channels;
    let level = |at: usize, first: usize, last: usize| {
        let mut gain = volume;
        if last < samples.len() && last - at < fade {
            gain *= (last - at) as f32 / fade as f32;
        }
        if first > 0 && at >= first && at - first < fade {
            gain *= (at - first) as f32 / fade as f32;
        }
        gain
    };

    for (at, dst) in (cursor..).zip(&mut data[..to_copy]) {
        *dst = samples[at] * level(at, 0, stop);
    }

    let mut end = cursor + to_copy;
    if to_copy < data.len() {
        let whole = audio.window_start.is_zero() && !audio.info.truncated && !samples.is_empty();
        if (whole || stop < samples.len()) && shared.looping.load(Ordering::Relaxed) {
            let (first, last) = if spanned {
                (from, to)
            } else {
                (0, samples.len())
            };
            for (at, dst) in (first..last).cycle().zip(&mut data[to_copy..]) {
                *dst = samples[at] * level(at, first, last);
            }
            end = first + (data.len() - to_copy) % (last - first);
        } else {
            data[to_copy..].fill(0.0);
            published.playing.store(false, Ordering::Relaxed);
        }
    }

    published.cursor.store(end, Ordering::Relaxed);
    published.stamp.write(cursor, end, heard_at);
    shared
        .acknowledged_generation
        .store(published.generation, Ordering::Release);
    shared.callback_users.fetch_sub(1, Ordering::SeqCst);
}

fn adapt_channels(samples: &[f32], from: usize, to: usize) -> Vec<f32> {
    if from == to || from == 0 || to == 0 {
        return samples.to_vec();
    }

    let num_frames = samples.len() / from;
    let mut out = Vec::with_capacity(num_frames * to);
    let inv_from = 1.0 / from as f32;

    for frame in 0..num_frames {
        let base = frame * from;
        if from > to {
            // Downmix: sum all source channels to mono, then write to every
            // output channel. (L+R)/2 for stereo→mono; correct for all counts.
            let mono: f32 = (0..from).map(|ch| samples[base + ch]).sum::<f32>() * inv_from;
            for _ in 0..to {
                out.push(mono);
            }
        } else {
            // Upmix: copy available channels, replicate last one for the rest.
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
    use std::cell::Cell;
    use std::sync::Arc;
    use std::time::Duration;

    struct CallbackProbeAllocator;

    #[derive(Clone, Copy, Default)]
    struct ProbeCounts {
        allocations: usize,
        deallocations: usize,
        reallocations: usize,
    }

    thread_local! {
        static CALLBACK_PROBE: Cell<Option<ProbeCounts>> = const { Cell::new(None) };
    }

    #[global_allocator]
    static TEST_ALLOCATOR: CallbackProbeAllocator = CallbackProbeAllocator;

    unsafe impl std::alloc::GlobalAlloc for CallbackProbeAllocator {
        unsafe fn alloc(&self, layout: std::alloc::Layout) -> *mut u8 {
            let ptr = unsafe { std::alloc::System.alloc(layout) };
            CALLBACK_PROBE.with(|probe| {
                if let Some(mut counts) = probe.get() {
                    counts.allocations += 1;
                    probe.set(Some(counts));
                }
            });
            ptr
        }

        unsafe fn dealloc(&self, ptr: *mut u8, layout: std::alloc::Layout) {
            unsafe { std::alloc::System.dealloc(ptr, layout) };
            CALLBACK_PROBE.with(|probe| {
                if let Some(mut counts) = probe.get() {
                    counts.deallocations += 1;
                    probe.set(Some(counts));
                }
            });
        }

        unsafe fn realloc(
            &self,
            ptr: *mut u8,
            layout: std::alloc::Layout,
            new_size: usize,
        ) -> *mut u8 {
            let ptr = unsafe { std::alloc::System.realloc(ptr, layout, new_size) };
            CALLBACK_PROBE.with(|probe| {
                if let Some(mut counts) = probe.get() {
                    counts.reallocations += 1;
                    probe.set(Some(counts));
                }
            });
            ptr
        }
    }

    fn probe_callback_allocations(f: impl FnOnce()) -> ProbeCounts {
        CALLBACK_PROBE.with(|probe| probe.set(Some(ProbeCounts::default())));
        f();
        CALLBACK_PROBE.with(|probe| probe.take().unwrap_or_default())
    }

    fn prepared(samples: &[f32], file: &str) -> Arc<PreparedAudio> {
        Arc::new(PreparedAudio {
            samples: samples.to_vec(),
            total_frames: samples.len(),
            file: PathBuf::from(file),
            peaks: WaveformPeaks {
                peaks: Vec::new(),
                num_buckets: 0,
            },
            info: TrackInfo {
                metadata: AudioMetadata::default(),
                source_sample_rate: 48_000,
                source_duration: Duration::from_secs(1),
                truncated: false,
                sound: None,
            },
            window_start: Duration::ZERO,
            device_rate: 48_000,
        })
    }

    fn handoff_test_engine(shared: Arc<SharedState>) -> PlaybackEngine {
        let (_result_tx, result_rx) = mpsc::sync_channel(1);
        PlaybackEngine {
            shared,
            stream: None,
            device_sample_rate: 48_000,
            device_channels: 1,
            current_file: None,
            current_peaks: None,
            current_full_peaks: None,
            current_info: None,
            current_window_start: Duration::ZERO,
            active_buffer: None,
            retired_buffer: None,
            pending_buffer: None,
            next_buffer_generation: 0,
            pending: None,
            paused: false,
            start_at: Duration::ZERO,
            skip_silence: false,
            selection: None,
            next_request_id: 0,
            cache: LruCache::new(NonZeroUsize::new(CACHE_CAPACITY).unwrap()),
            decode_request: Arc::new(RequestSlot::new()),
            decode_target: Arc::new(DecodeTarget {
                sample_rate: AtomicU32::new(48_000),
                channels: AtomicUsize::new(1),
            }),
            decode_result_rx: Some(result_rx),
            decode_thread: None,
            recovery_attempted: false,
            pending_stream_error: None,
            decode_wake: Arc::new(Mutex::new(None)),
        }
    }

    fn published(samples: &[f32], generation: u64) -> Box<PublishedAudio> {
        Box::new(PublishedAudio {
            generation,
            audio: Arc::new(PreparedAudio {
                samples: samples.to_vec(),
                total_frames: samples.len(),
                file: PathBuf::from("test.wav"),
                peaks: WaveformPeaks {
                    peaks: Vec::new(),
                    num_buckets: 0,
                },
                info: TrackInfo {
                    metadata: AudioMetadata::default(),
                    source_sample_rate: 48_000,
                    source_duration: Duration::from_secs(1),
                    truncated: false,
                    sound: None,
                },
                window_start: Duration::ZERO,
                device_rate: 48_000,
            }),
            cursor: AtomicUsize::new(0),
            playing: AtomicBool::new(false),
            span_start: AtomicUsize::new(0),
            span_end: AtomicUsize::new(0),
            stamp: Stamp::default(),
        })
    }

    /// An engine holding a second of sound that ends after `heard` seconds.
    fn holding(heard: f64) -> PlaybackEngine {
        let mut engine = handoff_test_engine(Arc::new(SharedState::new()));
        let mut audio = prepared(&vec![1.0; 48_000], "test.wav");
        Arc::get_mut(&mut audio).unwrap().info.sound = Some((0.1, heard));
        engine.commit(&audio);
        engine
    }

    fn play(engine: &PlaybackEngine, frames: usize) -> Vec<f32> {
        let mut out = vec![9.0; frames];
        audio_callback(&mut out, &engine.shared, 0);
        out
    }

    #[test]
    fn silence_is_skipped_only_when_asked_and_never_at_once() {
        assert!(play(&holding(0.5), 48_000).iter().all(|v| *v == 1.0));
        let mut engine = holding(0.5);
        engine.set_skip_silence(true);
        let out = play(&engine, 48_000);
        // All of the sound, then a margin that ends without a click.
        let end = ((0.5 + SOUND_MARGIN) * 48_000.0) as usize;
        assert!(out[..end - 200].iter().all(|v| *v == 1.0));
        assert!(out[end - 1] < 0.02 && out[end..].iter().all(|v| *v == 0.0));
        assert!(matches!(engine.status(), PlaybackStatus::Idle));
        // Past the boundary there is still something to hear.
        engine.resume();
        engine.seek_to(Duration::from_millis(900));
        engine.resume();
        assert_eq!(play(&engine, 100), vec![1.0; 100]);
    }

    #[test]
    fn a_loop_repeats_the_sound_or_what_was_selected() {
        let mut engine = holding(0.5);
        engine.shared.looping.store(true, Ordering::Relaxed);
        engine.set_skip_silence(true);
        play(&engine, 48_000);
        let at = engine.current_position().as_secs_f64();
        // It ended at 0.65 and went on from 0.08.
        assert!((at - (0.08 + 0.35)).abs() < 1e-3, "{at}");
        engine.set_selection(Some((0.2, 0.3)));
        engine.seek_to(Duration::from_millis(250));
        play(&engine, 4_800);
        let at = engine.current_position().as_secs_f64();
        assert!((at - 0.25).abs() < 1e-3, "{at}");
        // Playing the file again starts where the selection does.
        let audio = Arc::clone(&engine.active_buffer.as_ref().unwrap().audio);
        engine.commit(&audio);
        assert!((engine.current_position().as_secs_f64() - 0.2).abs() < 1e-3);
        engine.set_selection(None);
        engine.set_skip_silence(false);
        assert_eq!(engine.span(&audio), (0, 0));
    }

    #[test]
    fn a_selection_outside_the_window_changes_nothing() {
        let mut engine = holding(0.5);
        engine.set_selection(Some((0.5, 3.0)));
        assert!(play(&engine, 48_000).iter().all(|v| *v == 1.0));
    }

    fn publish_for_test(shared: &SharedState, buffer: &PublishedAudio) {
        let ptr = buffer as *const PublishedAudio as *mut PublishedAudio;
        shared.published.store(ptr, Ordering::Release);
        buffer.playing.store(true, Ordering::Release);
    }

    #[test]
    fn pause_resume_preserves_position_and_stop_resets_it() {
        let shared = Arc::new(SharedState::new());
        let mut engine = handoff_test_engine(shared);
        let buffer = published(&vec![0.0; 48_000], 1);
        buffer.cursor.store(24_000, Ordering::SeqCst);
        buffer.playing.store(true, Ordering::Release);
        engine.current_file = Some(buffer.audio.file.clone());
        engine.current_info = Some(buffer.audio.info.clone());
        engine.active_buffer = Some(buffer);

        assert!(matches!(
            engine.status(),
            PlaybackStatus::Playing { position, .. } if position == Duration::from_millis(500)
        ));
        engine.pause();
        assert!(matches!(
            engine.status(),
            PlaybackStatus::Paused { position, .. } if position == Duration::from_millis(500)
        ));

        engine.resume();
        assert!(matches!(
            engine.status(),
            PlaybackStatus::Playing { position, .. } if position == Duration::from_millis(500)
        ));

        engine.stop();
        assert_eq!(
            engine
                .active_buffer
                .as_ref()
                .unwrap()
                .cursor
                .load(Ordering::SeqCst),
            0
        );
        assert!(matches!(engine.status(), PlaybackStatus::Idle));
    }

    #[test]
    fn a_sound_waiting_for_the_callback_is_loading_not_idle() {
        let shared = Arc::new(SharedState::new());
        let mut engine = handoff_test_engine(Arc::clone(&shared));
        // A callback still holds the sound before the last one.
        shared.callback_users.store(1, Ordering::SeqCst);
        engine.retired_buffer = Some(published(&[0.0; 8], 1));
        let next = Arc::clone(&published(&[0.0; 8], 2).audio);
        engine.commit(&next);
        assert!(matches!(engine.status(), PlaybackStatus::Loading { .. }));
        shared.callback_users.store(0, Ordering::SeqCst);
        assert!(engine.poll().is_none());
        assert!(matches!(engine.status(), PlaybackStatus::Playing { .. }));
    }

    #[test]
    fn seeking_preserves_pause_and_supersedes_pending_window() {
        let mut engine = handoff_test_engine(Arc::new(SharedState::new()));
        let buffer = published(&vec![0.0; 48_000], 1);
        engine.current_file = Some(buffer.audio.file.clone());
        engine.current_info = Some(buffer.audio.info.clone());
        engine.current_info.as_mut().unwrap().source_duration = Duration::from_secs(10);
        engine.active_buffer = Some(buffer);
        engine.pause();
        engine.seek_to(Duration::from_millis(750));
        assert!(
            matches!(engine.status(), PlaybackStatus::Paused { position, .. }
            if position == Duration::from_millis(750))
        );
        engine.seek_to(Duration::from_secs(5));
        assert!(engine.pending.is_some());
        assert!(engine.paused);
        // A newer seek inside the old window cancels the slow decode.
        engine.seek_to(Duration::from_millis(250));
        assert!(engine.pending.is_none());
        assert!(
            matches!(engine.status(), PlaybackStatus::Paused { position, .. }
            if position == Duration::from_millis(250))
        );
        engine.seek_to(Duration::from_secs(5));
        let mut replacement = (*engine.active_buffer.as_ref().unwrap().audio).clone();
        replacement.window_start = Duration::from_secs(5);
        replacement.info.source_duration = Duration::from_secs(10);
        engine.pending = None;
        engine.publish_now(Arc::new(replacement));
        assert!(
            matches!(engine.status(), PlaybackStatus::Paused { position, .. }
            if position == Duration::from_secs(5))
        );
        engine.resume();
        engine.seek_to(Duration::from_millis(5500));
        assert!(
            matches!(engine.status(), PlaybackStatus::Playing { position, .. }
            if position == Duration::from_millis(5500))
        );
    }

    #[test]
    fn request_slot_coalesces_to_latest() {
        // Several sends before anyone reads: only the last one should surface.
        let slot = RequestSlot::new();
        for value in 0..100 {
            slot.send(value);
        }
        assert_eq!(slot.recv(), 99);
    }

    #[test]
    fn request_slot_recv_blocks_until_send() {
        let slot = Arc::new(RequestSlot::new());
        let reader = Arc::clone(&slot);
        let handle = std::thread::spawn(move || reader.recv());
        std::thread::sleep(Duration::from_millis(20));
        slot.send(42);
        assert_eq!(handle.join().unwrap(), 42);
    }

    #[test]
    fn callback_reads_immutable_buffer_applies_volume_and_acknowledges() {
        let shared = SharedState::new();
        let buffer = published(&[0.25, -0.5, 1.0], 7);
        publish_for_test(&shared, &buffer);
        shared.volume.store(0.5f32.to_bits(), Ordering::Relaxed);

        let mut output = [0.0; 3];
        audio_callback(&mut output, &shared, 0);

        assert_eq!(output, [0.125, -0.25, 0.5]);
        assert_eq!(shared.callback_users.load(Ordering::SeqCst), 0);
        assert_eq!(shared.acknowledged_generation.load(Ordering::Acquire), 7);
        assert!(buffer.playing.load(Ordering::Relaxed));
    }

    #[test]
    fn callback_does_not_allocate_or_drop_reference_counted_data() {
        let shared = SharedState::new();
        let buffer = published(&[0.25, -0.5, 1.0], 7);
        publish_for_test(&shared, &buffer);

        let mut output = [0.0; 3];
        let counts = probe_callback_allocations(|| audio_callback(&mut output, &shared, 0));

        assert_eq!(counts.allocations, 0);
        assert_eq!(counts.deallocations, 0);
        assert_eq!(counts.reallocations, 0);
    }

    #[test]
    fn decode_failure_does_not_create_a_prepared_buffer() {
        let result = decode_and_prepare(Path::new("missing-preview-file.wav"), 2, 48_000, None);

        assert!(matches!(result, Err(PlaybackError::DecodeError(_))));
    }

    #[test]
    fn resampling_changes_frame_count_for_a_different_device_rate() {
        let source = vec![0.0; 1_024];
        let output = resample::resample(&source, 1, 8_000, 16_000).expect("resample");

        assert_eq!(output.len(), 2_048);
    }

    #[test]
    fn handoff_bounds_active_retired_and_latest_pending() {
        let shared = Arc::new(SharedState::new());
        let mut engine = handoff_test_engine(Arc::clone(&shared));
        let first = prepared(&[1.0], "first.wav");
        let second = prepared(&[2.0], "second.wav");
        let third = prepared(&[3.0], "third.wav");

        engine.publish_now(Arc::clone(&first));
        // Simulate a callback that has loaded `first` while control publishes
        // `second`; control must retain the old owner until that callback ends.
        shared.callback_users.store(1, Ordering::SeqCst);
        engine.commit(&second);
        assert_eq!(
            engine.active_buffer.as_ref().unwrap().audio.file,
            Path::new("second.wav")
        );
        assert!(engine.retired_buffer.is_some());

        // A newer result replaces the one pending behind the retired buffer.
        engine.commit(&third);
        assert_eq!(
            engine.pending_buffer.as_ref().unwrap().file,
            Path::new("third.wav")
        );
        assert!(engine.retired_buffer.is_some());

        shared.callback_users.store(0, Ordering::SeqCst);
        engine.advance_handoff();
        assert_eq!(
            engine.active_buffer.as_ref().unwrap().audio.file,
            Path::new("third.wav")
        );
        assert!(engine.retired_buffer.is_none());
        assert!(engine.pending_buffer.is_none());
    }

    #[test]
    fn stop_during_switch_cancels_pending_audio_without_touching_the_callback() {
        let shared = Arc::new(SharedState::new());
        let mut engine = handoff_test_engine(Arc::clone(&shared));
        let first = prepared(&[1.0], "first.wav");
        let replacement = prepared(&[2.0], "replacement.wav");

        engine.publish_now(first);
        engine.pending = Some(PendingReq {
            id: 12,
            file: PathBuf::from("replacement.wav"),
        });
        engine.pending_buffer = Some(replacement);
        engine.stop();

        assert!(engine.pending.is_none());
        assert!(engine.pending_buffer.is_none());
        assert!(!engine
            .active_buffer
            .as_ref()
            .unwrap()
            .playing
            .load(Ordering::Acquire));
    }

    #[test]
    fn callback_zero_fills_tail_and_stops_on_short_buffer() {
        let shared = SharedState::new();
        let buffer = published(&[1.0, 2.0], 1);
        publish_for_test(&shared, &buffer);

        let mut output = [0.0; 4];
        audio_callback(&mut output, &shared, 0);

        assert_eq!(output, [1.0, 2.0, 0.0, 0.0]);
        assert_eq!(buffer.cursor.load(Ordering::Relaxed), 2);
        assert!(!buffer.playing.load(Ordering::Relaxed));
    }

    #[test]
    fn a_loop_fills_the_buffer_from_the_start_again_and_goes_on() {
        let shared = SharedState::new();
        let buffer = published(&[1.0, 2.0, 3.0], 1);
        publish_for_test(&shared, &buffer);
        shared.looping.store(true, Ordering::Relaxed);
        let mut output = [9.0; 8];
        audio_callback(&mut output, &shared, 0);
        assert_eq!(output, [1.0, 2.0, 3.0, 1.0, 2.0, 3.0, 1.0, 2.0]);
        assert!(buffer.playing.load(Ordering::Relaxed));
        shared.looping.store(false, Ordering::Relaxed);
        audio_callback(&mut output, &shared, 0);
        assert_eq!(output, [3.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0]);
        assert!(!buffer.playing.load(Ordering::Relaxed));
    }

    #[test]
    fn a_sound_starts_where_it_was_asked_to_once() {
        let mut engine = handoff_test_engine(Arc::new(SharedState::new()));
        engine.start_at = Duration::from_millis(500);
        engine.commit(&prepared(&vec![0.0; 48_000], "a.wav"));
        let cursor = |e: &PlaybackEngine| {
            let active = e.active_buffer.as_ref().unwrap();
            active.cursor.load(Ordering::SeqCst)
        };
        assert_eq!(cursor(&engine), 24_000);
        engine.commit(&prepared(&vec![0.0; 48_000], "b.wav"));
        assert_eq!(cursor(&engine), 0);
        // Past its end, it starts at the beginning.
        engine.start_at = Duration::from_secs(5);
        engine.commit(&prepared(&vec![0.0; 48_000], "c.wav"));
        assert_eq!(cursor(&engine), 0);
    }

    #[test]
    fn callback_buffer_replacement_is_observed_by_next_invocation() {
        let shared = SharedState::new();
        let first = published(&[1.0, 1.0], 1);
        let second = published(&[2.0, 2.0], 2);
        publish_for_test(&shared, &first);

        let mut output = [0.0; 2];
        audio_callback(&mut output, &shared, 0);
        assert_eq!(output, [1.0, 1.0]);

        first.cursor.store(0, Ordering::Release);
        publish_for_test(&shared, &second);
        audio_callback(&mut output, &shared, 0);
        assert_eq!(output, [2.0, 2.0]);
        assert_eq!(shared.acknowledged_generation.load(Ordering::Acquire), 2);
    }

    #[test]
    fn channel_adaptation_handles_mono_stereo_and_upmix() {
        assert_eq!(adapt_channels(&[1.0, -1.0, 0.5, 0.5], 2, 1), [0.0, 0.5]);
        assert_eq!(
            adapt_channels(&[1.0, 2.0, 3.0, 4.0], 2, 3),
            [1.0, 2.0, 2.0, 3.0, 4.0, 4.0]
        );
    }

    #[test]
    fn the_clock_is_what_the_callback_noted_until_a_seek() {
        let mut engine = holding(0.5);
        assert_eq!(engine.play_clock().unwrap().position, 0.0);
        let mut out = vec![0.0; 4_800];
        audio_callback(&mut out, &engine.shared, 5);
        audio_callback(&mut out, &engine.shared, 100_000_005);
        let clock = engine.play_clock().unwrap();
        let frames = 4_800 / engine.device_channels as usize;
        assert_eq!(
            (clock.position, clock.heard_at),
            (
                frames as f64 / engine.device_sample_rate as f64,
                100_000_005
            )
        );
        engine.seek_to(Duration::from_millis(300));
        let clock = engine.play_clock().unwrap();
        assert!((clock.position - 0.3).abs() < 0.001 && clock.heard_at != 100_000_005);
        engine.pause();
        assert_eq!(engine.play_clock(), None);
    }

    #[test]
    fn the_clock_ends_and_repeats_where_the_callback_does() {
        let mut engine = holding(0.5);
        let whole = engine.play_clock().unwrap();
        assert!((whole.first, whole.loops) == (0.0, false));
        engine.set_skip_silence(true);
        engine.set_looping(true);
        let part = engine.play_clock().unwrap();
        assert!(part.loops && part.first > 0.0 && part.last < whole.last);
    }
}
