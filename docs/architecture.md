# Punks architecture

## Runtime boundaries

```text
Odin UI (Alicorn native host)
          │ commands / state / leased resources / wake sequence
          ▼
Punks-Caliber adapter (Rust)
          │
          ▼
Punks Core (Rust)
       ┌──┴──┐
       ▼     ▼
   Library  Audio
```

The Odin frontend owns layout, rendering, keyboard and pointer input, focus,
scroll position, and the cached state needed to draw its current view. It uses
Alicorn's procedural UI, keyed virtual lists, the AliKit Tree View for folder
navigation, native folder dialog, application waker, and host lifecycle.

Punks Core is a headless Rust library. It owns filesystem navigation, search,
selection, playback commands and state, configuration, and background work.
It does not depend on a GUI toolkit, Alicorn, or native window handles. The
Caliber adapter translates versioned commands and publishes a compact state summary with a
bounded entry window. It does not implement audio playback.

The backend returns a revision-scoped folder window; the frontend passes it to
AliKit as a flat visible-row window. AliKit owns row presentation, tree semantics,
focus, and keyboard traversal, while Punks requests missing ranges and maps row
activation back to a revision-checked `enter_folder` command. The UI never asks
the component to enumerate directories or own folder mutations.

`punks-audio` retains the existing decoders, resampling, playback engine,
metadata readers, and analysis routines. Playback keeps one persistent
container reader/codec/resampler per open file and streams the whole source
through a bounded ring (120 s look-ahead per device channel, fixed memory
independent of recording length). Seeking inside the buffered audio is an
atomic cursor move; seeking outside it asks the persistent decoder to seek and
refill, with latest-request-wins coalescing. The `decode_file` preview window
policy still applies to offline analysis, waveform/thumbnail work, and
audition when no output device exists; it no longer truncates playback.
`punks-library` retains the SQLite library and filesystem reconciliation
behavior. Filesystem scans, decoding, hashing, analysis, and database work
stay on Rust worker threads. The audio callback reads decoded ring frames and
does not call Caliber, the UI, or the database.

The Caliber application protocol is documented in
[`caliber-protocol.md`](caliber-protocol.md). SQLite compatibility and the
explicit handling of historical analysis results are documented in
[`database-migrations.md`](database-migrations.md).

## Similarity search

Search by sound is experimental. `punks-cli` and the desktop application use it.

```text
punks-cli, SampleBrowser ──▶ punks-core::similarity ──▶ linda          what to store, how to compare
                                     │
                                     ├──▶ punks-audio        decoding
                                     └──▶ punks-library      files, and .punks/similarity.db
```

- **Linda** takes decoded audio and returns representations, comparisons and a few
  measurements. It depends on nothing in Punks. Each recipe has a permanent profile
  id. See [its documents](https://github.com/Carnival-Science/Linda/blob/main/docs/README.md).
- **`similarity.db`** is separate from `library.db`. All of it can be recomputed, and
  the application reads every fact in the library at once, which thousands of blobs
  would slow down. Rows are keyed by file contents, so moves, renames and copies need
  no work, and a new profile id makes old rows obsolete.
- **Skipped files are remembered with the reason**, and tried again when the decoder
  improves.
- **A search** loads one method's representations and compares the query with every
  one, on all cores. Nothing approximate is involved.

For the desktop application, `SampleBrowser` runs searches on one worker that keeps
opened indexes and the last reference in memory. A search belongs to a tab and covers
its listing until it is closed, so the folder or text results are still there
afterwards. Starting another search leaves the current results up until it is done.
Indexing runs on its own worker, one library at a time, and answers the search that
was waiting for it, or repeats the one over the old index. Whether an index is behind
its folder is looked up on another worker, comparing file sizes and times with what
the library recorded and their contents with what the index holds.

`punks-bench` compares candidate methods using Linda's recipes, so what it measures is
what ships. See [`similarity-m0.md`](similarity-m0.md).

## Row thumbnails

`punks-core::thumbs` draws nothing; it gives each listed file a length and 48
levels. Two threads decode the files of the entry window as a stream
(`punks_audio::overview`), never on the control or UI thread, and stop at 30
seconds. Results stay in a memory cache of 4096 files, checked against size and
modification time when a window asks for them again, so a file changed while its
window stays up keeps its old shape until then. Nothing is written to disk: the
library's waveform cache holds a different resolution without the length. A
thumbnail spans its whole file, silence included; in similar results the length
column is still that of the sounding part.

## Current interface

The first native window supports opening a folder, navigating into and out of
directories, a bounded scrollable audio list, stable selection, filename
search, preview, stop, and seeking. It reports scan progress, playback state,
audio-device availability, and operation errors. The listening deck uses two
retained GPU layers for signed min/max peaks and the playhead, with direct
waveform seeking, zoom and pan, pause/resume, Stop, and volume. Tag and
metadata editing and a settings UI remain future work. Dragging a result out to
another application works on the Windows native host only.

The list uses 32 logical-pixel rows and the backend returns at most 128 entries
per immutable resource. The UI requests another window only when scrolling
reaches the returned range. Large directories therefore do not cross the
boundary as a complete list on every state update.

## Worker lifecycle and idle behavior

Caliber command handling and core state publication run on one Rust control
thread. The core owns and joins its background workers. When there is no
command or background completion, the control thread waits on a condition
variable. Playback status is refreshed at a bounded interval only while audio
is loading or playing. The Odin host has one blocking Caliber wake waiter; a
changed wake sequence invalidates the view. Shutdown stops and joins Rust work,
joins the Odin-owned waiter, then destroys the Caliber context.

## Build and platform coverage

The macOS arm64 build and frontend smoke runs are validated. The Windows x64
release executable also built and passed the no-audio end-to-end smoke on
2026-10-28 using SDL 3.4.2 on D3D12 and the pinned MSVC toolchain. Linux
remains unverified.
See the README for local prerequisites and commands.
