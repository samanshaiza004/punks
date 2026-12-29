# Playback seek latency: attribution and streaming fix

Status: founder-directed investigation on branch `research/playback-seek-latency`
(based on `experiment/webgpu-default` at `313f618`, which is based on
`origin/main` `ada6010`). Worktree:
`C:\Users\saman\dev\punks-playback`. Machine: Windows x64, cargo/rustc 1.98.1,
Odin `dev-2026-11-nightly:08539cd`; default CPAL output device reported 48 kHz
stereo in the baseline probe session and 44.1 kHz stereo in the validation
session (the AudioBox USB device's default changes with the Windows shared-mode
mix format). All timings below state the profile and device rate.

Related tracker context: Alicorn #211 (WebGPU desktop acceptance) carries the
Punks consumer validation comment that first reported the 3.3–3.8 s scrub
resume gaps and the 120 s preview stop; Punks issues #17 (audio device,
audition policy) and #11 (waveform seeks) are the closest Punks tracker
items. This is a Rust `punks-audio` change independent of the renderer
migration.

## Baseline architecture

`Punks UI (Odin)` sends a JSON `Command` through Caliber (`punks_dispatch`)
to one `punks-caliber` control thread. `op=seek` calls
`SampleBrowser::seek_to` -> `PlaybackEngine::seek_to`.

`PlaybackEngine` (before this work) had one persistent CPAL output stream and
one persistent decode worker fed by a latest-wins `RequestSlot`. Its unit of
playback memory was a `PreparedAudio` holding a whole resampled window:

- `decode_file` decoded at most the first 120 s of any file longer than 120 s
  (`PREVIEW_THRESHOLD` / `PREVIEW_WINDOW` in `decode.rs`), using Symphonia
  (WAV/PCM, FLAC, MP3, Ogg Vorbis, AIFF/ADPCM, RF64, Ogg-in-WAV).
- `seek_to` inside the loaded window stored the cursor atomic directly.
- `seek_to` outside it stopped the active buffer, queued
  `DecodeRequest::Window { path, start }`, and the worker called
  `decode_window(path, start, 120s)` -> `compute_peaks` -> channel adapt ->
  `resample::resample` (rubato `FftFixedIn`) over the **entire 120 s window**
  before the control thread published the new buffer. The CPAL stream was
  never torn down or rebuilt.
- The 120 s preview was per playback buffer; at its end the callback zero-filled
  and set `playing=false`, so a long single play went `idle` at 120 s. The
  previous acceptance run's `longplay` harness worked around this with a
  window seek every 120 s.

## Instrumentation (added before choosing the fix)

`PUNKS_AUDIO_TRACE=1` (anything except `0`/`false`) emits structured lines to
stderr: `punks_audio_trace t_us=<process micros> event=<name> key=value ...`.
The real-time callback only stores microsecond timestamps into atomics when
tracing is enabled; it never formats or locks. Events cover:

- `caliber.command` (op, request_id, seconds, apply duration) — bridge/command
  latency.
- `command` (play/seek, target, in_window), `worker.start`,
  `worker.recv`, `worker.stream_reset`, `worker.ready`, `worker.eof`.
- `stream.open`, `stream.seek`, `decoder.open`, `decoder.init`,
  `decoder.seek`, `decoder.pcm`, `prepare.decode`, `prepare.peaks`,
  `prepare.channels`, `prepare.resample`, `prepare.total` — file open,
  decoder init, seek positioning, decode, peaks, channel adapt, resampling.
- `control.result`, `control.ready`, `first_sample`,
  `command.first_sample` — publish and time until the first audio callback
  actually reads samples after the command (device write/first audible
  sample proxy; the callback runs in the CPAL audio thread).

The baseline Rust probe is `crates/punks-audio/examples/playback_probe.rs`
(plays the 30-minute fixture, seeks outside the 120 s window, then scrubs);
the app-level probe is the temporary `--stress=scrub` mode added to
`punks-standalone/odin/stress.odin`. Fixtures:
`%TEMP%\opencode\punks-long\long-30min.wav` (1800 s, 22.05 kHz, 16-bit mono)
and `%TEMP%\opencode\punks-samples` (1,001 small WAVs).

## Baseline stage attribution

### Where the 3.3–3.8 s went (debug build, the reported finding)

Measured on `long-30min.wav`, device 48 kHz stereo, debug `punks_caliber.dll`
(the experiment build). One from-start play:

| Stage | Time | Share |
| --- | ---: | ---: |
| `read_header_prefix` + probe + decoder init | 0.3 ms | <0.01% |
| decode 120 s (WAV -> f32) | 389.7 ms | 10.6% |
| peaks (512 buckets) | 39.1 ms | 1.1% |
| channel adapt mono -> stereo | 82.7 ms | 2.3% |
| rubato resample 22.05 k -> 48 k stereo (120 s) | 3088.4 ms | 84.3% |
| **prepare total** | **3663.7 ms** | **100%** |

Seek outside the loaded window (e.g. target 120.25 s) under the same debug
build:

| Stage | Time | Share |
| --- | ---: | ---: |
| header prefix | 0.28 ms | <0.01% |
| probe format + decoder init | ~0.03 ms | <0.01% |
| symphonia `seek(Accurate)` | 0.012 ms | <0.01% |
| decode 120 s | 1399.8 ms (other seeks 461–960 ms) | 29.8% |
| peaks | 38.2 ms | 0.8% |
| channel adapt | 83.4 ms | 1.8% |
| rubato resample 120 s stereo | 3105.3 ms | 66.2% |
| **worker/engine total** | **4691.0 ms** (other seeks 3696–4253 ms) | **100%** |

Control polling + publish + first callback added ~1–6 ms (the release probe
measured `since_publish_us` 3.9 ms; the app harness's 250 ms Play heartbeat
added up to ~250 ms of UI observation latency, not audio latency). In the app,
the 3.33–3.82 s gaps match `resample(3.1 s) + decode(0.45–1.4 s) + peaks/adapt
(0.12 s)`; the 5.66 s cold boundary includes the cold file-cache/allocator
first pass; the 9.08 s outlier is consistent with the same deoptimized
resample/decode path under CPU/IO contention from the concurrent full-source
waveform scan and the 445.8 MiB buffer overlap recorded in the experiment
(debug per-window decode alone varied 3x: 0.46–1.40 s).

### Baseline release build is still borderline

Same probe with `--release`, device 48 kHz stereo:

| Stage | Play | Out-of-window seek |
| --- | ---: | ---: |
| decode 120 s | 11.1 ms | 10.9–11.8 ms |
| peaks | 3.7 ms | 3.5–3.7 ms |
| channel adapt | 5.7 ms | 5.7–6.7 ms |
| rubato resample 120 s stereo | 65.8 ms | 65.0–74.1 ms |
| **prepare total** | **86.4 ms** | **85.6–96.4 ms** |

Resampling is still ~75–80% of the cost. Engine total plus control/device
handoff was 85–102 ms, i.e. not reliably under the 100 ms out-of-window target,
and the 3.3–3.8 s debug finding is a real per-seek full-window preparation
cost, not the renderer or UI.

### Candidates ruled out by the measurements

- **Symphonia reopen / no seek index:** `decoder.open` is ~7–37 µs and
  `format.seek(Accurate)` is 7–17 µs on this WAV; the window decode starts at
  the requested position. Opening/probing is not the gap.
- **CPAL stream teardown/rebuild:** the stream is created once in
  `PlaybackEngine::new`; seek only changes `playing` and publishes a new
  buffer. Device callback latency after publish was ~3.9 ms in release.
- **Caliber bridge / frontend round trip:** `caliber.command` apply duration
  for `seek` is 12–45 µs; engine command receipt is immediate after that.
  The control thread wake/poll accounts for milliseconds, not seconds.
- **120 s preview policy forcing stop+start:** the policy ends a single play at
  120 s, but every scrub seek in `longplay` was an explicit out-of-window
  `decode_window` (the 120 s policy did not add a hidden stop/start). It did
  cause the artificial chained-seek workaround and the 30-minute single-play
  failure, so both are addressed below.
- **Device stall:** the audio callback kept running and the session meter
  stayed nonzero; the gap is worker preparation before the new buffer is
  published (old buffer was already silenced at seek start).

## Fix: persistent streaming decoder + bounded ring

Implemented in `crates/punks-audio` (no renderer or Odin UI changes):

1. **Persistent `StreamSource`** (`decode.rs`): one probed `FormatReader`,
   `codec::Decoder` and source metadata per open file. `seek()` calls
   `format.seek(SeekMode::Accurate, ...)` and `decoder.reset()` on the existing
   reader/decoder; no reopen, no full-window decode-to-seek. RF64 (whose
   synthesized stream is forward-only) rebuilds only its stream at the target
   frame; Ogg-in-WAV now uses a seekable `WindowedFile` over the `data` byte
   range instead of reading the whole file into memory. `next_block()` yields
   source-rate interleaved packets as the codec produces them.
2. **Bounded look-ahead ring** (`PlaybackEngine`): two fixed rings of
   `STREAM_CAPACITY = 120 s` at the device channel layout (two rings alternate
   by generation parity so the worker can fill the next stream while the
   callback finishes the previous one; the callback tracks
   `callback_ring` so a ring is never reused while still read). Memory is
   `2 * 120 s * device_rate * channels * 4 bytes`, e.g. **84.7 MiB at 44.1 kHz
   stereo / 92.2 MiB at 48 kHz stereo**, independent of recording duration.
   The old playback LRU cache of whole-file `PreparedAudio` was removed
   (it could retain ten files up to 120 s each); `decode_file` preview
   buffers remain only for non-playback paths and are bounded by the 120 s
   preview policy.
3. **Fast first chunk + streaming resampler:** the worker seeks, skips frames
   between the codec's packet-aligned seek result and the exact target frame,
   and feeds a persistent rubato `FftFixedIn` in 256-source-frame chunks;
   it writes the first output chunk into the ring and sets
   `ready_generation` immediately instead of preparing the entire 120 s
   window. Remaining audio is decoded/resampled asynchronously up to the ring
   capacity, then the worker sleeps until playback frees space. Peak/axis
   snapshots are published only at Ready, a few milestone fills, and EOF.
   The resampler is reset on seek; its tail flush is trimmed to the exact
   source-duration ratio so the streamed end matches the source length.
4. **Atomic in-window seek:** if the target frame is inside the buffered
   range `[max(stream_start, write_pos - capacity), write_pos)`, `seek_to`
   stores `read_pos` (and the playing flag) atomically with no worker round
   trip. The callback advances `read_pos` with `compare_exchange`, so a
   concurrent control seek wins and is not clobbered by an in-flight buffer.
5. **Latest-requested-wins:** the single persistent worker polls the
   latest-wins `RequestSlot` (`try_recv`) between packets, while waiting for
   ring space, and while waiting for a ring release; a newer `Start` aborts the
   in-flight prepare and its superseded result is never published. Rapid
   scrub bursts therefore settle on the latest target.
6. **Whole-source continuous playback (120 s policy decision):** live playback
   no longer calls `decode_file` / `decode_window` and is not truncated at
   120 s; it streams through EOF and transitions to `Idle` at the real end.
   `decode_file`'s 120 s preview remains intentionally for offline analysis,
   similarity queries, waveform/thumbnail computation and the no-output-device
   audition path (`TrackInfo.truncated` stays true there, so the existing
   no-device tests are unchanged). No `punks-core` policy flag was needed:
   the engine simply plays the whole stream. `TrackInfo.truncated` is `false`
   for streamed playback. The experiment's `longplay` window-seek harness is
   no longer required for a 30-minute single play.

## Post-fix validation

All release measurements use `tools/build.ps1 -Release` and the final
`target/playback-release` build unless noted. `--stress=scrub` adds an
in-window phase (100 seeks 2 s ahead inside the 120 s ring, after a 1.2 s fill
wait), an out-of-window phase (50 seeks alternating 500–653 s / 1400–1553 s),
and a 24-seek rapid burst; latencies are command send -> visible state
position/status via the app's Caliber path, with a 2 ms scrub heartbeat.

### Acceptance targets

| Interaction | Target | Post-fix result (release, final build) | Verdict |
| --- | --- | --- | --- |
| Audition ordinary one-shot (1,000 distinct samples) | < 50 ms P95 | avg 4.1 ms, P50 5.8 ms, **P95 6.4 ms**, max 45.6 ms; 0 misses, 0 stale previews, 0 mismatches | PASS |
| Seek within decoded audio (100 seeks) | < 20 ms P95 | **P95 6.32 ms**, P50 6.04 ms, max 6.45 ms (harness command -> visible state); engine trace command -> first audio callback P95 5.9 ms, max 64.7 ms (one OS/UI scheduling outlier); 100/100 true in-window atomic moves | PASS |
| Seek outside decoded window, local SSD (50 seeks) | < 100 ms P95 | **P95 6.25 ms**, P50 6.04 ms, max 6.32 ms (harness); engine trace command -> first sample P95 5.9 ms | PASS |
| Rapid scrubbing (24 seeks back-to-back, latest wins) | Latest requested position wins | settled at final target 139.0 s in 12.0 ms; `latest_ok=true`, 0 errors | PASS |
| Continuous playback (30-min WAV, single play) | 30 min without artificial interruption | `complete=true`, elapsed 1,802.74 s, `natural_end=true`, `premature=false`, `last_position=1799.950/1800 s`, `window_seeks=0`, `max_stall_ms=901` (UI sampling gap; no audio stop), worker decoded exact 79,380,000 frames = 1800 s at 44.1 kHz, no errors | PASS |
| Memory | Bounded independently of recording length | fixed 2 x 120 s rings = 84.7 MiB at 44.1 kHz stereo (92.2 MiB at 48 kHz) + bounded packet/peak scratch; no playback LRU; 30-min private bytes 390.4–412.7 MiB, working set 211.8–230.4 MiB (basis + drift below) | PASS |

Debug build (final build, same 44.1 kHz stereo session, 4 s fill wait) also
passed the scrub harness: in-window P95 7.09 ms (max 80.01 ms), out-of-window
P95 13.10 ms (max 133.67 ms, one scheduling outlier), rapid scrub settle
9.2 ms, latest wins, 0 errors; engine trace command -> first sample P95
11.9 ms, max 12.6 ms. The fix removes the multi-second debug gap even without
optimized rubato code, because the first chunk is only ~0.3 s of source
instead of 120 s and only a small initial slice is resampled before publish.

### Instrumented seek breakdown after the fix

Release `--stress=scrub` trace (44.1 kHz stereo), representative out-of-window
seek from 94 s to 11 s: `caliber.command` apply 15 µs; `worker.start` ->
`stream.seek` 8 µs -> `worker.stream_reset` 23 µs -> `worker.ready` 60 µs;
command to worker ready ~126 µs; `control.ready` ~137 µs; first audio callback
reads new samples ~1–12 ms later (device buffer cadence). Across the final
scrub run the engine trace's command -> first audio callback samples had P95
5.9 ms (release; 79 sampled commands) and 11.9 ms (debug; 68 sampled
commands). For a 120 s window the old path took 86–96 ms of preparation in
release (3.7–4.7 s in debug); the streaming path prepares one 256-frame source
chunk first and decodes/resamples the rest in the background.

### Long 30-minute playback and memory

Single `--stress=play` on `long-30min.wav` (release, 44.1 kHz stereo device,
30-min wall run): `complete=true`, `elapsed_ms=1802740`, `natural_end=true`,
`premature=false`, `last_position=1799.950` of 1800 s, `window_seeks=0`,
`max_gap_ms=0`, `max_stall_ms=901` (one UI position-sampling gap; the audio
stream itself ran to the natural end), `geometry_uploads=6`, active nodes
~105. The audio worker logged `worker.eof gen=1 frames=79380000
duration_s=1800` (exactly 1800 s at 44.1 kHz) and the trace shows the initial
command -> `worker.ready` in ~2 ms and first callback 3.0 ms after ready.
There were no artificial interruption seeks and no playback errors.

Memory during that run (60 samples, every 30 s; private / working set):
minimum 390.4 / 211.8 MiB at 30 s, maximum 412.7 / 230.4 MiB at 1801 s;
private steps +22.3 MiB over 30 minutes, matching the pre-existing
non-engine drift seen in the baseline longplay run (+17 MiB over 30 minutes)
and far below a duration-proportional decode (a 30-minute stereo/48 kHz f32
buffer would be ~635 MiB; the source PCM alone is 79 MB). The engine's own
allocation is the two fixed rings (84.7 MiB at 44.1 kHz stereo) plus small
packet/peak scratch; nothing scales with recording duration. The baseline's
356.7–374.1 MiB plus 445.8 MiB transient overlap is replaced by a flatter
390–413 MiB with no overlap spike; the higher floor is the second ring that
allows overlap-free seek handoff.

### Tests and checks

- `cargo fmt --all -- --check` — PASS
- `cargo test --workspace` — PASS (all workspace suites, including new
  `streaming_source_decodes_seeks_and_reuses_the_decoder` and
  `stream_worker_plays_gaplessly_across_ring_wraps_until_eof`)
- `cargo clippy --workspace --all-targets -- -D warnings` — PASS
- `tools/build.ps1 -Release -Odin C:\odin\odin.exe` — PASS
- `punks --no-settings --no-audio --folder punks-samples --smoke` — PASS
  (`punks_smoke complete true audio false`)
- `punks --no-settings --folder punks-samples --smoke-audio` — PASS
  (`punks_smoke complete true audio true`)
- `punks --no-settings --folder punks-long --stress=scrub --stress-count=50`
  — PASS (release and debug; results above)
- `punks --no-settings --folder punks-samples --stress=audition --stress-count=1000`
  — PASS
- `punks --no-settings --folder punks-long --stress=play` — PASS (30-minute
  single play)

Temporary artifacts/logs from the baseline and post-fix runs are under
`%TEMP%\opencode\punks-exp-out\` (`baseline-seek-debug.log`,
`baseline-seek-release.log`, `scrub-*-fixed*.log`, `scrub-release-final.log`,
`scrub-debug-final.log`, `audition-release-fixed.log`,
`audition-release-final.log`, `long30-release-fixed.log`,
`long30-release-fixed.log.err`, `long30-release-fixed-monitor.csv`).

## Commits and push

Commits on `research/playback-seek-latency`, pushed to
`origin/research/playback-seek-latency` (never `main`):

1. `77f68ca` Instrument audio decode, seek and device handoff stages behind
   `PUNKS_AUDIO_TRACE` (includes the Rust probe example).
2. `e12b656` Stream playback through a bounded ring with a persistent decoder
   (core fix, `StreamSource`, ring, resampler, tests, architecture doc).
3. The final research commit on the branch adds this record and the temporary
   `--stress=scrub` / latency-percentile harness changes; its hash is the
   branch head reported with the push.
