# Linda research plan

Date: 2026-12-14. Follows [0006](docs/adr/0006-shared-measurement-and-comparison-library.md) and replaces the phase order in the [landscape audit](../linda-landscape-audit.md). The audit's admission rules and evidence gates still apply.

## The question

Not "which algorithm is most accurate?" but "which representation solves each production task best, and what does it cost?" One average hides that the answer differs by task.

| Task | Question | Measured by | Harness |
|---|---|---|---|
| Known item | Is this edited or processed sound in the library? | hit@1, 5, 10 by kind and strength of damage | `run` |
| Substitution | The original is gone. Is anything here good enough? | Blind ratings: share of searches with a viable result in the top five | `rate`, `listen` |
| Imperfect isolation | Can a sound lifted out of music be matched? | hit@k under real music, loose cuts and simulated separation | `run` |
| Attribute search | This attack, any tail? | hit@10 on grafted sounds, whole against focused | `run` |
| Scale | What do indexing and searching cost? | throughput, latency, size, shortlist loss, memory | `scale` |

Substitution decides, because it is what Punks promises. The other four can rule a method out, but not in. Same-instrument precision is reported as a proxy and is only good for spotting regressions.

Tasks may end up with different winners. That is an acceptable result: two comparison profiles are better than one compromise.

## Corpus

Built from named folders on one machine. The manifest and audio cache stay out of the repository, and published reports contain only totals.

- Whole packs are reserved for the holdout before any tuning. Near copies are grouped by waveform and may not cross.
- No pack supplies more than 600 sounds to an evaluation, and queries take packs in turn.
- Unlabelled files stay in. Real libraries have them.
- Sounds under 50 ms are a category of their own, scored apart with `--category transient`.
- `--limit` gives a fast subset. Smaller subsets are contained in larger ones.

The holdout is opened once per decision, after the choice has been made on the development split. Each use is logged. The [first](../../similarity-m0.md#holdout-check) was on 2026-12-14, for the provisional methods.

## Candidates

| Branch | State |
|---|---|
| Stored metrics, MPEG-7, MFCC statistics | Measured, as baselines |
| Auditory images, full and compact | Measured |
| Onset-aligned spectral grids | Measured |
| Blends and shortlist-then-rerank | Measured |
| Byte quantization | Measured |
| General audio embedding (CLAP) | Not measured. Needs a Python environment and a model download. Baseline only |
| Embedding trained for drums | Later, if listening shows that the classical methods fall short |
| Joint embedding of mixes and samples | Later. This is the real answer to searching from a finished song |

Adding a candidate means implementing `Method` in `methods.rs` and naming a system in `engine.rs`.

## Profiles

One representation will not serve every sound. These are directions, not seven things to build:

| Profile | For | State |
|---|---|---|
| `one-shot-compact` | General sample search, attack or tail alone | Experimental, in use |
| `one-shot-auditory` | Sounds with others in the background | Experimental, in use |
| Percussive | Drums and clicks | Only if listening shows the general one falls short |
| Tonal | Basses, synths, plucks, where tuning matters | Needs a pitch measurement first |
| Vocal | Chops and phrases | Research, see below |
| Recording | Loudness, dynamics, noise, stereo, for Acetate | L3 |
| Music | Whole songs, for [Teardown](teardown-parity.md) | After L3 |

**Vocals are a separate problem.** The first listening session found nothing usable for its vocal reference from any method. "Similar" could mean the same vowel, voice, melody or delivery, and nothing measured here captures one of those on purpose. It needs its own references, labelled by which of these was meant, before any method.

## Decision rule for M0

Written on 2026-12-13, before anyone had rated anything:

1. **Listening.** At least 60 references and 2 raters. The winner has the highest share of searches with a viable result in the top five. Systems whose paired interval against it includes zero are tied.
2. **Robustness.** Among the tied, drop any system more than 5 points behind the best on known-item hit@1 on the holdout.
3. **Cost.** Among the rest, take the smallest index, then the simplest.
4. **Isolation** is decided separately, on holdout hit@10. A different winner there becomes a second profile.

If random sounds of the same instrument rate as well as the systems' results, none of them ships.

## Roadmap

| Phase | Delivers | Done when |
|---|---|---|
| L0 Research foundation | Revised decisions, audited harness, results on a real library, listening tests | M0's decision rule gives an answer |
| L1 One-shot similarity | Representations as a Rust library with profile identities; Punks uses it | Started, with experimental profiles. Done when M0 has chosen them |
| L2 Interoperability | WebAssembly, C ABI, command-line tool, Python bindings for research | Teardown uses Linda through WebAssembly and Punks uses it natively, with the same numbers on every platform |
| L3 Production measurements | Attack, decay, pitch, loudness. Levels, stereo energy, band balance and long files are done | Each measurement passes its own evidence gate; loudness passes BS.1770 test material |
| L4 Reference comparison | Alignment, region comparison, matching processed sounds and sounds in music | Beats the L1 profile on isolation |
| L5 Acetate integration | Comping evidence, reference matching, cleanup diagnostics | Acetate ships a feature that uses it |

The C ABI waits for Acetate to need it. L3 and L4 may swap, depending on which application asks first.

### Numerical contract

`crates/linda/tests/conformance.rs` compares generated sounds with stored results. A stored byte may differ by 1 of 255, in at most 1% of bytes, and a distance by 0.002. GitHub runs it on every change to Linda. On 2026-12-14, Windows, macOS, Linux on x86-64 and Arm, and WebAssembly all gave [exactly the same bytes](https://github.com/samanshaiza004/punks/actions/runs/49368956587). On 2026-12-15 so did [Chromium, Firefox and WebKit](https://github.com/samanshaiza004/punks/actions/runs/49636535399), on the page and in a worker. Levels have references too, and may differ by 0.0001 dB, or that share of the energy.

A failure means that a profile changed. The fix is a new profile id, not new references.

## Not now

A descriptor catalogue, generic analysis framework, vector database or approximate index, model runtime or MCP server. Exact search comes first, and is replaced only when a measurement shows that it is too slow.
