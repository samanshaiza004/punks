# What Linda would need to serve Teardown

Date: 2026-12-14. Read from [Carnival-Science/ttdown](https://github.com/Carnival-Science/ttdown) at `329699b`. The first five measurements are implemented and compared, see the end. The rest is an inventory.

Teardown analyses whole songs in the browser, with its own JavaScript engine (`src/engine.js`). It would be Linda's first full-track consumer and its first on WebAssembly.

## Before any code moves

- **Licence.** Teardown has been MIT since [pull request 73](https://github.com/Carnival-Science/ttdown/pull/73), so [0002](docs/adr/0002-permissive-source-provenance-boundary.md) allows Linda to adapt its code with attribution. None has been copied so far.
- **Teardown's detection is not validated on real music.** Its README says so: the scores come from six generated songs it was also tuned on. Matching its output would prove the port, not the analysis.

## The two already agree on honesty

Teardown labels each finding. The mapping to Linda's [contract](contracts.md) is nearly one to one:

| Teardown | Linda |
|---|---|
| measured | `measured` |
| estimated | `estimated` |
| unknown | `not_applicable` or `insufficient_coverage`, with a reason |
| assumed ("four beats per bar") | Nothing yet. A library should not report its caller's assumptions, so the host keeps this label |

## First candidates: measurements

These follow from the samples, so parity can be checked exactly. Teardown's definitions differ from the usual ones, which matters before anyone compares numbers.

| Teardown field | What it computes | Linda should |
|---|---|---|
| `peakDb` | Largest sample in either channel, **looking at every second frame** | Look at every frame. `sample_peak_dbfs` does today. Values can differ slightly on purpose |
| `loudRms` | RMS of the loudest 30% of four-bar blocks, of a **mono mix at 22,050 Hz made by averaging pairs of samples** | Offer RMS over a region and let the host choose the blocks, since they depend on its tempo |
| `crest` | Peak minus RMS over the same blocks and signal | The same, with peak and RMS from one signal |
| `width` | Square root of side energy over mid energy | Report side-energy fraction instead. [0003](docs/adr/0003-temporal-morphology-and-stereo-statistics.md) rules out a scalar called width. Teardown can derive its own: for fraction *f*, width is √(*f* / (1 − *f*)) |
| `balance` | Share of energy in six bands from 20 Hz to 11 kHz | Band energies over stated edges. **Above 11 kHz Teardown hears nothing**, because of its sample rate |

Not a loudness measurement: nothing in Teardown implements BS.1770.

## Later, and only with annotated music

Tempo and beats, key, drum events, chords, bass and section boundaries. Teardown has a plan for a [real-music benchmark](https://github.com/Carnival-Science/ttdown/blob/main/docs/G1_REAL_MUSIC_BENCHMARK_PLAN.md) with rights-cleared tracks, two annotators and a hidden holdout. Linda should admit these capabilities on that benchmark's evidence and not build a second one.

Interpretation stays in Teardown: section names such as "Drop", corrections and what they invalidate, and export.

## What it asks of Linda's design

| Need | Today |
|---|---|
| Songs up to 8 minutes | Works. Levels are measured in pieces: 2.4 MiB of WebAssembly memory for an 8-minute stereo song, 0.8 s in Chromium |
| WebAssembly | Works, with [bindings and types](../../../crates/linda-wasm), in all three browser engines |
| Cancelling and progress | Teardown yields between stages. Linda has no such hook, so a host would call it stage by stage or in a worker |
| Stereo | Measurements read all channels. Representations mix to mono |

## First step: the five measurements

Done on 2026-12-15 as an experiment in Teardown, off by default: [pull request 74](https://github.com/Carnival-Science/ttdown/pull/74). Its `docs/LINDA_LEVELS.md` has every difference, the cost and how to repeat it.

- **Width is identical**, peak and crest are within 1.1 dB, and level is up to 3 dB higher on wide tracks, because Linda counts both channels and the engine only their sum.
- **Balance was the surprise.** The engine is up to 14 points off the exact band energies, mostly counting sub as bass. Linda's first version was up to 10 points off as well: windows that stay inside a bar underrate the kick on the bar line. Comparing both with an exact transform found it. Now windows hang over the edges and Linda is within 2.4 points, 0.5 or less on average.
- **The peak was not replaced.** Teardown recognises re-attached audio by it, within 0.3 dB, and the two peaks differ by up to 1.1.

The lesson for later ports: agreeing with the old code is not the test. An independent exact answer is, wherever there is one.
