# Punks Caliber protocol

The application protocol is version 1 and uses UTF-8 JSON. The Caliber C ABI
remains the boundary for command copying, state publication, immutable
resources, leases, resource retirement, and wakeups. The Odin frontend does
not call the core directly.

## Limits

| Item | Limit |
| --- | ---: |
| Command payload | 16 KiB |
| State publication | 64 KiB |
| Entry resource | 1 MiB |
| Live Caliber resources | 12 |
| Waveform resource | 64 KiB / 512 peak pairs |
| Pending commands | 64 |
| Rows in a requested window | 128 |
| Path field | 4 KiB |
| Search query | 1 KiB |
| Asset identity | 8 KiB |

The adapter reduces the returned row count if JSON escaping makes a resource
larger than its byte limit. It never publishes a full unbounded directory in
one resource.

## Commands

Each command carries `v: 1` and an `op` string. Optional fields default to
empty values or zero. Unknown fields and unsupported protocol versions are
rejected.

| Operation | Fields | Behavior |
| --- | --- | --- |
| `open` | `path` | Open a directory. |
| `up` | — | Navigate to the parent directory. |
| `breadcrumb` | `index` | Navigate to a visible ancestor in the active tab's breadcrumb history. |
| `select` | `id`, `index`, `listing_revision`, `audition`, optional `seconds` | Select an entry and optionally preview it, from `seconds` on. |
| `enter` | `id`, `index`, `listing_revision`, `audition` | Enter a result row directory, or select a file. |
| `enter_folder` | `id`, `index`, `listing_revision` | Enter a direct child folder from the navigation sidebar, including during search. |
| `step` | `delta`, `audition` | Move selection by one or more rows. |
| `play` / `pause` / `resume` / `stop` | — | Start the selected preview, pause/resume in place, or stop and reset. |
| `volume` | `value` | Set a finite gain from 0 to 1. |
| `seek` | `seconds`, optional `waveform`, `path` | Seek in source time while preserving playing/paused state. The frontend supplies the waveform resource handle and source path; a stale handle or changed source is rejected. |
| `play_selection` | `path`, `min_seconds`, `max_seconds` | Play, and repeat, only that part of the file in the deck. Both 0 plays all of it again. Refused when `path` is not in the deck. Another file drops it. |
| `search` | `query` | Search filenames; an empty query clears search. |
| `filter` | `kinds`, `min_seconds`, `max_seconds` | Narrow the active tab's listing to files with these extensions and lengths, from the minimum and below the maximum. No kinds keeps all; a maximum of 0 is no limit. Without fields, everything is listed again. |
| `window` | `offset`, `listing_revision` | Request a bounded window for the current listing revision. |
| `folder_window` | `offset`, `listing_revision` | Request a bounded window of direct child folders for the active directory. |
| `tab_new` | — | Open a tab at the current directory. |
| `tab_close` | `tab_id` | Close a tab by its session-stable identity. One tab always remains open. |
| `tab_switch` | `tab_id` | Activate a tab by its session-stable identity. |
| `tab_reorder` | `tab_id`, `tab_target_id`, `after` | Move a tab before or after another tab without changing its identity. |
| `create_library` | — | Initialize the library at the current location. |
| `find_similar` | `path`, `part`, `seconds` | List the library's sounds closest to an audio file. `part` is `all` (default), `attack` or `tail`. An empty `path` keeps the current reference. `seconds` holds the search up for that long, for tests and captures. |
| `similar_back` / `similar_forward` | — | Search again with the sound searched with before, or after, this one. |
| `back` / `forward` | — | Return to the folder shown before, or after, this one. |
| `show_favorites` / `close_favorites` | — | List the favorites in place of the folder, or return to it. |
| `favorite` | `path`, `after` | Mark a sound as a favorite, or with `after` false remove the mark. |
| `pick` | `picks`, `listing_revision`, `path` | List only these of the similar sounds, by their `rank` on the map, or without any all of them again, and select the file `path` if given. They stay while the same reference is ranked another way. |
| `choose` | `index`, `id`, `listing_revision`, `audition` | Select a similar sound by its `rank`. One that is not listed lists all of them again. |
| `lens` | `lens` | Order the similar sounds by a lens: `brightness`, `attack`, `tail`, `length`, `noise` and `hits`, each from -1 (least first) to 1 (most first), and `longest_ms`, above which none is listed unless it is 0. All at 0 is closest first. What is selected stays so. It stays until the search is closed. |
| `keep_lens` | `lens`, `after` | Keep a lens for later searches, in place of one that leans the same way, or keep it no longer. |
| `favorite_picked` | `after` | Mark all of those picked as favorites, or remove the marks. |
| `close_similar` | — | Return to the listing the search covered. |
| `reveal` | `path` | Open the folder of a file with the file selected. |
| `settings` | `settings` | Replace and save the person's settings: `restore_session`, `density` (`compact`, `comfortable`, `spacious`), `reduce_motion`, `preview_on_click`, `preview_on_keys`, `loop_preview`, `skip_silence`, `show_waveforms`, `show_size`, `spread_map`, `always_on_top`. The state publishes them as `settings`. |
| `index_report` | `after` | Read what the index of the current library holds into `indexing.report`, also when it was made earlier. With `after`, the report also lists the files that could not be read. |
| `index_sounds` | — | Prepare the current library for `find_similar`, creating it if needed, or bring its index up to date. |

Every command may include `tab_id`. Commands targeting the active browsing view
are rejected when that ID no longer names the active tab. This prevents delayed
frontend actions from applying to another tab after a switch. Tab IDs are
session-local and are not persisted.

Selection and window requests include the listing revision. The adapter checks
the revision and asset identity before using an index; stale or mismatched
requests become visible state errors and do not select a different file.

## State and resources

The state publication has `v: 1`, `ready`, `directory`, `can_navigate_up`, `query`, `searching`,
`listing_revision`, `total`, `offset`, `count`, `selected_index`, and `selected`
entry fields, and `favorites_listed` and `favorite_count`. `entries` contains a Caliber `{id, generation}` resource handle.
`folders` is a second bounded resource containing only the active directory's
direct child folders. Its entries retain their index in the current listing so
navigation is checked against the same revision and asset identity. `tabs`,
`active_tab`, and `breadcrumbs` provide the current tab strip and location
navigation. A tab's `parent` is what tells it from another tab of the same name: the
shortest part of the path above its folder that does, or empty. Its `path` is cut at 512
bytes, as it is only to be read. Tab ordering, search text, selection, and directory state remain
owned by `punks-core`.
The state also reports playback (`idle`, `loading`, `paused`, or `playing`), selected
filename, position and duration, audio availability and errors, the most recent
operation error, scan progress, `command_sequence`, and `last_request_id`.
`error_file` names the sound `error` is about when it could not be loaded, and is
empty otherwise. `error` lasts until the next action that succeeds or replaces it,
such as opening, searching, selecting, playing, switching tabs, closing a search
or indexing. Without an output device playing is refused in `error`, but the sound
is still loaded: playback is `loading` and then `idle`, the waveform is published
as usual, and `seek` does nothing.
State carries a `waveform` immutable resource reference plus `waveform_file`,
`waveform_start`, and `waveform_duration`. Peak arrays are not repeated in state
publications. The waveform resource contains `v`, `analysis_version` (4),
`channel_policy` (`combined_envelope`), `file`, `start`, `duration`, and up to
65,536 signed 16-bit min/max pairs. A file with fewer frames has one pair for each
frame, both ends equal, so that the frontend can draw the samples themselves. Its handle remains stable across position and
volume updates. The frontend validates its identity and source interval before
adoption; the source interval can describe a prepared window or the full file.

`filter` repeats what narrows the active tab's listing and gives the kinds
`available` in it. It holds for folders, favorites and filename searches, not for
similar sounds, and folders always pass. A length has to be read from the file:
until all are, `done` and `total` count through the listing, and rows are added at
its end under the same `listing_revision`. Files that cannot be read have no length
and are left out. Row indexes always count the rows listed.

`playback.sound_start` and `sound_end` say where in the file the sound is, in
seconds: from the first to the last moment within 60 dB of its loudest. Both are 0
when that is not known, as for silence or a file too long to be read whole. With
`skip_silence`, playback ends 0.15 s after it and repeats from just before it.
Files are never changed.

While a sound plays, `playback.heard_at` is when `playback.position` is heard, in
nanoseconds on the clock that `punks_clock_ns()` reads; otherwise it is 0. The sound
goes on from there by itself until `play_end`, and if `repeats`, round again from
`play_start`. No state is published while that holds within 20 ms.

`similar` describes the active tab's search by sound: `status` (empty, `searching`,
`ready`, `not_indexed` or `failed`), `listed`, `reference`, `part`, `message`,
`library`, and a `waveform` resource of the reference. While `listed` is true, the
entry window, `total` and `selected` are its results, closest first unless `lens` orders them, and `select`,
`step` and `window` act on them. It is true from the moment a search is asked for: the
list is empty then, or has the previous results when the search went on from others.
`stage` says what is being done: `finding`, `opening` the index, or `measuring` files, with
`measured` of `missing` done; it is empty when nothing is. `reference_shape` and `waveform`
can come before the results. Similarity scores are not published, because they are not calibrated.
`reference_shape` and the `map` resource say how sounds start and fade: `attack_ms`,
`tail_ms`, `active_ms` (how long it sounds, without the silence around it),
`brightness_hz` (the power-weighted mean frequency), `low` (the share of its power
below 200 Hz), `peak_db` and `level_db` (the largest sample, and the mean power of
the sounding part, relative to full scale), `noise` (0 for a tone, 1 for noise),
`hits` (how many times it starts) and a few `levels` for a small drawing. The map has one point for every
sound found whose shape is known, with its `path`, closest first, under the `listing_revision` it
belongs to: `rank` is its place among those found, and `index` its row, or -1 while it is not
listed. `found` counts them, `picked` those the person picked, which are then the only ones
listed (0 when nothing is), and `picked_favorites` the favorites of these. `lens` is what orders them and `lenses` those kept, newest first. `can_go_back` and `can_go_forward` are about the sounds searched with;
the fields of the same name on the state are about folders.
`indexing` reports a run in progress (`active`, `library`, `done`, `total`) and the
last finished one in `report`, including what it left out. `report.unreadable` is
empty until `index_report` asks for it; then it has the `path`, relative to the
library, and the reason (`why`) of as many of the `failed` files as fit in 24 KiB. `indexed` is whether the
current library has an index. `indexing.stale_files`
counts the files of the current library that are new, changed or removed since it
was indexed, and is 0 without an index. It is looked up in the background after
`open`, a library scan and an indexing run, and after `find_similar` if the last
look was over a minute ago; never on a timer.
`index_sounds` keeps the current results up, and when it is done searches again in
every tab searching that library, keeping the selected sound selected.

The immutable entry resource contains `v`, `listing_revision`, `offset`,
`total`, and a bounded array of entries. Each entry includes its stable asset
identity, index, display name, path, format, size, and directory flag. Similar
sounds also carry their `folder` within the library and `active_ms`, the length of
the sounding part, and `standing`, the share of the others found that have less of
each quality of a lens, in the order of the command. It is absent until the sound is
measured.

Rows of the entry window that are files may carry `seconds`, the length of the
whole file, and `thumbnail`, 960 hex digits: the peak amplitude of 480 equal
stretches of the whole file, two digits each, `ff` being full scale. `thumbnail`
is absent while it is being computed and empty when there is none to draw: the
file is longer than 30 seconds (`seconds` still given) or cannot be read (no
`seconds`). The `selected` row in the state carries neither. Every thumbnail
spans its own file, so thumbnails are not on a common time scale. Each new window
is requested in row order and replaces what was still waiting. As thumbnails
arrive the entry resource is replaced, at most once every 100 ms until the batch
is done, with the same `listing_revision`; nothing is published afterwards.

The
frontend verifies the resource's version, revision, offset, and row count
against the state before using it.

The adapter retains the current entry, folder, waveform, reference, and map resources and up to
four prior resources while
publishing replacements. It retires older resources through Caliber. A mapped
view lease remains valid until released even after retirement or context
destruction; the frontend releases every view immediately after copying it into
one of two local arenas. State-publication leases are also released exactly
once. A map that races retirement causes the frontend to reread state.

## Wakeups and shutdown

Commands are copied through `caliber_context_dispatch`; the backend actor is
then signaled. Core worker completions use the same actor signal. When idle,
the actor sleeps without periodic polling. While playback loads or runs, it
updates status on a 33 ms schedule. Caliber increments its wake sequence when
state changes, and the frontend's single blocking waiter calls Alicorn's
thread-safe application wake function.

Shutdown order is:

1. Stop and join the Punks actor and core workers.
2. Stop Caliber wake waits and join the frontend's waiter thread.
3. Destroy the Punks session and Caliber context.

No Caliber function is called from the real-time audio callback. Caliber ABI
version 1 and Punks protocol version 1 are checked independently at startup.
