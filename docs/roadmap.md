# Direction and roadmap

Last updated: 2026-12-13.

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
| M1 Headless index | `punks index`: persistent, incremental indexing from the command line | not started |
| M2 Similarity CLI | `punks similar`: ranked results from an audio file, with JSON output | not started |
| M3 Robust retrieval | matches for processed, layered and imperfectly isolated sounds | not started |
| M4 Desktop integration | search by sound inside the existing app | not started |
| M5 Embedding | a stable library API, and optionally an MCP server | not started |

Searching with a clean sample comes first. Finding a drum inside a finished mix
is a much harder problem and belongs to M3 and later.

## Intended command line

**None of this exists yet.** It is the target for M1 and M2, and it may change.

```sh
punks index ~/Samples
punks similar kick.wav --limit 5
punks similar song.wav --start 43.120 --duration 0.250 --type kick
punks similar kick.wav --json
```

JSON results are meant to carry the path, a stable asset ID, the score, the
duration and enough acoustic detail for a caller to choose between candidates
without opening every file.

## Open decisions

- **Which similarity method.** M0 decides. Early results point to a compact
  descriptor for a first pass and a detailed comparison of the best candidates.
- **Adjustable similarity.** Searching for "this attack, any tail" looks feasible
  as a weighting at query time. It is not designed yet.
- **Where analysis code lives.** An [earlier plan](research/linda/README.md) put it in
  a separate library. With similarity at the center of Punks, that needs deciding
  before M1 promotes a method out of `punks-bench`.
- **Format coverage.** Punks lists and decodes WAV, FLAC, MP3 and OGG. AIFF is
  common in sample packs and unsupported, so M1 should add it or report what it
  skipped.
