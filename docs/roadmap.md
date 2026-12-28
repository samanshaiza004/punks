# Direction and roadmap

Last updated: 2026-12-14.

## Direction

Punks is becoming a headless, local search engine for sound, with the sample
browser as one client of it. You find a sample by giving it another sound, not by
remembering what somebody named the file.

The existing architecture stays. The Rust core already runs without a GUI, keeps
persistent sample identities, follows moved files, and re-analyzes when an
algorithm changes. What changes is the priority: search quality comes before new
interface work.

### Principles

- **Local and offline.** No account, subscription, network or language model is
  needed.
- **Headless first.** The command line, the desktop app and other programs use
  the same search engine and get the same results.
- **Useful without AI.** Agents benefit from a good programmatic interface, but
  Punks has to be worth using without one.
- **Evidence before algorithms.** A method ships because it won a benchmark and a
  blind listening test.
- **Retrieval only.** Punks finds sounds that exist. It does not generate them,
  arrange music or separate stems. Separation can happen before a query reaches
  Punks.

## Milestones

| milestone | delivers | status |
|---|---|---|
| M0 Research | a similarity method chosen on evidence | in progress, see [`similarity-m0.md`](similarity-m0.md) |
| M1 Headless index | `punks-cli index`, `rescan` and `status`: persistent, incremental indexing from the command line | experimental, in use |
| M2 Similarity CLI | `punks-cli similar`: ranked results from an audio file, with JSON output | experimental, in use |
| M3 Robust retrieval | matches for processed, layered and imperfectly isolated sounds | not started |
| M4 Desktop integration | search by sound inside the existing app | experimental: whole files and three match parts. Not yet: searching with a waveform selection |
| M5 Embedding | a stable library API, and optionally an MCP server | not started |

Searching with a clean sample comes first. Finding a drum inside a finished mix
is a much harder problem and belongs to M3 and later.

M1, M2 and M4 run ahead of M0 on purpose. Methods can be replaced without changing
anything around them, and using the search is the quickest way to find out where it
fails. They are done when M0 has chosen the methods and the output format is settled.

## Command line

See the [README](../README.md#search-by-sound-experimental). The command line and
the application are equal clients of `punks-core`, and
`crates/punks-cli/tests/parity.rs` holds them to the same results. Favorites and a
shortlist are in neither, until how to keep them is decided. The binary is
`punks-cli` for now, because the desktop application already builds as `punks`.
Options and JSON fields may still change.

## Open decisions

- **Which similarity methods.** M0 decides, by listening test. One session so far has
  set [provisional ones](similarity-m0.md#provisional-choice). Sounds lifted out of
  music need a different comparison from clean ones, and vocals need their own
  research.
- **Adjustable similarity.** Searching for "this attack, any tail" works in the
  benchmark and as `--match attack`. Pitch and timbre cannot be singled out yet.
- **Linda has moved out.** [Linda](https://github.com/Carnival-Science/Linda/blob/main/docs/README.md) has its own
  repository since 2026-12-19, and Punks depends on one pinned revision of it. Updating it is a
  deliberate change: a new revision can change stored representations, so `punks-bench` and the
  index checks are run again when it moves.
- **Sounds over 4 seconds.** Loops and phrases are left out, because nothing here has
  been tested on them.
- **Damaged WAVs.** Some files that other programs play are refused over small header
  faults. Indexing reports them.
