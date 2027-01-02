# Agent guidance

Punks is a local sample browser for music producers: a Rust core and command
line, and an Odin desktop frontend on the Alicorn GUI framework, joined by
Caliber.

## Where things are

| Path | What |
| --- | --- |
| `crates/punks-core`, `-library`, `-audio` | Browsing, search, playback, persistence |
| `crates/punks-caliber` | The adapter between core and frontend |
| `crates/punks-cli`, `punks-bench` | Command line; similarity research |
| `punks-standalone/odin` | The desktop frontend and its tests |
| `vendor/` | Alicorn, AliKit, Caliber. Do not edit |
| `tools/` | Build scripts and design review |

Read `docs/architecture.md` and `docs/caliber-protocol.md` before crossing a boundary.

## Build and test

```sh
cargo fmt --all -- --check
cargo test --workspace
cargo clippy --workspace --all-targets -- -D warnings
./tools/build.sh                                   # macOS, Linux
./tools/build.ps1 -Release -TestUi -Capture        # Windows: app, UI tests, capture
punks --no-audio --no-settings --smoke --folder DIR   # must print "complete true"
```

## Boundaries

- Rust owns the library, search, audio and persistence. Odin owns visual
  composition, focus, scrolling and other presentation state.
- Caliber is the contract: versioned JSON commands, state publications (64 KiB),
  resources (1 MiB, 12 live). Commands reject unknown fields, so change Rust and
  `bridge.odin` together.
- The command line is an equal client of the core. A retrieval feature should not
  exist only in the desktop app.
- Never use a real sample library or settings for tests or captures.

## Frontend rules

- `ui.row`, `ui.column` and `ui.panel` are deferred scopes: call them directly as
  an `if` in the block that describes their children. A procedure that opens a
  container for its caller uses the `_begin`/`_end` forms.
- Never install `Program.on_tick`. The app must go idle.
- The host describes again after interactions and backend wakes. Call
  `ui.invalidate` only from drag, scroll, pointer-move or after-frame changes.
- No file access, decoding or repeated backend commands while describing.
- An element with semantic state `.Selected` stays in the accessibility tree after
  its node is gone. For toggles use `.Checked` with role `.Radio_Button`.
- Give interactive elements stable keys and accessible names.
- A width that holds words comes from the words: `key_fit`, or `ui.text_width` with the
  voice. A number times the text scale is a guess. Rows of keys that can be too long
  wrap (`wrap=true`); see `filters.odin`.

## Design workflow

The design is judged on captured frames of the real app, not on mockups. See
`docs/design-review.md`.

1. Capture the relevant scenes before changing anything.
2. Look at the images and the element trees.
3. State the usability problem in one or two sentences.
4. Implement it in the real app.
5. Capture again and `--compare` with the earlier run.
6. Run the tests.
7. Answer:
   - What got easier, and what got harder?
   - Did density change? How many results are fully visible?
   - Are the primary controls obvious?
   - Is every action still reachable by keyboard, with visible focus?
   - Does it hold in narrow and short windows?
   - Does it hold with reduced motion and larger text?
   - Is the code more or less complex?
   - Does the app still go idle?
