# Punks on the experimental WebGPU-default Alicorn pin

Status: founder-directed experiment branch `experiment/webgpu-default`, based on
`origin/main` at `ada6010` (2026-12-28). Worktree:
`C:\Users\saman\dev\punks-experiment`. Machine: Windows x64, NVIDIA GeForce RTX
2080 SUPER (D3D12), AudioBox USB 96 / USB Audio 2.0 present, Odin
`dev-2026-11-nightly:08539cd`.

This run feeds the Alicorn #337 merge decision and #211 by exercising Punks, a
real consumer, against the #337 experimental head
`b5893f4ab71881770d96d86318629eb32c1fdc15` (`experimental/webgpu-default`).
The production Punks checkout (`C:\Users\saman\dev\punks`) and `main` were not
touched.

## Pin and submodule resolution

- Punks `vendor/alicorn` pin moved from `23e9f9d9c7b881c09ec746bd40967bb88c0c67e8`
  to `b5893f4ab71881770d96d86318629eb32c1fdc15`.
- `b5893f4` is the head of `experimental/webgpu-default` on
  `Carnival-Science/Alicorn`. It was fetched into the submodule directly from
  `https://github.com/Carnival-Science/Alicorn.git` and checked out detached.
- **Submodule URL finding:** `origin/main`'s `.gitmodules` already points
  `vendor/alicorn` at `https://github.com/Carnival-Science/Alicorn.git` (changed
  in commit `5303921`, 2026-11-27), so no `.gitmodules` change is needed for a
  fresh clone. The archived `samanshaiza004/alicorn` URL survived only in this
  worktree's shared git config (`submodule.vendor/alicorn.url` in
  `.git/config`, cloned before the repoint). Existing checkouts and shared
  worktrees need `git submodule sync --recursive` (or the direct fetch used
  here) before `git submodule update --init`; real fresh consumers get the
  Carnival-Science URL. This is a consumer-clone migration note rather than a
  `.gitmodules` backlog item.
- `vendor/alicorn-kit` is a source snapshot of AliKit `tree_model` and
  `tree_view` (UPSTREAM.md pin `9ae03590d19689406647ed01c984af8dab7732b3`), not
  a submodule and carries no Alicorn test harness. It only consumes public
  runtime `alicorn:runtime` / `alicorn:ui` APIs and compiled unchanged against
  the flip; no flip or WGPU_SHARED staging change was required on the Punks
  side. The AliKit-wide test-harness finding in the #337 record remains an
  upstream AliKit item.

## Flip changes on this branch

1. `punks-standalone/odin/main.odin`
   - Removed `alicorn:ui/webgpu` and `alicorn:testui/capture/webgpu` imports and
     their explicit calls. Punks now calls ordinary `ui.run`; the flip makes it
     the WebGPU host by default. Punks passed only state, program, title and size
     to the old explicit call, so no WebGPU-memory or appearance option was
     lost.
   - `--renderer=sdl-gpu` keeps working without the build define: the window
     path calls `ui.run_sdl_gpu` and the capture path calls
     `alicorn:testui/capture/sdl_gpu`'s `use()`.
2. `tools/build.ps1`
   - Added `-Renderer` (`WebGPU` default, or `SDL_GPU`) using Alicorn's
     `Get-AlicornRendererArguments` / `Test-AlicornWgpuShared` helpers.
   - WebGPU passes `-define:WGPU_SHARED=true` and stages `wgpu_native.dll`
     (also for `-TestUi`). SDL_GPU passes
     `-define:ALICORN_RENDERER=sdl_gpu`, skips the shared define and staging,
     and removes any stale staged `wgpu_native.dll` from the output folder.
3. `punks-standalone/odin/stress.odin` (temporary acceptance harness on this
   branch only; production path does nothing unless `--stress=...` is passed)
   - Drives the app through its own Caliber command path for long playback,
     rapid 1,000-sample audition, repeated similarity searches, scrolling
     thumbnails, and zoom/pan playback. It prints machine-readable
     `punks_stress` lines with state and `alicorn.frame_stats_snapshot`
     counters so external scripts can sample process private bytes and the
     Core Audio session peak meter. In stress mode the program opts into
     `explicit_wake_updates` so harness timers do not manufacture idle frames.

## Validation

### Build, tests and smokes

| Check | Result |
| --- | --- |
| `cargo fmt --all -- --check` | PASS |
| `cargo test --workspace` | PASS (all workspace suites and doc-tests) |
| `cargo clippy --workspace --all-targets -- -D warnings` | PASS |
| `tools/build.ps1 -Odin C:\odin\odin.exe -Capture -TestUi` | PASS; 23 frontend UI tests pass; WebGPU D3D12 runtime staged. One intermediate run failed `test_program_finds_similar_sounds_to_a_dropped_file` with `never happened: results`; the same suite passed on the immediate retry and on later runs (timing-sensitive test, not reproducible as a flip regression). |
| `punks --no-settings --no-audio --folder <samples> --smoke` | PASS (`punks_smoke complete true audio false`) |
| `punks --no-settings --folder <samples> --smoke-audio` | PASS (`punks_smoke complete true audio true`) |
| `tools/build.ps1 -Renderer SDL_GPU -OutputDirectory target/sdl_gpu_plain` | PASS; output has only `punks.exe`, `SDL3.dll`, `punks_caliber.dll` (no `wgpu_native.dll`) |
| SDL_GPU binary `--smoke-audio` | PASS on retry after cmdlet captured output; first invocation failed the smoke idle-frame equality check (2 extra builds), retry completed `complete true` |
| `tools/build.ps1 -Renderer SDL_GPU -Capture` | FAIL link: `capture` package's WebGPU offscreen renderer still links static `vendor:wgpu` alongside static AccessKit, producing duplicate `rust_eh_personality`. Documented as an SDL_GPU-capture/tooling backlog item. |
| `python -m unittest discover tools` | PASS (4 tests) |
| `vendor/alicorn` full suite | Not run; this repo's recipe is cargo + `build.ps1 -TestUi` (the #337 record has the Alicorn suite results) |

### CLI retrieval comparison (pre/post flip)

Built `punks-cli` and ran against the generated 1,001-file fixture before and
after the flip. `search sample-00`, `search sample-0`, `search kick`,
`similar sample-0007.wav --limit 10`, `similar test-tone.wav --limit 10`, and
`status --json` were byte-identical pre/post; the post `index` analyzed 0 new
files against 1,001 already indexed sounds (pre: analyzed 1,001). Retrieval
results are unchanged.

### Headless design captures

`tools/design_review.py --scene all` on the baseline build (old pin `23e9f9d`,
explicit WebGPU) and after the flip (ordinary `ui.run` WebGPU default): both
produced 28/29 captures; the same scene `similar@360x720` failed identically in
both runs with `--click "Index sounds": Not_Hit_Testable` (a pre-existing
narrow-window capture issue, not renderer-related). Every successful capture
in both runs reports renderer `WebGPU, NVIDIA GeForce RTX 2080 SUPER` /
`WebGPU D3D12`.

Comparing before vs after with `design_review.py --compare`: 27 captures are
pixel-identical (0.0% changed, no tree changes). `first-launch@1100x760`
changed 0.661% because the baseline capture landed while the app still showed
"Starting backend…" and the after capture caught the settled "0 items" state;
`library@1920x1080` changed 0.229% with only late-arriving duration text
(`wake_pending` before true / after false). Neither difference is a renderer
output difference; both runs are WebGPU and the settled scenes match.

## Sustained consumer acceptance matrix

Generated collection: `punks-samples` now holds 1,001 WAVs (original 3 s tone
plus 1,000 small files with varying tone and duration 0.12–0.76 s); the long
playback fixture is a generated 30-minute (1,800 s) 22.05 kHz 16-bit mono WAV
in `punks-long`. Memory is process private bytes sampled externally every
30 s (or faster for short runs); audio is the Windows Core Audio session peak
meter for the Punks PID; geometry/uploads/builds/submits come from
`alicorn.frame_stats_snapshot` printed by the stress harness.

| Workload | Acceptance | Result |
| --- | --- | --- |
| 30 min continuous playback (30-min WAV) | Bounded memory (private bytes every 30 s), uninterrupted playback (position advances, no stalls) | **PARTIAL — bounded memory PASS, uninterrupted single play blocked by pre-existing 120 s preview policy.** A literal select+play of the 30-minute WAV stops at 120.01 s (`status=idle`, `natural_end=true`, `premature=true`, wall 126 s) because Punks/`punks-audio` decodes only the first 120 s of files longer than 120 s. A full 30-minute wall run using the harness's `longplay` mode (same Caliber select/play plus the app's own scrub `seek` at each 120 s window boundary, preserving playing state) completed `complete=true` over 1,849 s wall from play start (1,852.7 s from stress start): `last_position=1799.967` of 1800 s, 14 window seeks, in-window `max_stall_ms=116`, no premature end. Windows were not gapless: seek-to-resume gaps were 5.66 s cold start, 3.33–3.82 s for 12 boundaries, one 9.08 s outlier (total 56.1 s measured seek-to-resume, ~49 s wall beyond 1800 s source). Private bytes over the monitored 30 min: playing samples 356.7–374.1 MiB (working set 221.3–236.6 MiB), monotonically stepping up ~+17 MiB across the run in small steps correlated with seeks, with one transient 445.8 MiB sample at 963 s while the next 120 s decode overlapped the previous buffer before returning to 365.6 MiB. Audio session peak stayed nonzero throughout (0.37–0.567). GPU/resource counters were bounded: active nodes stayed ~95 (`nodes_created` 204 / `nodes_retired` 109), 4 geometry uploads, 1 shell surface update per playback frame, 53,286 builds / 107,299 submits over 1,850 s, and idle settle flat after completion. |
| Rapidly audition 1,000 samples (select/audition/stop via command path, including back-to-back bursts) | No delayed obsolete previews (playback state matches selected sample) | **PASS.** `complete=true`: 1,000 attempts (991 cycles because of 9 burst pairs), 0 misses, 0 stale previews, 0 selection mismatches; average match 36.2 ms, max 514.0 ms (burst). Private bytes 307.7–320.3 MiB (working 173.2–187.0 MiB); audio session peak held ~0.83 during playback; post-stop idle flat (all deltas 0). Counters: 2,869 builds, 4,609 GPU submits, 3,898 geometry/surface updates, 7,198 nodes created / 7,109 retired. |
| Scroll waveform thumbnails (virtual list over 1,001 files) | Responsive, bounded GPU resources | **PASS.** `complete=true`: 400 scroll steps over rows 0–989 and back; average frame 9.3 ms, max 16.4 ms. Private bytes 310.5–312.5 MiB (working 177.2–179.2 MiB). Thumbnails drawn peaked at 381 in this run (an earlier run measured a 514 transient at the cache's 512 clear boundary, then 16–66); bounded, never accumulating. 12,398 nodes created / 12,262 retired; 381 thumbnail uploads; 382 surface updates; 512 GPU submits; idle flat. |
| Repeated similarity searches ×50 (alternating all/attack/tail) | No accumulating geometry/textures; builds/uploads flat at idle | **PASS.** `complete=true`: 50 searches, average 23.8 ms, max 618 ms (cold start). Private bytes 311.7–318.0 MiB (working 177.4–183.5 MiB). Cumulative counters during the search phase: 103 builds, 103 GPU submits, 212 surface/geometry updates, 151 thumbnail uploads, 15 thumbnails drawn, 1,272 nodes created / 1,135 retired. After `close_similar` and settle: idle flat — 0 build/submit/surface/geometry deltas. |
| Zoom/pan during playback (30-min WAV playing, 300 zoom/pan steps over 15 s) | Accurate playhead, smooth | **PASS.** `complete=true`: 300 steps (zoom 1×–16× and pan), average frame 10.6 ms, max 16.1 ms. Playhead drawn fraction checked on 140 on-screen frames; maximum error 0.0020 (0.2% of the visible waveform). Playback advanced 5.110 s while zooming/panning. Private bytes 315.8–352.7 MiB, flat at 352.7 MiB once the full-source waveform loaded; audio session peak up to 0.567; 490 surface/geometry updates, 587 GPU submits; idle flat after stop. |
| Minimize while playing | Audio continues (session meter nonzero), presentation stops (frames flat) | **PASS.** Minimized 00:10:36.75 at position 10.6 s, restored 00:10:52.86 at position ≈26.6 s (continued 16 s while iconic). Audio session peak stayed nonzero (0.374–0.555 across minimized samples); position advanced 10.60 → 26.66 s; `gpu_submits` stayed exactly 757 across 8 samples (≈17 s), i.e. presentation stopped, and resumed after restore (808 → 928 → 1,168). Private bytes flat 353.4–353.5 MiB. Note `frames_built` (description passes) kept advancing because the harness invalidates on each backend playback publication; no GPU frame was presented while minimized. |
| Stop | Returns to idle, zero submits after settle | **PASS.** In both the 45 s playback and the 300-step zoom/pan runs, `stop` returned status `idle` with position 0; after settle the idle assertion reported `frames_delta=0 submits_delta=0 builds_delta=0 surface_delta=0 geo_delta=0 created_delta=0` (`flat=true`). |
| Headless design captures | Equivalent output through the default renderer | **PASS with known pre-existing narrow-width failure.** Baseline (old pin, explicit WebGPU) and post-flip (ordinary `ui.run` WebGPU default) both completed 28/29 scenes with the same `similar@360x720` `Index sounds` `Not_Hit_Testable` failure; every capture reported `WebGPU` on `NVIDIA GeForce RTX 2080 SUPER`. 27 scenes compared pixel-identical; `first-launch@1100x760` differed only because one capture caught "Starting backend…" before settle, and `library@1920x1080` only by late-arriving duration text. `tools/test_design_review.py` unit tests pass (4/4). |

### 30-minute playback memory curve (30 s monitor samples, condensed to ~60 s)

`elapsed` is seconds after the longplay process was attached at the first window
resume; `position` is source seconds (0–1800 s) from the harness log; private and
working bytes are MiB; `peak` is the maximum of four Core Audio session meter
queries over the sample. One loading-state sample at 963 s (445.8 MiB, position
reported 0 during `loading`) is omitted from this condensed playing table and
noted in the matrix row.

| elapsed (s) | position (s) | private MiB | working MiB | audio peak |
| ---: | ---: | ---: | ---: | ---: |
| 0 | 120.216 | 357.0 | 221.3 | 0.442 |
| 60 | 171.556 | 357.0 | 221.5 | 0.533 |
| 121 | 240.483 | 356.7 | 221.8 | 0.474 |
| 181 | 288.633 | 357.2 | 222.9 | 0.406 |
| 241 | 360.709 | 357.2 | 223.5 | 0.565 |
| 301 | 406.049 | 361.3 | 224.1 | 0.536 |
| 361 | 480.967 | 361.2 | 224.7 | 0.567 |
| 421 | 523.497 | 361.2 | 225.3 | 0.567 |
| 482 | 610.864 | 361.6 | 226.1 | 0.567 |
| 542 | 670.904 | 361.7 | 226.9 | 0.567 |
| 602 | 728.110 | 361.4 | 227.2 | 0.481 |
| 662 | 788.130 | 361.8 | 227.8 | 0.543 |
| 722 | 845.048 | 365.5 | 228.2 | 0.561 |
| 782 | 905.088 | 366.9 | 229.1 | 0.527 |
| 842 | 962.425 | 366.1 | 229.7 | 0.567 |
| 903 | 1022.465 | 366.0 | 230.3 | 0.567 |
| 993 | 1109.701 | 365.6 | 231.1 | 0.566 |
| 1053 | 1169.721 | 366.1 | 232.0 | 0.567 |
| 1113 | 1227.049 | 365.8 | 232.4 | 0.549 |
| 1174 | 1287.079 | 370.7 | 233.3 | 0.567 |
| 1234 | 1344.466 | 369.9 | 233.4 | 0.426 |
| 1294 | 1404.486 | 369.9 | 234.0 | 0.488 |
| 1354 | 1461.832 | 370.0 | 234.5 | 0.481 |
| 1414 | 1521.822 | 370.3 | 235.4 | 0.409 |
| 1474 | 1573.500 | 369.9 | 235.6 | 0.509 |
| 1534 | 1633.540 | 370.1 | 236.6 | 0.426 |
| 1595 | 1690.937 | 372.6 | 231.7 | 0.567 |
| 1655 | 1750.947 | 373.2 | 232.7 | 0.547 |

Full raw CSV and logs were kept under
`%TEMP%\opencode\punks-exp-out\` (`long30c_monitor.csv`, `long30c.log`,
`long30.log` for the single-play 120 s stop).

## Findings and backlog

1. **Submodule clone URL:** `.gitmodules` is already repaired on `main`
   (`5303921`); stale worktrees/clones need `git submodule sync --recursive`.
   Fresh clones fetch `b5893f4` from Carnival-Science/Alicorn.
2. **SDL_GPU normal build and smoke:** works from the flipped tree; skips
   staging `wgpu_native.dll`. The first `--smoke-audio` run hit the smoke idle
   equality assertion (extra idle frames), while the retry passed; worth
   watching as an SDL_GPU host/idle-timing observation, not a blocker for the
   WebGPU default.
3. **SDL_GPU capture build:** `-Renderer SDL_GPU -Capture` collides static
   `vendor:wgpu` (pulled by the capture package's WebGPU offscreen renderer)
   with static AccessKit (`rust_eh_personality`). A renderer-aware capture
   import/package selection (or shared AccessKit linkage) is needed if Punks
   wants SDL_GPU design-review captures without the shared wgpu runtime. The
   normal SDL_GPU override build has no such issue.
4. **AliKit snapshot:** no change needed for this consumer; upstream AliKit's
   own test harness WGPU_SHARED staging item from #337 remains separate.
5. **Long-file preview policy stops single play at 120 s (pre-existing, not
   WebGPU):** Punks/`punks-audio` intentionally decodes only the first 120 s of
   a file longer than 120 s (`PREVIEW_THRESHOLD` / `PREVIEW_WINDOW`), and a
   literal `select` + play of the 30-minute WAV reaches `idle` at 120.01 s.
   The stress harness therefore spans the full 30 minutes by issuing the app's
   own scrub seek to the next 120 s window shortly before each window ends;
   that preserves playing state but incurs a decode/loading gap at each of the
   14 boundaries (recorded below). If the founder's matrix requires a gapless
   30-minute single play, Punks needs a streaming/next-window prefetch change
   independent of the Alicorn renderer choice; the memory curve from the
   full 30-minute wall run is still valid evidence for WebGPU memory bounds.
6. **Stress harness is experiment-only:** temporary instrumentation in
   `stress.odin` and `--stress=...` flags should not land in production Punks;
   the test cases and generated fixture are recorded here so they can be
   rerun against a later Alicorn candidate.
