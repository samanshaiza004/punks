//! Opt-in stage timing for playback commands, decoding, device handoff and
//! first audible sample. Enabled when `PUNKS_AUDIO_TRACE` is set to anything
//! other than `0`/`false`. Lines go to stderr as
//! `punks_audio_trace t_us=<process micros> event=<name> ...`.
//!
//! Nothing here allocates or locks on the real-time audio callback path unless
//! tracing is enabled; the callback only stores a monotonic timestamp into
//! atomics owned by `SharedState`.

use std::fmt::Write as _;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::OnceLock;
use std::time::Instant;

struct TraceState {
    enabled: bool,
    start: Instant,
}

fn state() -> &'static TraceState {
    static STATE: OnceLock<TraceState> = OnceLock::new();
    STATE.get_or_init(|| {
        let enabled = std::env::var_os("PUNKS_AUDIO_TRACE")
            .map(|v| {
                let v = v.to_string_lossy();
                !v.is_empty() && v != "0" && !v.eq_ignore_ascii_case("false")
            })
            .unwrap_or(false);
        TraceState {
            enabled,
            start: Instant::now(),
        }
    })
}

static ENABLED: AtomicBool = AtomicBool::new(false);

/// Whether tracing is active. Cached in an atomic for the callback path.
pub fn enabled() -> bool {
    let state = state();
    ENABLED.store(state.enabled, Ordering::Relaxed);
    state.enabled
}

/// Cached tracing flag safe to read from the real-time callback (no OnceLock).
pub fn enabled_cached() -> bool {
    ENABLED.load(Ordering::Relaxed)
}

/// A monotonic timestamp in microseconds from the trace clock's origin.
pub fn now_us() -> u64 {
    state().start.elapsed().as_micros() as u64
}

/// Emit one structured trace line. Fields are key/value pairs rendered as
/// `key=value`; values must not contain spaces.
pub fn emit(event: &str, fields: &[(&str, String)]) {
    if !enabled() {
        return;
    }
    let mut line = String::with_capacity(96 + fields.len() * 24);
    let _ = write!(line, "punks_audio_trace t_us={} event={}", now_us(), event);
    for (key, value) in fields {
        let _ = write!(line, " {key}={value}");
    }
    eprintln!("{line}");
}

#[macro_export]
macro_rules! trace_event {
    ($event:expr $(, $key:ident = $value:expr)* $(,)?) => {
        if $crate::trace::enabled() {
            $crate::trace::emit(
                $event,
                &[$(($crate::__trace_key!($key), format!("{}", $value))),*],
            );
        }
    };
}

#[doc(hidden)]
#[macro_export]
macro_rules! __trace_key {
    ($key:ident) => {
        stringify!($key)
    };
}
