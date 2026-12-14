# What Linda would need to serve Teardown

Date: 2026-12-14. Read from [Carnival-Science/ttdown](https://github.com/Carnival-Science/ttdown) at `329699b`. This is an inventory, not a port. Nothing here is implemented.

Teardown analyses whole songs in the browser, with its own JavaScript engine (`src/engine.js`). It would be Linda's first full-track consumer and its first on WebAssembly.

## Before any code moves

- **Teardown's licence is being added.** [Pull request 73](https://github.com/Carnival-Science/ttdown/pull/73) puts its own code under MIT, which [0002](docs/adr/0002-permissive-source-provenance-boundary.md) allows Linda to adapt with attribution. Until it is merged, Linda implements the definitions below independently. This document describes behaviour only and copies no code.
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
| Songs up to 8 minutes | `AudioView` takes a whole buffer. 8 stereo minutes at 44.1 kHz are 160 MB of `f32`, which a browser can hold but not cheaply. Block-wise measurement comes before this profile |
| WebAssembly | Works. Linda builds for browsers, and gives the same bytes under WebAssembly as natively. It has no JavaScript bindings yet |
| Cancelling and progress | Teardown yields between stages. Linda has no such hook, so a host would call it stage by stage or in a worker |
| Stereo | Measurements read all channels. Representations mix to mono |

## Suggested first step

Port the five measurements, run both engines on Teardown's generated songs, and explain every difference. It is small, exact, and tests the WebAssembly route before any estimator depends on it.
