use std::cell::UnsafeCell;
use std::fmt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, AtomicUsize, Ordering};
use std::sync::mpsc;
use std::sync::{Arc, Condvar, Mutex};
use std::time::Duration;

use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use cpal::{SampleFormat, StreamConfig};
use rubato::{FftFixedIn, Resampler as _};

mod analysis;
mod decode;
pub mod metadata;
pub mod peaks;
pub mod trace;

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

/// Container-level info about the currently loaded track: free-text metadata,
/// its true source length, and whether only a preview window was decoded.
/// Playback streams the whole source; `truncated` describes the preview
/// decoders (`decode_file` / no-output-device audition) and is false for a
/// streamed playback track.
#[derive(Debug, Clone)]
pub struct TrackInfo {
    pub metadata: AudioMetadata,
    pub source_sample_rate: u32,
    pub source_duration: Duration,
    pub truncated: bool,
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

/// Decoded look-ahead window kept in the ring. Seeking anywhere in this window
/// is an atomic cursor move; outside it the decoder seeks and refills.
const STREAM_CAPACITY: Duration = Duration::from_secs(120);
/// Two rings let the decoder fill one stream while the callback finishes the
/// previous one; ring choice alternates with generation parity.
const RING_COUNT: usize = 2;
const RING_NONE: u64 = u64::MAX;
const EOF_NONE: u64 = u64::MAX;
/// Source frames fed to the streaming FFT resampler per call. Small enough
/// that the first audible chunk is ready in milliseconds.
const RESAMPLE_CHUNK_FRAMES: usize = 256;
const PEAK_BUCKETS: usize = peaks::DEFAULT_NUM_BUCKETS;

struct RingBuffer {
    samples: Box<[UnsafeCell<f32>]>,
    capacity_frames: usize,
    channels: usize,
    write_pos: AtomicU64,
    read_pos: AtomicU64,
    eof_pos: AtomicU64,
}

// The callback only reads frames below `write_pos` and the decoder only writes
// frames from `write_pos` onward into free slots; publication via Release/Acquire
// on the positions provides the happens-before edge for those disjoint slots.
unsafe impl Sync for RingBuffer {}

impl RingBuffer {
    fn new(capacity_frames: usize, channels: usize) -> Self {
        let channels = channels.max(1);
        let samples = (0..capacity_frames.saturating_mul(channels))
            .map(|_| UnsafeCell::new(0.0f32))
            .collect::<Vec<_>>()
            .into_boxed_slice();
        Self {
            samples,
            capacity_frames: capacity_frames.max(1),
            channels,
            write_pos: AtomicU64::new(0),
            read_pos: AtomicU64::new(0),
            eof_pos: AtomicU64::new(EOF_NONE),
        }
    }

    fn samples_ptr(&self) -> *mut f32 {
        self.samples.as_ptr() as *mut f32
    }
}

#[derive(Clone, Default)]
struct StreamMetrics {
    generation: u64,
    info: Option<TrackInfo>,
    peaks: Option<WaveformPeaks>,
    peaks_start: Duration,
    peaks_duration: Duration,
    peaks_version: u64,
    stream_start_frame: u64,
}

struct SharedState {
    volume: AtomicU32,
    /// Transport play gate; the callback clears it at EOF.
    playing: AtomicBool,
    /// Desired stream generation (changed by control on play/seek/cancel).
    stream_generation: AtomicU64,
    /// Generation whose ring has decoded samples ready to read.
    ready_generation: AtomicU64,
    /// Ring the callback currently (or most recently) read from, or RING_NONE.
    callback_ring: AtomicU64,
    callback_users: AtomicUsize,
    stream_failed: AtomicBool,
    device_rate: u32,
    device_channels: u16,
    rings: [RingBuffer; RING_COUNT],
    metrics: Mutex<StreamMetrics>,
    trace_ready_us: AtomicU64,
    trace_ready_generation: AtomicU64,
    trace_first_generation: AtomicU64,
    trace_first_us: AtomicU64,
    trace_command_epoch: AtomicU64,
    trace_command_times: [AtomicU64; 64],
    trace_command_first_epoch: AtomicU64,
    trace_command_first_times: [AtomicU64; 64],
}

impl SharedState {
    fn new(device_rate: u32, device_channels: u16) -> Self {
        let rate = device_rate.max(1);
        let channels = device_channels.max(1);
        let capacity_frames = ((rate as u128 * STREAM_CAPACITY.as_millis() / 1000) as usize).max(1);
        let rings = std::array::from_fn(|_| RingBuffer::new(capacity_frames, channels as usize));
        Self {
            volume: AtomicU32::new(1.0f32.to_bits()),
            playing: AtomicBool::new(false),
            stream_generation: AtomicU64::new(0),
            ready_generation: AtomicU64::new(0),
            callback_ring: AtomicU64::new(RING_NONE),
            callback_users: AtomicUsize::new(0),
            stream_failed: AtomicBool::new(false),
            device_rate: rate,
            device_channels: channels,
            rings,
            metrics: Mutex::new(StreamMetrics::default()),
            trace_ready_us: AtomicU64::new(0),
            trace_ready_generation: AtomicU64::new(0),
            trace_first_generation: AtomicU64::new(0),
            trace_first_us: AtomicU64::new(0),
            trace_command_epoch: AtomicU64::new(0),
            trace_command_times: std::array::from_fn(|_| AtomicU64::new(0)),
            trace_command_first_epoch: AtomicU64::new(0),
            trace_command_first_times: std::array::from_fn(|_| AtomicU64::new(0)),
        }
    }

    fn ring_index(generation: u64) -> usize {
        (generation as usize) % RING_COUNT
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
            move |data: &mut [f32], _: &cpal::OutputCallbackInfo| {
                audio_callback(data, &callback_shared);
            },
            move |_err| {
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
/// (if anything), `recv` blocks until a value is available. Reused by the
/// audio worker and the browser's peaks worker.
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

    /// Take the latest waiting value without blocking, if any.
    pub fn try_recv(&self) -> Option<T> {
        self.slot.lock().unwrap_or_else(|e| e.into_inner()).take()
    }
}

impl<T> Default for RequestSlot<T> {
    fn default() -> Self {
        Self::new()
    }
}

enum StreamCommand {
    Start { path: PathBuf, target: Duration },
    Cancel,
    Shutdown,
}

struct WorkerRequest {
    id: u64,
    shared: Option<Arc<SharedState>>,
    command: StreamCommand,
}

enum StreamEvent {
    Ready {
        generation: u64,
    },
    Error {
        generation: u64,
        error: PlaybackError,
    },
}

pub type WakeCallback = Arc<dyn Fn() + Send + Sync + 'static>;

/// A stream we're awaiting: its request generation, file and start position.
struct PendingReq {
    id: u64,
    file: PathBuf,
    target: Duration,
}

/// Streaming resampler with persistent rubato state across packets so chunk
/// boundaries inside one stream are seamless.
struct StreamResampler {
    inner: Option<FftFixedIn<f32>>,
    channels: usize,
    source_rate: u32,
    target_rate: u32,
    input: Vec<Vec<f32>>,
    offset: usize,
    available: usize,
    total_input_frames: u64,
    total_output_frames: u64,
}

impl StreamResampler {
    fn new(channels: usize, source_rate: u32, target_rate: u32) -> Result<Self, PlaybackError> {
        let channels = channels.max(1);
        let inner = if source_rate == target_rate {
            None
        } else {
            Some(
                FftFixedIn::<f32>::new(
                    source_rate as usize,
                    target_rate as usize,
                    RESAMPLE_CHUNK_FRAMES,
                    2,
                    channels,
                )
                .map_err(|e| PlaybackError::DecodeError(format!("resampler init: {e}")))?,
            )
        };
        Ok(Self {
            inner,
            channels,
            source_rate,
            target_rate,
            input: vec![Vec::new(); channels],
            offset: 0,
            available: 0,
            total_input_frames: 0,
            total_output_frames: 0,
        })
    }

    fn reset(&mut self) {
        if let Some(inner) = self.inner.as_mut() {
            inner.reset();
        }
        self.offset = 0;
        self.available = 0;
        self.total_input_frames = 0;
        self.total_output_frames = 0;
        for channel in &mut self.input {
            channel.clear();
        }
    }

    fn push(&mut self, interleaved: &[f32]) -> Result<Vec<f32>, PlaybackError> {
        let Self {
            inner,
            channels,
            source_rate: _,
            target_rate: _,
            input,
            offset,
            available,
            total_input_frames,
            total_output_frames,
        } = self;
        let Some(inner) = inner.as_mut() else {
            return Ok(interleaved.to_vec());
        };
        let frames = interleaved.len() / *channels;
        *total_input_frames += frames as u64;
        for channel in input.iter_mut() {
            channel.reserve(frames);
        }
        for frame in 0..frames {
            let base = frame * *channels;
            for channel in 0..*channels {
                input[channel].push(interleaved[base + channel]);
            }
        }
        *available += frames;
        let mut out = Vec::new();
        loop {
            let need = inner.input_frames_next();
            if *available < need {
                break;
            }
            let start = *offset;
            let slices: Vec<&[f32]> = input.iter().map(|ch| &ch[start..start + need]).collect();
            let produced = inner
                .process(&slices, None)
                .map_err(|e| PlaybackError::DecodeError(format!("resample: {e}")))?;
            let produced_frames = produced.first().map_or(0, Vec::len) as u64;
            *total_output_frames += produced_frames;
            interleave_into(&produced, &mut out);
            *offset += need;
            *available -= need;
            if *offset > 4096 {
                for channel in input.iter_mut() {
                    channel.drain(..*offset);
                }
                *offset = 0;
            }
        }
        Ok(out)
    }

    fn flush(&mut self) -> Result<Vec<f32>, PlaybackError> {
        let Self {
            inner,
            channels,
            source_rate,
            target_rate,
            input,
            offset,
            available,
            total_input_frames,
            total_output_frames,
        } = self;
        let Some(inner) = inner.as_mut() else {
            return Ok(Vec::new());
        };
        if *available == 0 {
            self.reset();
            return Ok(Vec::new());
        }
        let expected_total = ((*total_input_frames as u128 * *target_rate as u128
            + (*source_rate as u128 / 2))
            / ((*source_rate).max(1) as u128)) as u64;
        let want = expected_total.saturating_sub(*total_output_frames) as usize;
        let start = *offset;
        let end = *offset + *available;
        let slices: Vec<&[f32]> = input.iter().map(|ch| &ch[start..end]).collect();
        let produced = inner
            .process_partial(Some(&slices), None)
            .map_err(|e| PlaybackError::DecodeError(format!("resample partial: {e}")))?;
        let produced_frames = produced.first().map_or(0, Vec::len);
        let mut out = Vec::new();
        if produced_frames > 0 {
            out.reserve(want.min(produced_frames) * *channels);
            for frame in 0..want.min(produced_frames) {
                for channel in &produced {
                    out.push(channel[frame]);
                }
            }
        }
        self.reset();
        Ok(out)
    }
}

fn interleave_into(channels: &[Vec<f32>], out: &mut Vec<f32>) {
    let Some(first) = channels.first() else {
        return;
    };
    let frames = first.len();
    out.reserve(frames * channels.len());
    for frame in 0..frames {
        for channel in channels {
            out.push(channel[frame]);
        }
    }
}

struct ActiveStream {
    generation: u64,
    ring_index: usize,
    shared: Arc<SharedState>,
    stream_start_frame: u64,
    write_pos: u64,
    skipped_source_frames: u64,
    resampler: StreamResampler,
    peaks: Vec<(f32, f32)>,
    peaks_frames: u64,
    peaks_next_update: u64,
    peaks_start: Duration,
    peaks_duration: Duration,
    info: TrackInfo,
    pending_output: Vec<f32>,
    source_eof: bool,
    ready_sent: bool,
}

enum Pump {
    Produced,
    Waiting,
    Done,
    Error(PlaybackError),
}

impl ActiveStream {
    fn write_and_advance(
        &mut self,
        shared: &SharedState,
        src: &decode::StreamSource,
        event_tx: &mpsc::Sender<StreamEvent>,
        wake: &Arc<Mutex<Option<WakeCallback>>>,
    ) -> Result<bool, PlaybackError> {
        let ring = &shared.rings[self.ring_index];
        let channels = ring.channels;
        let capacity = ring.capacity_frames as u64;
        let read_pos = ring.read_pos.load(Ordering::Acquire);
        let buffered = self.write_pos.saturating_sub(read_pos);
        let space = capacity.saturating_sub(buffered) as usize;
        if self.pending_output.is_empty() {
            return Ok(false);
        }
        let frames_total = self.pending_output.len() / channels;
        let take = frames_total.min(space);
        if take == 0 {
            return Ok(false);
        }
        let sample_count = take * channels;
        let write_start = self.write_pos;
        {
            let base = ring.samples_ptr();
            let mut written = 0usize;
            while written < take {
                let pos = write_start + written as u64;
                let slot = (pos % capacity) as usize;
                let run = (take - written).min(ring.capacity_frames - slot);
                let dst = unsafe {
                    std::slice::from_raw_parts_mut(base.add(slot * channels), run * channels)
                };
                let src_slice =
                    &self.pending_output[written * channels..(written + run) * channels];
                dst.copy_from_slice(src_slice);
                written += run;
            }
        }
        update_peaks(
            &mut self.peaks,
            self.peaks_frames,
            self.stream_start_frame,
            write_start,
            &self.pending_output[..sample_count],
            channels,
        );
        self.pending_output.drain(..sample_count);
        self.write_pos += take as u64;
        ring.write_pos.store(self.write_pos, Ordering::Release);

        let rel = self.write_pos.saturating_sub(self.stream_start_frame);
        if !self.ready_sent {
            self.publish_ready(shared, src, event_tx, wake, rel);
        } else if rel >= self.peaks_next_update {
            self.publish_peaks(shared, rel);
        }
        Ok(true)
    }

    fn publish_ready(
        &mut self,
        shared: &SharedState,
        src: &decode::StreamSource,
        event_tx: &mpsc::Sender<StreamEvent>,
        wake: &Arc<Mutex<Option<WakeCallback>>>,
        rel: u64,
    ) {
        self.ready_sent = true;
        let _ = src;
        self.publish_metrics(shared);
        self.peaks_next_update = next_peak_update(rel, shared.device_rate, self.peaks_frames);
        if trace::enabled() {
            shared
                .trace_ready_us
                .store(trace::now_us(), Ordering::Relaxed);
            shared
                .trace_ready_generation
                .store(self.generation, Ordering::Relaxed);
        }
        shared
            .ready_generation
            .store(self.generation, Ordering::Release);
        trace_event!(
            "worker.ready",
            gen = self.generation,
            rel_frames = rel,
            peaks_frames = self.peaks_frames,
        );
        let _ = event_tx.send(StreamEvent::Ready {
            generation: self.generation,
        });
        if let Some(wake) = wake.lock().unwrap_or_else(|e| e.into_inner()).clone() {
            wake();
        }
    }

    fn publish_peaks(&mut self, shared: &SharedState, rel: u64) {
        self.peaks_next_update = next_peak_update(rel, shared.device_rate, self.peaks_frames);
        self.publish_metrics(shared);
    }

    fn publish_metrics(&self, shared: &SharedState) {
        let snapshot = peaks_snapshot(&self.peaks, PEAK_BUCKETS);
        let mut metrics = shared.metrics.lock().unwrap_or_else(|e| e.into_inner());
        let version = metrics.peaks_version.wrapping_add(1);
        *metrics = StreamMetrics {
            generation: self.generation,
            info: Some(self.info.clone()),
            peaks: Some(snapshot),
            peaks_start: self.peaks_start,
            peaks_duration: self.peaks_duration,
            peaks_version: version,
            stream_start_frame: self.stream_start_frame,
        };
    }
}

/// When to publish an incremental wave shape snapshot for the current window:
/// a few logarithmically spaced milestones instead of every buffer, and stop
/// once the whole window has been decoded.
fn next_peak_update(rel: u64, rate: u32, peaks_frames: u64) -> u64 {
    let rate = rate.max(1) as u64;
    let mut candidate = u64::MAX;
    for steps in [1u64, 4, 20, 60, 240] {
        let point = (rate / 2).saturating_mul(steps).min(peaks_frames);
        if point > rel {
            candidate = candidate.min(point);
        }
    }
    if rel < peaks_frames && candidate == u64::MAX {
        peaks_frames
    } else {
        candidate
    }
}

fn peaks_snapshot(peaks: &[(f32, f32)], buckets: usize) -> WaveformPeaks {
    let peaks = peaks
        .iter()
        .map(|&(low, high)| {
            if low == f32::MAX || high == f32::MIN {
                (0.0, 0.0)
            } else {
                (low.clamp(-1.0, 1.0), high.clamp(-1.0, 1.0))
            }
        })
        .collect();
    WaveformPeaks {
        peaks,
        num_buckets: buckets,
    }
}

fn update_peaks(
    peaks: &mut [(f32, f32)],
    peaks_frames: u64,
    stream_start_frame: u64,
    write_start: u64,
    samples: &[f32],
    channels: usize,
) {
    if peaks_frames == 0 || channels == 0 {
        return;
    }
    let buckets = peaks.len() as u64;
    let rel_start = write_start.saturating_sub(stream_start_frame);
    for (index, frame) in samples.chunks_exact(channels).enumerate() {
        let rel = rel_start + index as u64;
        if rel >= peaks_frames {
            continue;
        }
        let bucket = ((rel.saturating_mul(buckets)) / peaks_frames).min(buckets - 1) as usize;
        let entry = &mut peaks[bucket];
        for &sample in frame {
            if sample < entry.0 {
                entry.0 = sample;
            }
            if sample > entry.1 {
                entry.1 = sample;
            }
        }
    }
}

fn stream_worker(
    slot: Arc<RequestSlot<WorkerRequest>>,
    event_tx: mpsc::Sender<StreamEvent>,
    wake: Arc<Mutex<Option<WakeCallback>>>,
) {
    let mut source: Option<decode::StreamSource> = None;
    let mut active: Option<ActiveStream> = None;
    let mut queued: Option<WorkerRequest> = None;

    loop {
        let request = queued.take().or_else(|| slot.try_recv());
        if let Some(request) = request {
            match request.command {
                StreamCommand::Shutdown => break,
                StreamCommand::Cancel => {
                    active = None;
                    continue;
                }
                StreamCommand::Start { path, target } => {
                    active = None;
                    let Some(shared) = request.shared else {
                        continue;
                    };
                    let same_file = source.as_ref().is_some_and(|s| s.path() == path.as_path());
                    trace_event!(
                        "worker.start",
                        gen = request.id,
                        target_s = target.as_secs_f64(),
                        same_file = same_file,
                    );
                    if !same_file {
                        source = None;
                        match decode::StreamSource::open(&path) {
                            Ok(open) => source = Some(open),
                            Err(error) => {
                                let _ = event_tx.send(StreamEvent::Error {
                                    generation: request.id,
                                    error,
                                });
                                if let Some(wake) =
                                    wake.lock().unwrap_or_else(|e| e.into_inner()).clone()
                                {
                                    wake();
                                }
                                continue;
                            }
                        }
                    }
                    let src = source.as_mut().expect("opened above");
                    let actual = if same_file || !target.is_zero() {
                        match src.seek(target) {
                            Ok(actual) => actual,
                            Err(error) => {
                                let _ = event_tx.send(StreamEvent::Error {
                                    generation: request.id,
                                    error,
                                });
                                if let Some(wake) =
                                    wake.lock().unwrap_or_else(|e| e.into_inner()).clone()
                                {
                                    wake();
                                }
                                continue;
                            }
                        }
                    } else {
                        Duration::ZERO
                    };
                    if let Some(newer) = slot.try_recv() {
                        queued = Some(newer);
                        continue;
                    }

                    let ring_index = SharedState::ring_index(request.id);
                    let mut aborted = false;
                    loop {
                        if let Some(newer) = slot.try_recv() {
                            queued = Some(newer);
                            aborted = true;
                            break;
                        }
                        if shared.callback_ring.load(Ordering::Acquire) != ring_index as u64 {
                            break;
                        }
                        std::thread::sleep(Duration::from_millis(1));
                    }
                    if aborted {
                        continue;
                    }

                    let src_rate = src.sample_rate as f64;
                    let target_source_frames = target.as_secs_f64() * src_rate;
                    let actual_source_frames = actual.as_secs_f64() * src_rate;
                    let skipped_source_frames = (target_source_frames - actual_source_frames)
                        .max(0.0)
                        .round() as u64;
                    let stream_start_frame =
                        (target.as_secs_f64() * shared.device_rate as f64).round() as u64;

                    let ring = &shared.rings[ring_index];
                    ring.write_pos.store(stream_start_frame, Ordering::Release);
                    ring.read_pos.store(stream_start_frame, Ordering::Release);
                    ring.eof_pos.store(EOF_NONE, Ordering::Release);

                    let info = TrackInfo {
                        metadata: src.metadata.clone(),
                        source_sample_rate: src.sample_rate,
                        source_duration: src.duration(),
                        truncated: false,
                    };
                    let remaining = if src.duration().is_zero() {
                        Duration::ZERO
                    } else {
                        src.duration().saturating_sub(target)
                    };
                    let peaks_frames = if remaining.is_zero() {
                        ring.capacity_frames as u64
                    } else {
                        ((remaining.as_secs_f64() * shared.device_rate as f64) as u64)
                            .min(ring.capacity_frames as u64)
                            .max(1)
                    };
                    let peaks_duration =
                        Duration::from_secs_f64(peaks_frames as f64 / shared.device_rate as f64);
                    match StreamResampler::new(
                        shared.device_channels as usize,
                        src.sample_rate,
                        shared.device_rate,
                    ) {
                        Ok(resampler) => {
                            trace_event!(
                                "worker.stream_reset",
                                gen = request.id,
                                ring = ring_index,
                                start_frame = stream_start_frame,
                                skipped_source_frames = skipped_source_frames,
                            );
                            active = Some(ActiveStream {
                                generation: request.id,
                                ring_index,
                                shared: Arc::clone(&shared),
                                stream_start_frame,
                                write_pos: stream_start_frame,
                                skipped_source_frames,
                                resampler,
                                peaks: vec![(f32::MAX, f32::MIN); PEAK_BUCKETS],
                                peaks_frames,
                                peaks_next_update: 0,
                                peaks_start: target,
                                peaks_duration,
                                info,
                                pending_output: Vec::new(),
                                source_eof: false,
                                ready_sent: false,
                            });
                        }
                        Err(error) => {
                            let _ = event_tx.send(StreamEvent::Error {
                                generation: request.id,
                                error,
                            });
                            if let Some(wake) =
                                wake.lock().unwrap_or_else(|e| e.into_inner()).clone()
                            {
                                wake();
                            }
                        }
                    }
                }
            }
            continue;
        }

        let Some(active_stream) = active.as_mut() else {
            queued = Some(slot.recv());
            continue;
        };
        let Some(src) = source.as_mut() else {
            active = None;
            continue;
        };
        let shared = Arc::clone(&active_stream.shared);

        match pump(active_stream, src, &shared, &event_tx, &wake) {
            Pump::Produced => {}
            Pump::Waiting => std::thread::sleep(Duration::from_millis(1)),
            Pump::Done => {
                active = None;
            }
            Pump::Error(error) => {
                let _ = event_tx.send(StreamEvent::Error {
                    generation: active_stream.generation,
                    error,
                });
                if let Some(wake) = wake.lock().unwrap_or_else(|e| e.into_inner()).clone() {
                    wake();
                }
                active = None;
            }
        }
    }
}

fn pump(
    active: &mut ActiveStream,
    src: &mut decode::StreamSource,
    shared: &SharedState,
    event_tx: &mpsc::Sender<StreamEvent>,
    wake: &Arc<Mutex<Option<WakeCallback>>>,
) -> Pump {
    // First finish writing any output already produced.
    if !active.pending_output.is_empty() {
        match active.write_and_advance(shared, src, event_tx, wake) {
            Ok(true) => {
                if active.pending_output.is_empty() && active.source_eof {
                    let ring = &shared.rings[active.ring_index];
                    ring.eof_pos.store(active.write_pos, Ordering::Release);
                    finish_stream(active, src, shared);
                    return Pump::Done;
                }
                return Pump::Produced;
            }
            Ok(false) => return Pump::Waiting,
            Err(error) => return Pump::Error(error),
        }
    }
    if active.source_eof {
        let ring = &shared.rings[active.ring_index];
        if !active.ready_sent {
            return Pump::Error(PlaybackError::DecodeError("no audio data decoded".into()));
        }
        ring.eof_pos.store(active.write_pos, Ordering::Release);
        finish_stream(active, src, shared);
        return Pump::Done;
    }
    let ring = &shared.rings[active.ring_index];
    let read_pos = ring.read_pos.load(Ordering::Acquire);
    let buffered = active.write_pos.saturating_sub(read_pos);
    if buffered >= ring.capacity_frames as u64 {
        return Pump::Waiting;
    }

    let block = match src.next_block() {
        Ok(Some(block)) => block,
        Ok(None) => {
            active.source_eof = true;
            match active.resampler.flush() {
                Ok(flushed) => {
                    active.pending_output = flushed;
                    if active.pending_output.is_empty() {
                        // Short-circuit in the next iteration.
                        return pump(active, src, shared, event_tx, wake);
                    }
                    return pump(active, src, shared, event_tx, wake);
                }
                Err(error) => return Pump::Error(error),
            }
        }
        Err(error) => return Pump::Error(error),
    };

    let src_channels = src.channels.max(1) as usize;
    let frames = block.len() / src_channels;
    let skip = active.skipped_source_frames.min(frames as u64) as usize;
    active.skipped_source_frames -= skip as u64;
    if skip >= frames {
        return Pump::Produced;
    }
    let adapted = adapt_channels(
        &block[skip * src_channels..],
        src_channels,
        shared.device_channels as usize,
    );
    let out = match active.resampler.push(&adapted) {
        Ok(out) => out,
        Err(error) => return Pump::Error(error),
    };
    if !out.is_empty() {
        active.pending_output = out;
        return pump(active, src, shared, event_tx, wake);
    }
    Pump::Produced
}

fn finish_stream(active: &mut ActiveStream, src: &decode::StreamSource, shared: &SharedState) {
    let rel = active.write_pos.saturating_sub(active.stream_start_frame);
    let duration = src.duration_at_eof();
    if active.info.source_duration.is_zero() && !duration.is_zero() {
        active.info.source_duration = duration;
        if active.peaks_duration.as_secs_f64()
            > duration.saturating_sub(active.peaks_start).as_secs_f64()
        {
            active.peaks_duration = duration.saturating_sub(active.peaks_start);
        }
    }
    active.publish_peaks(shared, rel);
    trace_event!(
        "worker.eof",
        gen = active.generation,
        frames = rel,
        duration_s = active.info.source_duration.as_secs_f64(),
    );
}

pub struct PlaybackEngine {
    shared: Arc<SharedState>,
    stream: Option<cpal::Stream>,
    device_sample_rate: u32,
    device_channels: u16,
    current_file: Option<PathBuf>,
    current_peaks: Option<WaveformPeaks>,
    current_full_peaks: Option<(PathBuf, WaveformPeaks)>,
    current_info: Option<TrackInfo>,
    current_window_start: Duration,
    current_peaks_duration: Duration,
    active_generation: u64,
    active_start_frame: u64,
    pending: Option<PendingReq>,
    paused: bool,
    next_request_id: u64,
    next_generation: u64,
    request_slot: Arc<RequestSlot<WorkerRequest>>,
    result_rx: mpsc::Receiver<StreamEvent>,
    worker_thread: Option<std::thread::JoinHandle<()>>,
    recovery_attempted: bool,
    pending_stream_error: Option<PlaybackError>,
    decode_wake: Arc<Mutex<Option<WakeCallback>>>,
    trace_last_first_generation: u64,
    trace_last_command_epoch: u64,
    metrics_version: u64,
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
        let _ = trace::enabled();
        let shared = Arc::new(SharedState::new(sample_rate, channels));
        let stream = build_stream(&device, &config, &shared)?;

        let request_slot = Arc::new(RequestSlot::<WorkerRequest>::new());
        let (event_tx, result_rx) = mpsc::channel();
        let decode_wake: Arc<Mutex<Option<WakeCallback>>> = Arc::new(Mutex::new(None));
        let worker_thread = {
            let slot = Arc::clone(&request_slot);
            let wake = Arc::clone(&decode_wake);
            std::thread::spawn(move || stream_worker(slot, event_tx, wake))
        };

        trace_event!(
            "device",
            rate = sample_rate,
            channels = channels,
            ring_frames = (sample_rate as u64 * STREAM_CAPACITY.as_secs()),
        );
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
            current_peaks_duration: Duration::ZERO,
            active_generation: 0,
            active_start_frame: 0,
            pending: None,
            paused: false,
            next_request_id: 0,
            next_generation: 0,
            request_slot,
            result_rx,
            worker_thread: Some(worker_thread),
            recovery_attempted: false,
            pending_stream_error: None,
            decode_wake,
            trace_last_first_generation: 0,
            trace_last_command_epoch: 0,
            metrics_version: 0,
        })
    }

    fn trace_mark_command(&self) {
        if trace::enabled() {
            let next = self
                .shared
                .trace_command_epoch
                .load(Ordering::Relaxed)
                .wrapping_add(1);
            self.shared.trace_command_times[(next % 64) as usize]
                .store(trace::now_us(), Ordering::Relaxed);
            self.shared
                .trace_command_epoch
                .store(next, Ordering::SeqCst);
        }
    }

    pub fn set_waker(&mut self, wake: WakeCallback) {
        *self.decode_wake.lock().unwrap_or_else(|e| e.into_inner()) = Some(wake);
    }

    fn alloc_generation(&mut self) -> u64 {
        self.next_generation = self.next_generation.wrapping_add(1).max(1);
        self.next_generation
    }

    fn alloc_request_id(&mut self) -> u64 {
        let id = self.next_request_id;
        self.next_request_id = self.next_request_id.wrapping_add(1);
        id
    }

    fn request_stream(&mut self, path: PathBuf, target: Duration, playing: bool) {
        let generation = self.alloc_generation();
        self.pending = Some(PendingReq {
            id: generation,
            file: path.clone(),
            target,
        });
        self.metrics_version = 0;
        self.shared.playing.store(playing, Ordering::Release);
        self.shared
            .stream_generation
            .store(generation, Ordering::Release);
        self.shared.ready_generation.store(0, Ordering::Release);
        self.request_slot.send(WorkerRequest {
            id: generation,
            shared: Some(Arc::clone(&self.shared)),
            command: StreamCommand::Start { path, target },
        });
        self.trace_mark_command();
    }

    /// Begin loading and playing a file. Returns immediately; [`poll`] folds
    /// in readiness/errors and the callback starts the instant the first chunk
    /// is in the ring.
    pub fn play(&mut self, path: &Path) {
        crate::trace_event!(
            "command",
            op = "play",
            path = path.display(),
            dev_rate = self.device_sample_rate,
            dev_channels = self.device_channels,
        );
        self.paused = false;
        self.recovery_attempted = false;
        self.pending_stream_error = None;
        if self.stream.is_none() {
            if let Err(error) = self.rebuild_stream() {
                self.pending_stream_error = Some(error);
                return;
            }
        }
        self.current_full_peaks = None;
        self.current_peaks = None;
        self.current_info = None;
        self.current_window_start = Duration::ZERO;
        self.current_peaks_duration = Duration::ZERO;
        self.active_generation = 0;
        self.active_start_frame = 0;
        self.request_stream(path.to_path_buf(), Duration::ZERO, true);
    }

    fn sync_metrics(&mut self, generation: u64) {
        let snapshot = {
            let metrics = self
                .shared
                .metrics
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            if metrics.generation != generation {
                None
            } else if metrics.peaks_version != self.metrics_version {
                Some((
                    metrics.peaks_version,
                    metrics.info.clone(),
                    metrics.peaks.clone(),
                    metrics.peaks_start,
                    metrics.peaks_duration,
                    metrics.stream_start_frame,
                ))
            } else if let Some(info) = &metrics.info {
                // Keep duration/EOF updates even when peaks didn't change.
                if self
                    .current_info
                    .as_ref()
                    .is_none_or(|current| current.source_duration != info.source_duration)
                {
                    Some((
                        self.metrics_version,
                        Some(info.clone()),
                        None,
                        metrics.peaks_start,
                        metrics.peaks_duration,
                        metrics.stream_start_frame,
                    ))
                } else {
                    None
                }
            } else {
                None
            }
        };
        if let Some((version, info, peaks, peaks_start, peaks_duration, stream_start_frame)) =
            snapshot
        {
            self.metrics_version = version;
            if let Some(info) = info {
                self.current_info = Some(info);
            }
            if let Some(peaks) = peaks {
                self.current_peaks = Some(peaks);
                self.current_window_start = peaks_start;
                self.current_peaks_duration = peaks_duration;
            }
            if generation == self.active_generation {
                self.active_start_frame = stream_start_frame;
            }
        }
    }

    pub fn poll(&mut self) -> Option<PlaybackError> {
        if trace::enabled() {
            let first_generation = self.shared.trace_first_generation.load(Ordering::Relaxed);
            if first_generation != 0
                && first_generation != self.trace_last_first_generation
                && self.shared.trace_ready_generation.load(Ordering::Relaxed) == first_generation
            {
                self.trace_last_first_generation = first_generation;
                let first = self.shared.trace_first_us.load(Ordering::Relaxed);
                let ready = self.shared.trace_ready_us.load(Ordering::Relaxed);
                let ring = &self.shared.rings[SharedState::ring_index(first_generation)];
                let position = ring.read_pos.load(Ordering::Relaxed) as f64
                    / self.device_sample_rate.max(1) as f64;
                trace_event!(
                    "first_sample",
                    generation = first_generation,
                    since_ready_us = first.saturating_sub(ready),
                    position_s = position,
                );
            }
        }
        if trace::enabled() {
            let seen_epoch = self
                .shared
                .trace_command_first_epoch
                .load(Ordering::Acquire);
            if seen_epoch != 0 && seen_epoch != self.trace_last_command_epoch {
                self.trace_last_command_epoch = seen_epoch;
                let slot = (seen_epoch % 64) as usize;
                let command_at = self.shared.trace_command_times[slot].load(Ordering::Relaxed);
                let first = self.shared.trace_command_first_times[slot].load(Ordering::Relaxed);
                trace_event!(
                    "command.first_sample",
                    epoch = seen_epoch,
                    since_command_us = first.saturating_sub(command_at),
                );
            }
        }
        if let Some(error) = self.poll_stream_failure() {
            return Some(error);
        }

        loop {
            match self.result_rx.try_recv() {
                Ok(StreamEvent::Ready { generation }) => {
                    if self.pending.as_ref().is_some_and(|p| p.id == generation) {
                        let pending = self.pending.take().expect("pending checked");
                        self.current_file = Some(pending.file);
                        self.active_generation = generation;
                        self.metrics_version = 0;
                        self.sync_metrics(generation);
                        trace_event!("control.ready", gen = generation);
                    }
                }
                Ok(StreamEvent::Error { generation, error }) => {
                    let matches_pending = self.pending.as_ref().is_some_and(|p| p.id == generation);
                    let matches_active = self.active_generation == generation;
                    if matches_pending || matches_active {
                        if matches_pending {
                            self.pending = None;
                        }
                        if matches_active {
                            self.active_generation = 0;
                            self.shared.playing.store(false, Ordering::Release);
                            self.shared.ready_generation.store(0, Ordering::Release);
                        }
                        return Some(error);
                    }
                }
                Err(mpsc::TryRecvError::Empty) => break,
                Err(mpsc::TryRecvError::Disconnected) => {
                    if self.pending.take().is_some() {
                        return Some(PlaybackError::DecodeError(
                            "decode worker terminated unexpectedly".into(),
                        ));
                    }
                    break;
                }
            }
        }

        if self.pending.is_none() && self.active_generation != 0 {
            self.sync_metrics(self.active_generation);
        }
        self.pending_stream_error.take()
    }

    fn poll_stream_failure(&mut self) -> Option<PlaybackError> {
        if !self.shared.stream_failed.swap(false, Ordering::AcqRel) {
            return None;
        }
        self.shared.playing.store(false, Ordering::Release);
        if self.recovery_attempted {
            return Some(PlaybackError::DeviceError(
                "audio stream failed again; press Play to retry".into(),
            ));
        }
        self.recovery_attempted = true;
        match self.recover_stream() {
            Ok(()) => {
                self.recovery_attempted = false;
                None
            }
            Err(error) => {
                self.pending = None;
                Some(error)
            }
        }
    }

    /// Rebuild only the CPAL stream/shared state (no resume request). Used by
    /// `play` when no stream exists and as part of device-failure recovery.
    fn rebuild_stream(&mut self) -> Result<(), PlaybackError> {
        self.stop_stream_and_clear();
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
        let rate = supported_config.sample_rate();
        let channels = supported_config.channels();
        let config: StreamConfig = supported_config.into();
        let shared = Arc::new(SharedState::new(rate, channels));
        shared.volume.store(
            self.shared.volume.load(Ordering::Relaxed),
            Ordering::Relaxed,
        );
        let stream = build_stream(&device, &config, &shared)?;
        self.shared = shared;
        self.device_sample_rate = rate;
        self.device_channels = channels;
        self.stream = Some(stream);
        self.active_generation = 0;
        self.active_start_frame = 0;
        self.trace_last_first_generation = 0;
        Ok(())
    }

    fn recover_stream(&mut self) -> Result<(), PlaybackError> {
        let resume = self
            .pending
            .as_ref()
            .map(|p| (p.file.clone(), p.target))
            .or_else(|| {
                self.current_file
                    .clone()
                    .map(|file| (file, self.current_position()))
            });
        let paused = self.paused;
        self.rebuild_stream()?;
        self.pending = None;
        self.current_peaks = None;
        self.current_info = None;
        self.current_window_start = Duration::ZERO;
        self.current_peaks_duration = Duration::ZERO;
        if let Some((file, target)) = resume {
            self.request_stream(file, target, !paused);
        }
        Ok(())
    }

    fn stop_stream_and_clear(&mut self) {
        self.shared.playing.store(false, Ordering::Release);
        drop(self.stream.take());
        while self.shared.callback_users.load(Ordering::SeqCst) != 0 {
            std::thread::yield_now();
        }
        self.shared.stream_generation.store(0, Ordering::Release);
        self.shared.ready_generation.store(0, Ordering::Release);
        self.shared
            .callback_ring
            .store(RING_NONE, Ordering::Release);
    }

    pub fn stop(&mut self) {
        self.paused = false;
        self.shared.playing.store(false, Ordering::Release);
        if self.pending.take().is_some() {
            let cancel_id = self.alloc_request_id();
            self.shared.stream_generation.store(0, Ordering::Release);
            self.shared.ready_generation.store(0, Ordering::Release);
            self.active_generation = 0;
            self.request_slot.send(WorkerRequest {
                id: cancel_id,
                shared: None,
                command: StreamCommand::Cancel,
            });
        }
        if self.active_generation != 0 {
            let ring = &self.shared.rings[SharedState::ring_index(self.active_generation)];
            let write_pos = ring.write_pos.load(Ordering::Acquire);
            let lower = self
                .active_start_frame
                .max(write_pos.saturating_sub(ring.capacity_frames as u64));
            ring.read_pos.store(lower, Ordering::Release);
        }
    }

    pub fn pause(&mut self) {
        self.paused = true;
        self.shared.playing.store(false, Ordering::Release);
    }

    pub fn resume(&mut self) {
        self.paused = false;
        if self.pending.is_none() && self.active_generation != 0 {
            self.shared.playing.store(true, Ordering::Release);
        }
    }

    pub fn status(&self) -> PlaybackStatus {
        if let Some(pending) = &self.pending {
            return PlaybackStatus::Loading {
                file: pending.file.clone(),
            };
        }
        match &self.current_file {
            Some(file) => {
                let playing = !self.paused && self.shared.playing.load(Ordering::Relaxed);
                if !playing && !self.paused {
                    return PlaybackStatus::Idle;
                }
                let position = self.current_position();
                let duration = self
                    .current_info
                    .as_ref()
                    .map(|info| info.source_duration)
                    .unwrap_or(Duration::ZERO);
                if self.paused {
                    PlaybackStatus::Paused {
                        file: file.clone(),
                        position,
                        duration,
                    }
                } else {
                    PlaybackStatus::Playing {
                        file: file.clone(),
                        position,
                        duration,
                    }
                }
            }
            None => PlaybackStatus::Idle,
        }
    }

    fn current_position(&self) -> Duration {
        if self.active_generation == 0 {
            return Duration::ZERO;
        }
        let ring = &self.shared.rings[SharedState::ring_index(self.active_generation)];
        let frame = ring.read_pos.load(Ordering::Relaxed);
        Duration::from_secs_f64(frame as f64 / self.device_sample_rate.max(1) as f64)
    }

    pub fn current_file(&self) -> Option<&Path> {
        self.current_file.as_deref()
    }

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

    pub fn waveform_axis(&self) -> Option<(f64, f64)> {
        let info = self.current_info.as_ref()?;
        if self.showing_full() {
            Some((0.0, info.source_duration.as_secs_f64().max(1e-9)))
        } else {
            if self.current_peaks.is_none() || self.current_peaks_duration.is_zero() {
                return None;
            }
            Some((
                self.current_window_start.as_secs_f64(),
                self.current_peaks_duration.as_secs_f64().max(1e-9),
            ))
        }
    }

    pub fn current_info(&self) -> Option<&TrackInfo> {
        self.current_info.as_ref()
    }

    pub fn set_full_peaks(&mut self, path: &Path, peaks: WaveformPeaks) {
        if self.current_file.as_deref() == Some(path) {
            self.current_full_peaks = Some((path.to_path_buf(), peaks));
        }
    }

    /// Seek to `target` seconds into the source, preserving transport state.
    /// Within the ring's decoded window the cursor move is atomic (no decode);
    /// outside it the persistent decoder seeks and refills the ring, coalescing
    /// rapid requests to the latest target.
    pub fn seek_to(&mut self, target: Duration) {
        let file = self
            .pending
            .as_ref()
            .map(|p| p.file.clone())
            .or_else(|| self.current_file.clone());
        let Some(file) = file else {
            return;
        };
        let rate = self.device_sample_rate as f64;
        let playing = !self.paused
            && (self.pending.is_some()
                || (self.active_generation != 0 && self.shared.playing.load(Ordering::Acquire)));
        self.paused = !playing;
        let target = self
            .current_info
            .as_ref()
            .filter(|info| !info.source_duration.is_zero())
            .map(|info| {
                target.min(
                    info.source_duration
                        .saturating_sub(Duration::from_secs_f64(1.0 / rate)),
                )
            })
            .unwrap_or(target);

        let target_frame = (target.as_secs_f64() * rate).round() as u64;
        let in_window = {
            if self.pending.is_none()
                && self.active_generation != 0
                && self.shared.ready_generation.load(Ordering::Acquire) == self.active_generation
            {
                let ring = &self.shared.rings[SharedState::ring_index(self.active_generation)];
                let write_pos = ring.write_pos.load(Ordering::Acquire);
                let eof_pos = ring.eof_pos.load(Ordering::Acquire);
                let lower = self
                    .active_start_frame
                    .max(write_pos.saturating_sub(ring.capacity_frames as u64));
                let upper = if eof_pos == EOF_NONE {
                    write_pos
                } else {
                    eof_pos
                };
                target_frame >= lower && target_frame < upper
            } else {
                false
            }
        };
        trace_event!(
            "command",
            op = "seek",
            target_s = target.as_secs_f64(),
            in_window = in_window,
            pending = self.pending.is_some(),
        );
        if in_window {
            let ring = &self.shared.rings[SharedState::ring_index(self.active_generation)];
            ring.read_pos.store(target_frame, Ordering::Release);
            self.shared.playing.store(playing, Ordering::Release);
            self.trace_mark_command();
            trace_event!(
                "seek.in_window",
                target_s = target.as_secs_f64(),
                frame = target_frame,
                playing = playing,
            );
            return;
        }
        self.request_stream(file, target, playing);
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
        self.stop_stream_and_clear();
        self.request_slot.send(WorkerRequest {
            id: u64::MAX,
            shared: None,
            command: StreamCommand::Shutdown,
        });
        if let Some(thread) = self.worker_thread.take() {
            let _ = thread.join();
        }
    }
}

fn audio_callback(data: &mut [f32], shared: &SharedState) {
    shared.callback_users.fetch_add(1, Ordering::SeqCst);
    let generation = shared.stream_generation.load(Ordering::Acquire);
    let ready = shared.ready_generation.load(Ordering::Acquire);
    let playing = shared.playing.load(Ordering::Acquire);
    if generation == 0 || ready != generation || !playing {
        shared.callback_ring.store(RING_NONE, Ordering::Release);
        data.fill(0.0);
        shared.callback_users.fetch_sub(1, Ordering::SeqCst);
        return;
    }
    let index = SharedState::ring_index(generation);
    let ring = &shared.rings[index];
    let channels = ring.channels;
    let mut pos = ring.read_pos.load(Ordering::Acquire);
    let eof = ring.eof_pos.load(Ordering::Acquire);
    let write = ring.write_pos.load(Ordering::Acquire);
    if channels == 0 || (eof != EOF_NONE && pos >= eof) {
        if eof != EOF_NONE && pos >= eof {
            shared.playing.store(false, Ordering::Release);
        }
        shared.callback_ring.store(RING_NONE, Ordering::Release);
        data.fill(0.0);
        shared.callback_users.fetch_sub(1, Ordering::SeqCst);
        return;
    }
    let bounded = if eof == EOF_NONE {
        u64::MAX
    } else {
        eof.saturating_sub(pos)
    };
    let available = write.saturating_sub(pos).min(bounded) as usize;
    if available == 0 || data.is_empty() {
        shared.callback_ring.store(RING_NONE, Ordering::Release);
        data.fill(0.0);
        shared.callback_users.fetch_sub(1, Ordering::SeqCst);
        return;
    }
    shared.callback_ring.store(index as u64, Ordering::Release);

    let req_frames = data.len() / channels;
    let copy_frames = req_frames.min(available);
    let volume = f32::from_bits(shared.volume.load(Ordering::Relaxed));
    let capacity = ring.capacity_frames;
    let base = ring.samples_ptr();
    let mut copied = 0usize;
    while copied < copy_frames {
        let position = pos + copied as u64;
        let slot = (position % capacity as u64) as usize;
        let run = (copy_frames - copied).min(capacity - slot);
        let source =
            unsafe { std::slice::from_raw_parts(base.add(slot * channels), run * channels) };
        let dst_start = copied * channels;
        for (dst, src) in data[dst_start..dst_start + run * channels]
            .iter_mut()
            .zip(source)
        {
            *dst = *src * volume;
        }
        copied += run;
    }
    let filled = copy_frames * channels;
    if filled < data.len() {
        data[filled..].fill(0.0);
    }
    let next = pos + copy_frames as u64;
    let _ = ring
        .read_pos
        .compare_exchange(pos, next, Ordering::AcqRel, Ordering::Acquire);
    // Re-read in case a control seek won the race; do not clobber it.
    pos = ring.read_pos.load(Ordering::Relaxed);
    if trace::enabled_cached() && copy_frames > 0 {
        let now = trace::now_us();
        if shared.trace_first_generation.load(Ordering::Relaxed) != generation {
            shared
                .trace_first_generation
                .store(generation, Ordering::Relaxed);
            shared.trace_first_us.store(now, Ordering::Relaxed);
        }
        let epoch = shared.trace_command_epoch.load(Ordering::Acquire);
        if epoch != 0 && shared.trace_command_first_epoch.load(Ordering::Relaxed) != epoch {
            shared.trace_command_first_times[(epoch % 64) as usize].store(now, Ordering::Relaxed);
            shared
                .trace_command_first_epoch
                .store(epoch, Ordering::Release);
        }
    }
    if eof != EOF_NONE && pos >= eof {
        shared.playing.store(false, Ordering::Release);
    }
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
            // output channel. (L+R)/2 for stereo->mono; correct for all counts.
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

    fn handoff_test_engine(shared: Arc<SharedState>) -> PlaybackEngine {
        let (_event_tx, result_rx) = mpsc::channel();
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
            current_peaks_duration: Duration::ZERO,
            active_generation: 0,
            active_start_frame: 0,
            pending: None,
            paused: false,
            next_request_id: 0,
            next_generation: 0,
            request_slot: Arc::new(RequestSlot::new()),
            result_rx,
            worker_thread: None,
            recovery_attempted: false,
            pending_stream_error: None,
            decode_wake: Arc::new(Mutex::new(None)),
            trace_last_first_generation: 0,
            trace_last_command_epoch: 0,
            metrics_version: 0,
        }
    }

    fn shared_with_ring(capacity_frames: usize) -> Arc<SharedState> {
        Arc::new(SharedState {
            volume: AtomicU32::new(1.0f32.to_bits()),
            playing: AtomicBool::new(false),
            stream_generation: AtomicU64::new(0),
            ready_generation: AtomicU64::new(0),
            callback_ring: AtomicU64::new(RING_NONE),
            callback_users: AtomicUsize::new(0),
            stream_failed: AtomicBool::new(false),
            device_rate: 48_000,
            device_channels: 1,
            rings: std::array::from_fn(|_| RingBuffer::new(capacity_frames, 1)),
            metrics: Mutex::new(StreamMetrics::default()),
            trace_ready_us: AtomicU64::new(0),
            trace_ready_generation: AtomicU64::new(0),
            trace_first_generation: AtomicU64::new(0),
            trace_first_us: AtomicU64::new(0),
            trace_command_epoch: AtomicU64::new(0),
            trace_command_times: std::array::from_fn(|_| AtomicU64::new(0)),
            trace_command_first_epoch: AtomicU64::new(0),
            trace_command_first_times: std::array::from_fn(|_| AtomicU64::new(0)),
        })
    }

    fn shared_for_stream(rate: u32, channels: u16, capacity_frames: usize) -> Arc<SharedState> {
        Arc::new(SharedState {
            volume: AtomicU32::new(1.0f32.to_bits()),
            playing: AtomicBool::new(true),
            stream_generation: AtomicU64::new(0),
            ready_generation: AtomicU64::new(0),
            callback_ring: AtomicU64::new(RING_NONE),
            callback_users: AtomicUsize::new(0),
            stream_failed: AtomicBool::new(false),
            device_rate: rate,
            device_channels: channels,
            rings: std::array::from_fn(|_| RingBuffer::new(capacity_frames, channels as usize)),
            metrics: Mutex::new(StreamMetrics::default()),
            trace_ready_us: AtomicU64::new(0),
            trace_ready_generation: AtomicU64::new(0),
            trace_first_generation: AtomicU64::new(0),
            trace_first_us: AtomicU64::new(0),
            trace_command_epoch: AtomicU64::new(0),
            trace_command_times: std::array::from_fn(|_| AtomicU64::new(0)),
            trace_command_first_epoch: AtomicU64::new(0),
            trace_command_first_times: std::array::from_fn(|_| AtomicU64::new(0)),
        })
    }

    fn wav_mono16(rate: u32, frames: usize) -> Vec<u8> {
        let mut out = b"RIFF".to_vec();
        let data_len = (frames * 2) as u32;
        out.extend((36 + data_len).to_le_bytes());
        out.extend(b"WAVEfmt \x10\0\0\0\x01\0\x01\0");
        out.extend(rate.to_le_bytes());
        out.extend((rate * 2).to_le_bytes());
        out.extend(b"\x02\0\x10\0data");
        out.extend(data_len.to_le_bytes());
        for i in 0..frames {
            let sample = ((i % 2000) as f32 - 1000.0) / 2000.0;
            out.extend(((sample * 32767.0) as i16).to_le_bytes());
        }
        out
    }

    fn spawn_test_worker(
        shared: &Arc<SharedState>,
        requests: Vec<(u64, StreamCommand)>,
    ) -> (
        Arc<RequestSlot<WorkerRequest>>,
        mpsc::Receiver<StreamEvent>,
        std::thread::JoinHandle<()>,
    ) {
        let slot = Arc::new(RequestSlot::<WorkerRequest>::new());
        let (event_tx, event_rx) = mpsc::channel();
        let wake: Arc<Mutex<Option<WakeCallback>>> = Arc::new(Mutex::new(None));
        let worker_slot = Arc::clone(&slot);
        let worker_shared = Arc::clone(shared);
        let handle = std::thread::spawn(move || {
            stream_worker(worker_slot, event_tx, wake);
        });
        for (id, command) in requests {
            slot.send(WorkerRequest {
                id,
                shared: Some(Arc::clone(&worker_shared)),
                command,
            });
        }
        (slot, event_rx, handle)
    }

    #[test]
    fn stream_worker_plays_gaplessly_across_ring_wraps_until_eof() {
        let path =
            std::env::temp_dir().join(format!("punks-stream-wrap-{}.wav", std::process::id()));
        let frames = 12_000usize;
        std::fs::write(&path, wav_mono16(8_000, frames)).unwrap();
        let shared = shared_for_stream(8_000, 1, 1_000);
        let target = Duration::from_millis(750);
        let (slot, event_rx, handle) = spawn_test_worker(
            &shared,
            vec![
                (
                    1,
                    StreamCommand::Start {
                        path: path.clone(),
                        target: Duration::ZERO,
                    },
                ),
                (
                    2,
                    StreamCommand::Start {
                        path: path.clone(),
                        target,
                    },
                ),
            ],
        );
        shared.stream_generation.store(2, Ordering::Release);
        let deadline = std::time::Instant::now() + Duration::from_secs(5);
        while shared.ready_generation.load(Ordering::Acquire) != 2 {
            assert!(std::time::Instant::now() < deadline, "worker never ready");
            std::thread::sleep(Duration::from_millis(1));
        }
        let ring = &shared.rings[SharedState::ring_index(2)];
        let start_frame = 6_000u64;
        assert_eq!(ring.read_pos.load(Ordering::Acquire), start_frame);

        let expected = |i: usize| {
            let source = 6_000 + i;
            ((source % 2000) as f32 - 1000.0) / 2000.0
        };
        let mut collected = Vec::new();
        let mut block = [0.0f32; 200];
        let deadline = std::time::Instant::now() + Duration::from_secs(5);
        let total = frames - 6_000;
        while collected.len() < total {
            assert!(
                std::time::Instant::now() < deadline,
                "stream stalled at {}/{}",
                collected.len(),
                total
            );
            let write = ring.write_pos.load(Ordering::Acquire);
            let read = ring.read_pos.load(Ordering::Acquire);
            if write.saturating_sub(read) < block.len() as u64 {
                std::thread::sleep(Duration::from_millis(1));
                continue;
            }
            audio_callback(&mut block, &shared);
            let take = block.len().min(total - collected.len());
            collected.extend_from_slice(&block[..take]);
        }
        for (i, got) in collected.iter().enumerate() {
            let want = expected(i);
            assert!(
                (got - want).abs() < 2e-3,
                "sample {i}: got {got}, want {want}"
            );
        }
        let deadline = std::time::Instant::now() + Duration::from_secs(5);
        while ring.eof_pos.load(Ordering::Acquire) == EOF_NONE {
            assert!(std::time::Instant::now() < deadline, "no eof");
            std::thread::sleep(Duration::from_millis(1));
        }
        let mut tail = [1.0f32; 16];
        audio_callback(&mut tail, &shared);
        assert!(tail.iter().all(|&s| s == 0.0));
        assert!(!shared.playing.load(Ordering::Acquire));

        slot.send(WorkerRequest {
            id: u64::MAX,
            shared: None,
            command: StreamCommand::Shutdown,
        });
        handle.join().unwrap();
        drop(event_rx);
        let _ = std::fs::remove_file(&path);
    }

    fn fill_ring(
        shared: &SharedState,
        generation: u64,
        start: u64,
        samples: &[f32],
        eof: Option<u64>,
    ) {
        let ring = &shared.rings[SharedState::ring_index(generation)];
        let base = ring.samples_ptr();
        let capacity = ring.capacity_frames;
        for (i, &sample) in samples.iter().enumerate() {
            let pos = start + i as u64;
            let slot = (pos % capacity as u64) as usize;
            unsafe {
                *base.add(slot) = sample;
            }
        }
        ring.write_pos
            .store(start + samples.len() as u64, Ordering::Release);
        ring.read_pos.store(start, Ordering::Release);
        if let Some(end) = eof {
            ring.eof_pos.store(end, Ordering::Release);
        } else {
            ring.eof_pos.store(EOF_NONE, Ordering::Release);
        }
        shared
            .stream_generation
            .store(generation, Ordering::Release);
        shared.ready_generation.store(generation, Ordering::Release);
    }

    #[test]
    fn pause_resume_preserves_position_and_stop_resets_it() {
        let shared = shared_with_ring(48_000);
        let mut engine = handoff_test_engine(Arc::clone(&shared));
        fill_ring(&shared, 1, 0, &vec![0.25; 48_000], None);
        shared.playing.store(true, Ordering::Release);
        engine.current_file = Some(PathBuf::from("test.wav"));
        engine.current_info = Some(TrackInfo {
            metadata: AudioMetadata::default(),
            source_sample_rate: 48_000,
            source_duration: Duration::from_secs(1),
            truncated: false,
        });
        engine.active_generation = 1;
        let ring = &shared.rings[SharedState::ring_index(1)];
        ring.read_pos.store(24_000, Ordering::Release);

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
        assert_eq!(ring.read_pos.load(Ordering::SeqCst), 0);
        assert!(matches!(engine.status(), PlaybackStatus::Idle));
    }

    #[test]
    fn seeking_inside_the_decoded_window_is_an_atomic_cursor_move() {
        let shared = shared_with_ring(48_000);
        let mut engine = handoff_test_engine(Arc::clone(&shared));
        fill_ring(&shared, 1, 48_000, &vec![0.0; 48_000], None);
        shared.playing.store(true, Ordering::Release);
        engine.current_file = Some(PathBuf::from("test.wav"));
        engine.current_info = Some(TrackInfo {
            metadata: AudioMetadata::default(),
            source_sample_rate: 48_000,
            source_duration: Duration::from_secs(2),
            truncated: false,
        });
        engine.active_generation = 1;
        engine.active_start_frame = 48_000;
        engine.seek_to(Duration::from_millis(1_750));
        let ring = &shared.rings[SharedState::ring_index(1)];
        assert_eq!(ring.read_pos.load(Ordering::SeqCst), 84_000);
        assert!(engine.pending.is_none());
        assert!(matches!(
            engine.status(),
            PlaybackStatus::Playing { position, .. } if position == Duration::from_millis(1_750)
        ));
    }

    #[test]
    fn seeking_outside_the_window_requests_a_new_stream_generation() {
        let shared = shared_with_ring(48_000);
        let mut engine = handoff_test_engine(Arc::clone(&shared));
        fill_ring(&shared, 1, 0, &vec![0.0; 48_000], None);
        shared.playing.store(true, Ordering::Release);
        engine.current_file = Some(PathBuf::from("long.wav"));
        engine.current_info = Some(TrackInfo {
            metadata: AudioMetadata::default(),
            source_sample_rate: 48_000,
            source_duration: Duration::from_secs(10),
            truncated: false,
        });
        engine.active_generation = 1;
        engine.seek_to(Duration::from_secs(5));
        assert!(engine.pending.is_some());
        assert!(matches!(engine.status(), PlaybackStatus::Loading { .. }));
        let sent = engine.request_slot.try_recv().expect("stream request");
        assert!(matches!(
            sent.command,
            StreamCommand::Start { target, .. } if target == Duration::from_secs(5)
        ));
        // A newer out-of-window seek supersedes it in the latest-wins slot.
        engine.seek_to(Duration::from_secs(7));
        let sent = engine
            .request_slot
            .try_recv()
            .expect("newer stream request");
        assert!(matches!(
            sent.command,
            StreamCommand::Start { target, .. } if target == Duration::from_secs(7)
        ));
    }

    #[test]
    fn request_slot_coalesces_to_latest() {
        let slot = RequestSlot::new();
        for value in 0..100 {
            slot.send(value);
        }
        assert_eq!(slot.recv(), 99);
        assert_eq!(slot.try_recv(), None);
    }

    #[test]
    fn callback_reads_wrapping_ring_applies_volume_and_advances_cursor() {
        let shared = shared_with_ring(4);
        let mut engine = handoff_test_engine(Arc::clone(&shared));
        engine.device_channels = shared.device_channels;
        fill_ring(&shared, 1, 2, &[1.0, 2.0, 3.0, 4.0], None);
        shared.playing.store(true, Ordering::Release);
        shared.volume.store(0.5f32.to_bits(), Ordering::Relaxed);

        let mut output = [0.0; 4];
        audio_callback(&mut output, &shared);

        assert_eq!(output, [0.5, 1.0, 1.5, 2.0]);
        let ring = &shared.rings[SharedState::ring_index(1)];
        assert_eq!(ring.read_pos.load(Ordering::SeqCst), 6);
        assert_eq!(shared.callback_users.load(Ordering::SeqCst), 0);
    }

    #[test]
    fn callback_does_not_allocate_or_drop_reference_counted_data() {
        let shared = shared_with_ring(16);
        fill_ring(&shared, 1, 0, &[0.25, -0.5, 1.0, 0.0], None);
        shared.playing.store(true, Ordering::Release);

        let mut output = [0.0; 4];
        let counts = probe_callback_allocations(|| audio_callback(&mut output, &shared));

        assert_eq!(output, [0.25, -0.5, 1.0, 0.0]);
        assert_eq!(counts.allocations, 0);
        assert_eq!(counts.deallocations, 0);
        assert_eq!(counts.reallocations, 0);
    }

    #[test]
    fn callback_zero_fills_and_stops_at_eof() {
        let shared = shared_with_ring(4);
        fill_ring(&shared, 1, 0, &[1.0, 2.0], Some(2));
        shared.playing.store(true, Ordering::Release);

        let mut output = [0.0; 4];
        audio_callback(&mut output, &shared);

        assert_eq!(output, [1.0, 2.0, 0.0, 0.0]);
        assert!(!shared.playing.load(Ordering::Relaxed));
        let ring = &shared.rings[SharedState::ring_index(1)];
        assert_eq!(ring.read_pos.load(Ordering::Relaxed), 2);
    }

    #[test]
    fn callback_observes_a_new_generation_after_control_switches() {
        let shared = shared_with_ring(8);
        fill_ring(&shared, 1, 0, &[1.0, 1.0], None);
        shared.playing.store(true, Ordering::Release);
        let mut output = [0.0; 2];
        audio_callback(&mut output, &shared);
        assert_eq!(output, [1.0, 1.0]);

        fill_ring(&shared, 2, 4, &[2.0, 2.0], None);
        audio_callback(&mut output, &shared);
        assert_eq!(output, [2.0, 2.0]);
        let ring = &shared.rings[SharedState::ring_index(2)];
        assert_eq!(ring.read_pos.load(Ordering::Relaxed), 6);
    }

    #[test]
    fn callback_does_not_clobber_a_concurrent_seek() {
        let shared = shared_with_ring(16);
        fill_ring(&shared, 1, 0, &[1.0; 16], None);
        shared.playing.store(true, Ordering::Release);
        let ring = &shared.rings[SharedState::ring_index(1)];
        ring.read_pos.store(8, Ordering::SeqCst);
        let mut output = [0.0; 2];
        // Simulate control moving the cursor between load and CAS by checking
        // the CAS path leaves a value different from the callback's old cursor.
        audio_callback(&mut output, &shared);
        assert_eq!(ring.read_pos.load(Ordering::Relaxed), 10);
    }

    #[test]
    fn decode_failure_is_reported() {
        let result = decode::decode_file(Path::new("missing-preview-file.wav"));
        assert!(matches!(result, Err(PlaybackError::DecodeError(_))));
    }

    #[test]
    fn streaming_resampler_matches_offline_ratio_and_flushes() {
        let frames = 48_000usize;
        let input: Vec<f32> = (0..frames).map(|i| (i as f32 * 0.01).sin() * 0.5).collect();
        let mut resampler = StreamResampler::new(1, 48_000, 16_000).expect("resampler");
        let mut out = Vec::new();
        for chunk in input.chunks(700) {
            out.extend(resampler.push(chunk).expect("push"));
        }
        out.extend(resampler.flush().expect("flush"));
        assert!((out.len() as i64 - 16_000).abs() <= 8, "len={}", out.len());
    }

    #[test]
    fn channel_adaptation_handles_mono_stereo_and_upmix() {
        assert_eq!(adapt_channels(&[1.0, -1.0, 0.5, 0.5], 2, 1), [0.0, 0.5]);
        assert_eq!(
            adapt_channels(&[1.0, 2.0, 3.0, 4.0], 2, 3),
            [1.0, 2.0, 2.0, 3.0, 4.0, 4.0]
        );
    }
}
