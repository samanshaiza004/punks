# Punks

Punks is a local audio browser built around its Rust audio and library code. The
standalone desktop frontend is written in Odin with Alicorn; Caliber connects
the frontend to the headless Rust application.

**Where it is going:** Punks is becoming a headless, local search engine for
sound, where you find samples by giving it another sound. The application and a
[command line](#search-by-sound-experimental) do this now, experimentally. Which
method is best is still being researched. See the [roadmap](docs/roadmap.md) and the
[research so far](docs/similarity-m0.md).

## What works today

The current interface opens a folder, navigates audio files, searches names,
selects files, and previews or stops playback. It reads WAV (including RF64 and
Broadcast Wave), AIFF, FLAC, MP3, and OGG through the existing Rust audio engine.
The workbench has per-tab browsing and search, a virtualized file table, and a
persistent waveform and listening deck. Folder navigation uses AliKit's
Tree View over revision-tagged backend windows; Punks still owns paging and
folder-entry commands.
Long-file previews remain bounded. Click or drag the signed waveform to seek;
Tab focuses it for arrow-key and Home/End seeking. Space pauses or resumes,
and Stop resets the position. Zoom the waveform with its controls or Ctrl+wheel,
and pan with the wheel. File, Sound and Selection fit the whole recording, the sound
without the silence around it, or a part selected with Shift and a drag, which is then
what plays. Skip trailing silence in the settings ends playback with the sound. Drop an audio file from your file
manager onto the window to audition it without changing the active browsing
folder. Drag a sound into another application to copy its file there: from its row,
its name in the deck, either side of a comparison, or its place on the map (Windows only;
Copy path in the right-click menu works everywhere). The gear, or Ctrl+comma, opens the
settings, which also list the shortcuts. Library tagging controls remain future work.

## Build

Initialize the pinned frontend and ABI dependencies:

```sh
git submodule update --init --recursive
```

Install a Rust toolchain, Odin `dev-2026-12`, and SDL3 3.4.20. Odin's bundled
shared wgpu-native library is required too, since Punks draws with WebGPU.
(`dev-2026-11` nightly `08539cd` also builds on Windows.) AliKit Tree View
ships in the pinned Alicorn submodule under `vendor/alicorn/kit/tree_view`.
On macOS, Alicorn
provides a verified Odin SDK bootstrap; give it a new destination directory:

```sh
brew install sdl3
sh vendor/alicorn/tools/setup_macos_odin.sh /path/to/odin-sdk
ODIN=/path/to/odin-sdk/odin ODIN_ROOT=/path/to/odin-sdk ./tools/build.sh
```

The compiler and `ODIN_ROOT` must point to the same SDK so Alicorn's macOS
AppKit bindings resolve. Set `SDL3_PREFIX` if SDL3 is installed outside
Homebrew's default location. The build creates
`target/debug/punks` and packages a macOS app at
`target/debug/punks-package/Punks.app`. Add `--release` to build optimized
artifacts.

On Windows x64, install a complete Odin distribution, Rust MSVC toolchain, and
Visual Studio Build Tools with the x64 C++ workload and Windows SDK. Build with:

    .\tools\build.ps1

Add `-Release` to build optimized artifacts. The helper builds the Caliber DLL and
Odin frontend, then stages a runnable folder at
`target/windows-x86_64/debug` (or `release`). Keep `punks.exe`, its DLLs and the
`licenses` folder together when you run or share the application. Pass `-Odin` if
the compiler is not available on PATH.

On macOS, install SDL3 3.4.20 and use `./tools/build.sh`. On Linux, install SDL3
development files and the system audio dependencies required by CPAL, then use
tools/build.sh. Linux remains unvalidated in this development environment.

## Run

Open the macOS app bundle, or launch the executable directly:

```sh
open target/debug/punks-package/Punks.app
target/debug/punks --folder /path/to/samples
```

`--no-audio` starts the browser without opening an audio device. `--no-settings`
neither restores nor saves the last session. `--renderer=sdl-gpu` uses Alicorn's
previous renderer, kept for comparison. `--search-delay=500` holds every search by
sound up for so many milliseconds, to look at what is shown meanwhile. `--trace` prints folder-opening events. `--folder`
opens a folder at launch; the Open Folder button uses the native folder picker.
Use the search field for filename search, Up/Down to change selection, Return
to enter a selected folder, and Space to toggle preview playback. Search is
debounced while typing. Escape clears it, after closing a search by sound. F marks
the selected sound as a favorite, as does the star in its row. Alt+Left and
Alt+Right go back and forward.

Filters narrows the list to a range of lengths, to some kinds of file, or both. It
applies to folders, favorites and filename searches, and stays on as you browse
until you clear it; folders are always listed. Lengths are read as they are
needed, so a large folder fills in from the top.

## Search by sound (experimental)

In the application, select a sound and press S, choose Find similar in the deck or
in the sound's right-click menu, or drop a file from outside onto the window. The map
opens at once with that sound (A) in the middle. Rings leave it while Punks searches, and
the matches appear around it; Escape turns back at any time. The
closest sounds in the library are listed beside a map of how sharply they start
and how long they fade; Up and Down, or a click on the map, audition them. The
map can also go by active duration, brightness or low end: press the name on an axis,
and watch each sound go to its new place.
With the keyboard on the map the arrows go to the sound that lies that way.
Hold Shift and draw around some of the sounds, or press N for those near B, and only they
are listed: step through them, mark them all as favorites, or drag them all out. Shift adds
more, Ctrl takes away, and Escape lists every match again.
The wheel goes in on a place and a drag on empty ground moves the map, which then stays where you put
it. An A or B outside what it shows is marked at its edge, on the line between the two;
press the mark to go there. Shift+F, A–B, or a double click on that line shows both, and
Fit, or 0, shows everything. The
sound you searched with (A) stays beside the chosen match (B); the A and B keys play
them. Use B as reference (R) searches again from there, and Back returns. Overall,
Attack and Tail choose what has to match. S again, or Escape, returns to the previous
list as you left it.

A lens puts the matches in the order you prefer: press Lens over the list, or L, and
lean them to darker or brighter, sharper or softer, a short or long tail, shorter or
longer, tonal or noisy, one hit or many. A little lean moves the closest matches a
little; a full one goes by that quality alone. The marks show where B stands among the
matches, and each row says why it is where it is. A sound not measured yet has no number
and comes last. At most leaves out longer ones. Kept keeps a lens for later searches,
and None lists the closest first again.

Beside the waveforms of A and B are their mean level and their peak in dB, before the
volume. A peak over 0 dB is marked, as it distorts at full volume.

A folder has to be indexed once before it can be searched, which the application
offers when it is needed. This creates a `.punks` folder there and does not change
your files. Sounds longer than 4 seconds can be played but not searched for or
found.

Punks notices files added, changed or removed since indexing when you open the
folder or search it, without opening them. Indexing again does only the new work;
results stay up meanwhile and are refreshed when it is done. The application
offers this as "Update index" beside its status line; `punks-cli rescan` does the
same.

The command line does the same and more:

```sh
cargo build --release -p punks-cli
target/release/punks-cli index ~/Samples
target/release/punks-cli status ~/Samples
target/release/punks-cli rescan ~/Samples
target/release/punks-cli search kick ~/Samples
target/release/punks-cli similar kick.wav
target/release/punks-cli similar song.wav --start 43.12 --duration 0.25 --type kick
target/release/punks-cli similar vocal.wav --compare-methods
target/release/punks-cli similar snare.wav --match attack
```

`index` adds the folder to a Punks library and analyzes sounds up to 4 seconds
long. Run it again, or as `rescan`, after adding files; it does only the new work. It reports
whatever it left out, and `--failures` lists files it could not decode. Search data
goes in `.punks/similarity.db`, which can be deleted and rebuilt.

`status` shows what the index holds, what it left out, how many files are new,
changed or removed since, and how much space the search data takes. `search` is
the application's search by file name, and needs no index. Both take `--json`.
Without a folder, `rescan` and `status` use the library around the current one.

The command line needs no Odin, Alicorn, SDL3, graphics or audio device, only
Rust (and on Linux the ALSA headers, which `punks-audio` links). Cargo loads the
whole workspace, so initialize `vendor/caliber` first:
`git submodule update --init vendor/caliber`.

`similar` leaves out the query and exact copies of it. `--json` is for programs.

When a search does well or badly, keep it. Repeat it with a judgement of the
numbered results, and `cases` will show where those sounds rank from then on:

```sh
target/release/punks-cli similar vocal.wav --good 2 --bad 1,3 --note "different voice"
target/release/punks-cli cases
```

Cases are kept in `.punks/search-cases.json`. Deleting that file loses them.

## Validate

On Windows, `./tools/build.ps1 -Release -TestUi` also runs the headless frontend
regressions for viewport filling, compact and expanded layouts, resizing, and
single-label result rows with accessible names.

`-Capture` builds in Alicorn's headless capture, which draws a real frame to a PNG
without opening a window:

```powershell
./tools/build.ps1 -Capture
./target/windows-x86_64/debug/punks.exe --no-settings --folder C:\Samples `
  --capture out/browse --size 1100x760 --wait-for "kick.wav" --click "kick.wav"
```

```sh
cargo fmt --all -- --check
cargo test --workspace
cargo clippy --workspace --all-targets -- -D warnings
./tools/build.sh
```

## Architecture

```text
Alicorn/Odin frontend
        │ versioned JSON commands, immutable resources, wakeups
        ▼
Punks-Caliber adapter
        ▼
Punks Core ────────┐
   │               │
Library          Audio
```

`punks-core` owns browsing, search, selection, playback control, configuration,
and worker lifecycle without depending on a GUI toolkit. `punks-library`
owns SQLite identities, metadata, tags, and analysis data. `punks-audio` owns
decoding, playback, resampling, waveform generation, and analysis. The Odin
frontend owns layout, focus, scrolling, and presentation state. The protocol,
resource lifetime, and shutdown rules are described in
[`docs/caliber-protocol.md`](docs/caliber-protocol.md).

`punks-cli` is a second client of `punks-core`, for searching by sound. The core
does this with `linda`, a library that measures and compares decoded audio and
knows nothing about Punks. `punks-bench` is a research tool for comparing similarity
algorithms, and nothing depends on it.

## Documentation

| document | covers |
|---|---|
| [Roadmap](docs/roadmap.md) | where Punks is going, milestones, open decisions |
| [Similarity research (M0)](docs/similarity-m0.md) | prior work, the benchmark, results so far, how to run it |
| [Architecture](docs/architecture.md) | crate boundaries, threads, worker lifecycle |
| [Caliber protocol](docs/caliber-protocol.md) | commands and resources between the app and the Rust core |
| [Database migrations](docs/database-migrations.md) | SQLite schema history and repair policy |
| [Waveform timeline](docs/waveform-timeline.md) | waveform rendering, zoom and seeking |

Dated investigations, kept as records:
[foundation audit](docs/foundation-audit.md),
[Alicorn UI audit](docs/alicorn-ui-audit.md),
[native folder dialog](docs/native-dialog-investigation.md),
[styling comparison](docs/research/punks-styling-consumer-comparison.md),
[Linda analysis library](https://github.com/Carnival-Science/Linda).

## License

[MIT](LICENSE)
