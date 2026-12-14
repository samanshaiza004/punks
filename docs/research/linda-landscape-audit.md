# Linda landscape audit and concept

Status: accepted concept premise; research recommendation, not an implementation plan or legal opinion  
Audit date: 2026-08-21

## Executive decision

Build Linda, but do not build it as an indiscriminate amalgamation of Rust audio crates and do
not position it as “Rust Essentia.” Build it as an independently versioned, decoder-independent,
pure-Rust library for sample and production-sound analysis, with Punks as its first consumer.

Linda's differentiator should be evidence, not catalogue size:

> Every public descriptor has a stated meaning, an implementation provenance record,
> deterministic fixtures, appropriate reference and corpus comparisons, documented failure
> modes, and calibrated confidence or an explicit reason that confidence is not meaningful.

The reuse policy is a governed source-import sequence:

1. Adapt permissively licensed MIR source when Linda needs control over the behavior or API, retaining
   notices and recording the exact commit, source files, modifications, and validation.
2. Reimplement independently from the primary paper or standard when upstream structure, correctness, or
   licensing is unsuitable.
3. Keep GPL/AGPL programs outside the distributable Linda graph; they may be pinned black-box
   comparison oracles.

Linda will not depend on donor MIR crates. Ordinary infrastructure dependencies such as numerical
types or an FFT implementation remain eligible when they beat a small local implementation on
correctness, maintenance, and cost; their presence does not make their owning MIR crate a Linda
dependency.

This is not a plan to rewrite Symphonia. Symphonia explicitly owns decoding, demuxing, tagging,
format detection, and basic PCM primitives, and Punks already converts its output to interleaved
`f32` PCM ([Symphonia scope](https://github.com/pdeljanov/Symphonia/blob/ee35874b571a35a9a6e15d3bc9a3aaf8f11fbeee/README.md),
[Punks decode boundary](../../crates/punks-audio/src/decode.rs)). Linda begins after decode.

The accepted public sequence is fixed. Phase 1 is silence/active boundaries, temporal
attack/decay, temporal centroid, attack-event structure, transient morphology, and orthogonal
stereo statistics. Linda does not publish scalar `transientness` or ambiguous `width` descriptors.
Phase 2 is tonalness, pitch salience/stability, and inharmonicity. Phase 3 is loop likelihood and
timbral similarity. Generic song BPM, key, chords, melody, sections, and a broad descriptor
catalogue are deferred.

## Locked project definition

The following decisions are inputs to this audit, not open questions:

- **Product:** Linda is an independently released Rust library. Punks supplies the first concrete
  requirements and integration test, but Linda owns no Punks UI, database, file, or worker types.
- **Reuse:** adapt compatible donor source first; otherwise implement independently from primary
  papers or standards. Donor MIR-crate dependencies are excluded. Focused infrastructure math/FFT
  dependencies remain permitted after review.
- **License ceiling:** the distributable library is `MIT OR Apache-2.0`; permissive code only.
  Copyleft projects are research references or external executable oracles. This is an engineering
  policy and still requires legal review before release.
- **Promise:** validated correctness and honest applicability beat breadth.
- **Boundary:** borrowed PCM in, typed observations out. No file decoding, metadata I/O, SQLite,
  audio output, Punks types, FFI, or bundled model runtime in the core.
- **Initial domain:** samples, SFX, foley, ambience, and production sound—not full-song/DJ MIR.

## What Punks actually needs from the boundary

Punks currently embeds a deliberately small, dependency-free time-domain analyzer in
`punks-audio`: RMS, sample peak, zero-crossing rate, source duration, and filename-derived
instrument/BPM/key facts. The source explicitly defers FFT/STFT/chroma/onset/tempo work until a
real shared representation exists ([current analyzer](../../crates/punks-audio/src/analysis.rs)).
The existing crate audit places decode, playback, waveform extraction, metadata, and pure analysis
in `punks-audio`, while `punks-library` stores analyzer-opaque typed facts
(boundary audit, not in this repository,
[fact storage](../../crates/punks-library/src/lib.rs)).

The important integration constraint is coverage. Punks' analysis worker deliberately decodes a
bounded preview for long sources while carrying the true source duration separately
([worker path](https://github.com/samanshaiza004/punks/blob/8e036433ac1cb509b03646ecdd1ae6a228bffb49/crates/punks-app/src/lib.rs)). A descriptor must therefore never imply that a
preview-window result is a whole-file result. Tail silence, integrated loudness, section structure,
loop likelihood, and global similarity are invalid or window-scoped when only a preview was
analyzed.

The proposed conceptual boundary is:

```text
Punks / another host
  decoder, files, metadata, scheduling, storage
                    │
                    ▼
Linda AudioView
  borrowed f32 PCM + rate + channel layout + coverage
                    │
                    ▼
AnalysisPlan
  requested descriptors + versioned recipe
                    │
                    ▼
AnalysisContext
  lazily shared envelope / frames / spectra / bands / onset curve
                    │
                    ▼
Report
  value + unit + applicability + confidence + support + algorithm version
```

`AudioView` should accept the two concrete host representations Linda needs—interleaved and planar
borrowed PCM—through an enum rather than a speculative source trait. It must validate sample rate,
channel lengths, channel count, and non-finite values at the boundary. Coverage should distinguish
at least complete audio from a source window with a known start and source duration.

Linda should not spawn threads. Punks already owns a durable background analysis worker and a
SQLite connection per worker ([worker orchestration](https://github.com/samanshaiza004/punks/blob/8e036433ac1cb509b03646ecdd1ae6a228bffb49/crates/punks-app/src/lib.rs)). The core
should be deterministic pure compute. A later block-ingestion session is justified for complete
analysis of very large RF64/field recordings, but the first slice API must mark partial coverage
honestly rather than pretending to solve streaming.

## Audit method and status vocabulary

This audit used official repositories, manifests, licenses, algorithm documentation, standards,
papers, and dataset records. Project README claims are treated as project claims, not independent
validation. “No corpus evidence found” means no checked-in result set or reproducible workflow was
found in the audited source; it does not prove that maintainers have never tested the code.

Capability status means:

- **EXISTS + GOOD:** a reusable implementation with credible conformance or corpus evidence for the
  stated task.
- **EXISTS + UNVALIDATED:** implemented, with unit/synthetic tests, but no adequate public task or
  standards validation was found.
- **EXISTS + NARROW:** useful implementation whose task, input contract, or output semantics do not
  match Linda's sample/SFX requirement.
- **APP-INTERNAL:** source exists inside an application or tightly coupled engine rather than a
  focused reusable analysis surface.
- **COPYLEFT REFERENCE:** useful for research or black-box comparison but excluded from Linda code.
- **MISSING:** no credible implementation was found in the audited Rust projects.

## Ecosystem donor audit

| Project | Audited surface | Evidence quality | Linda posture |
|---|---|---|---|
| Symphonia | Pure-Rust codecs, demuxers, tags, detection, and PCM primitives; not MIR ([scope](https://github.com/pdeljanov/Symphonia/blob/ee35874b571a35a9a6e15d3bc9a3aaf8f11fbeee/README.md)) | Its codec status model reserves “Excellent” for compliance/reference-corpus evidence ([status definition](https://github.com/pdeljanov/Symphonia/blob/ee35874b571a35a9a6e15d3bc9a3aaf8f11fbeee/README.md#roadmap)) | **Depend at the Punks decode edge only.** MPL-2.0 copied files would retain MPL obligations; do not couple Linda's public types to Symphonia ([license](https://github.com/pdeljanov/Symphonia/blob/ee35874b571a35a9a6e15d3bc9a3aaf8f11fbeee/LICENSE)). |
| Resonant 0.4 | Modular core/FFT/filters/stream/analysis workspace. Analysis includes spectral descriptors, YIN, onset, tempo, MFCC, chroma, key, RMS/peak/crest, LUFS/true peak ([workspace](https://github.com/TheKoren/resonant/tree/146832a7aa5af754f3a6bb5ea9cd0de29c03950e), [analysis source](https://github.com/TheKoren/resonant/tree/146832a7aa5af754f3a6bb5ea9cd0de29c03950e/resonant-analysis/src)) | Extensive unit/synthetic tests, but no corpus, reference comparison, standards vectors or calibration study was found; the benchmark page contains placeholders rather than results ([benchmarks](https://github.com/TheKoren/resonant/blob/146832a7aa5af754f3a6bb5ea9cd0de29c03950e/BENCHMARKS.md)). The facade also recomputes rather than sharing several analyses and swallows some requested-analysis errors ([facade](https://github.com/TheKoren/resonant/blob/146832a7aa5af754f3a6bb5ea9cd0de29c03950e/resonant/src/audio_file.rs)). | **Useful permissive quarry, not an authority or dependency.** Candidate adaptations include slice spectral functions, YIN/MFCC/chroma baselines and LUFS; each needs Linda-owned evidence. MIT OR Apache-2.0 ([manifest](https://github.com/TheKoren/resonant/tree/146832a7aa5af754f3a6bb5ea9cd0de29c03950e)). |
| Stratum DSP 1.0 | PCM API for DJ-oriented BPM, major/minor key, onset consensus, tempograms and a claimed HMM beat grid ([API](https://github.com/HLLMR/stratum-dsp/blob/758e0b6b254f8a4d66cf977ad9f6a40632a12600/src/lib.rs), [pipeline](https://github.com/HLLMR/stratum-dsp/blob/758e0b6b254f8a4d66cf977ad9f6a40632a12600/PIPELINE.md)) | Repository reports 87.7% BPM within ±2 BPM on 155 private DJ tracks and 72.1% exact key on 68, but the source data/results are absent and the key system was tuned on that same batch; public FMA results were much lower ([validation report](https://github.com/HLLMR/stratum-dsp/blob/758e0b6b254f8a4d66cf977ad9f6a40632a12600/docs/progress-reports/PHASE_1F_VALIDATION.md), [workflow](https://github.com/HLLMR/stratum-dsp/blob/758e0b6b254f8a4d66cf977ad9f6a40632a12600/validation/README.md)). Its HMM emissions and beat extraction ignore state tempo, so the claimed drift correction is not implemented ([HMM source](https://github.com/HLLMR/stratum-dsp/blob/758e0b6b254f8a4d66cf977ad9f6a40632a12600/src/features/beat_tracking/hmm.rs)). | **Narrow experimental source donor only.** Tempo/novelty/HPCP pieces may enter a future bake-off; reject its beat grid, LUFS, giant configuration surface and crate API. MIT OR Apache-2.0 ([manifest](https://github.com/HLLMR/stratum-dsp/blob/758e0b6b254f8a4d66cf977ad9f6a40632a12600/Cargo.toml)). |
| `audio_samples` 2.0.1 | Broad typed container and feature set: FFT/STFT, MFCC, chromagram/CQT, spectral statistics, YIN/autocorrelation pitch, multiple onset functions, beat tracking, HPSS, envelopes, resampling and psychoacoustics ([manifest/features](https://github.com/jmg049/audio_samples/blob/main/Cargo.toml), [onsets](https://github.com/jmg049/audio_samples/tree/main/src/operations/onset), [pitch](https://github.com/jmg049/audio_samples/blob/main/src/operations/pitch_analysis.rs)) | Large unit/proptest surface and feature-matrix CI, but MIR tests found in the audit are primarily synthetic/invariant tests rather than published onset/tempo/pitch corpus scores ([CI](https://github.com/jmg049/audio_samples/blob/main/.github/workflows/ci.yml), [tests](https://github.com/jmg049/audio_samples/tree/main/tests)) | **Best permissive algorithm donor for onset/YIN/HPSS, after bake-off.** Do not inherit its container or dependency stack by default: even the base manifest includes ndarray, diagnostics, numeric and non-empty types. MIT ([license](https://github.com/jmg049/audio_samples/blob/main/LICENSE)). |
| `audio-processor-analysis` 2.4 | Real-time envelope/peak/RMS/overlapped FFT plus offline iterative polyphonic STFT transient extraction ([README](https://github.com/yamadapc/augmented-audio/tree/master/crates/augmented/audio/audio-processor-analysis), [exports](https://github.com/yamadapc/augmented-audio/blob/master/crates/augmented/audio/audio-processor-analysis/src/lib.rs)) | Narrow synthetic/example coverage; the transient implementation has an explicit first-frame latency TODO and is coupled to the augmented-audio processor framework ([transient source](https://github.com/yamadapc/augmented-audio/blob/master/crates/augmented/audio/audio-processor-analysis/src/transient_detection/stft/mod.rs), [manifest](https://github.com/yamadapc/augmented-audio/blob/master/crates/augmented/audio/audio-processor-analysis/Cargo.toml)) | **Experimental candidate only** for iterative transient separation, after repairing and validating it against annotated onsets. MIT ([license](https://github.com/yamadapc/augmented-audio/blob/master/crates/augmented/audio/audio-processor-analysis/LICENSE)). |
| bliss-rs / `bliss-audio` 0.13 | Whole-song analysis and a 23-number similarity vector containing tempo, ZCR, spectral/loudness summaries and chroma aggregates; decoder is replaceable but analysis expects mono 22.05 kHz PCM ([feature enum](https://github.com/Polochon-street/bliss-rs/blob/0de922dd6121e11f958509f05a30444dcf2d12d2/src/song/mod.rs#L105), [analysis input](https://github.com/Polochon-street/bliss-rs/blob/0de922dd6121e11f958509f05a30444dcf2d12d2/src/song/mod.rs#L375)) | Golden/unit tests and playlist use exist, but this is song-level similarity, not sample morphology, event structure, stereo, or perceptual SFX similarity ([README](https://github.com/Polochon-street/bliss-rs/blob/0de922dd6121e11f958509f05a30444dcf2d12d2/README.md)) | **COPYLEFT REFERENCE only.** GPL-3.0-only; its source explicitly calls many routines direct transcriptions of GPL aubio and even preserves known behavior ([manifest](https://github.com/Polochon-street/bliss-rs/blob/0de922dd6121e11f958509f05a30444dcf2d12d2/Cargo.toml), [transcriptions](https://github.com/Polochon-street/bliss-rs/blob/0de922dd6121e11f958509f05a30444dcf2d12d2/src/aubio.rs), [aubio license](https://github.com/aubio/aubio/blob/ad5cf975aed08cc4562dd008cf9f83b12b82ffb8/COPYING)). |
| `audio-analyzer-rs` | Broad CLI/MCP application with spectral/MFCC, key/chroma, rhythm, HPSS, stereo, LUFS and heuristic section modules ([architecture](https://github.com/JuzzyDee/audio-analyzer-rs#architecture), [manifest](https://github.com/JuzzyDee/audio-analyzer-rs/blob/main/Cargo.toml)) | Synthetic unit tests, no checked-in task corpus. Its claimed “windowed sinc” true peak actually linearly interpolates between adjacent samples, so it cannot exceed the endpoint sample peak ([implementation](https://github.com/JuzzyDee/audio-analyzer-rs/blob/main/src/analysis/temporal.rs#L328-L357)) | **APP-INTERNAL idea source.** Reimplement and validate stereo descriptors or section features; do not graft the application or trust headline accuracy claims. MIT ([license](https://github.com/JuzzyDee/audio-analyzer-rs/blob/main/LICENSE)). |
| Tono / `tono-core` 1.10 | SFX-oriented PCM statistics: duration, sample/true peak, RMS/LUFS/crest, centroid/flatness/inharmonicity, attack time/slope, decay, onset count and head/tail silence ([analysis](https://github.com/marmikshah/tono/blob/master/crates/tono-core/src/analysis.rs)); it also has a real 4× polyphase windowed-sinc true-peak kernel and rate-derived loudness path ([DSP](https://github.com/marmikshah/tono/blob/master/crates/tono-core/src/dsp.rs)) | Small synthetic analysis/DSP test surface; source labels loudness “not a certified meter.” Transient thresholds and inharmonicity are simple fixed heuristics in the same files. | **Best vocabulary and first-kernel donor**, not a crate dependency: analysis is coupled to a synthesis engine and lacks corpus/standard conformance. Adapt selected MIT code with notices, then validate ([license](https://github.com/marmikshah/tono/blob/master/LICENSE)). |
| dasp 0.11 | Low-level no-allocation PCM fundamentals: sample/frame conversions, slices, ring buffers, peak/RMS/envelope, interpolation, windows and signal iteration; no FFT or MIR catalogue ([scope](https://github.com/RustAudio/dasp/blob/d0892971a3b72dee9b3ff0d16f94b0962605e858/README.md)) | Focused primitives; the latest published umbrella release is 0.11.0 from 2020 and the repository contains unreleased drift ([crate](https://crates.io/crates/dasp/0.11.0), [repository manifests](https://github.com/RustAudio/dasp/tree/d0892971a3b72dee9b3ff0d16f94b0962605e858)) | **Use an exact subcrate only if it beats a trivial local primitive.** Do not import its generic Sample/Frame/Signal worldview into Linda's borrowed `f32` API. MIT OR Apache-2.0 ([license](https://github.com/RustAudio/dasp/blob/d0892971a3b72dee9b3ff0d16f94b0962605e858/README.md#license)). |
| Essentia | Hundreds of standard/streaming algorithms spanning SFX, spectral, tonal, rhythm, loudness, segmentation and ML ([complete reference](https://essentia.upf.edu/algorithms_reference.html), [design](https://github.com/MTG/essentia/blob/master/doc/sphinxdoc/design_overview.rst)) | Unit/regression tests and selective QA/reference comparisons exist, but Essentia's own testing guide warns that regression references are not necessarily ground truth ([test policy](https://github.com/MTG/essentia/blob/master/FAQ.md#writing-tests), [QA tree](https://github.com/MTG/essentia/tree/master/test/src/QA)) | **COPYLEFT REFERENCE and taxonomy source.** Code/tests are AGPL-3.0; commercial terms exist. Use a pinned executable for differential tests, primary papers/standards for clean implementations, and do not copy tests or code ([license](https://github.com/MTG/essentia/blob/master/COPYING.txt), [licensing](https://github.com/MTG/essentia/blob/master/doc/sphinxdoc/licensing_information.rst)). |

## Capability gap matrix

The matrix below classifies the strongest audited path, not every implementation. Essentia's
Freesound extractor is the closest catalogue-level product reference: it combines decode,
mono/resampling, shared frame analyses, aggregation recipes, SFX envelope morphology, pitch,
rhythm, loop, tonal, loudness, and spectral descriptors
([extractor description](https://github.com/MTG/essentia/blob/master/doc/sphinxdoc/freesound_extractor.rst)).
That breadth is a taxonomy, not a license to copy or a guarantee of correctness.

| Capability | Current Rust status | Strongest audited candidates | Linda decision |
|---|---|---|---|
| Decode/demux/metadata | EXISTS + GOOD | Symphonia | Keep outside Linda; Punks adapts decoded PCM. |
| PCM sample/frame primitives | EXISTS + GOOD | std slices, dasp, Resonant core, `audio_samples` | Own the smallest explicit borrowed view; add no abstraction dependency without a measured need. |
| Windowing, FFT/STFT, DCT | EXISTS + GOOD at primitive level | infrastructure FFT crates; adaptable Resonant/`audio_samples` framing code | Select a focused infrastructure FFT dependency and Linda-owned framing semantics; never depend on a donor MIR crate or build another FFT. |
| Filters/resampling | EXISTS + GOOD/NARROW | Resonant filters, rubato already used by Punks, dasp interpolation | Reuse; no Linda filter catalogue. Normalize internally only when descriptor semantics require it. |
| RMS/sample peak/ZCR/envelope | EXISTS + GOOD | Punks, dasp, Resonant, `audio_samples`, Tono | Retain simple owned kernels or one narrow donor. Specify channel aggregation and window semantics. |
| LUFS and true peak | EXISTS + UNVALIDATED | Resonant and Tono; Stratum normalization; flawed app implementation in `audio-analyzer-rs` | Admit only after ITU/EBU conformance vectors; no “certified” claim. |
| Spectral shape/bands/flux | EXISTS + UNVALIDATED | Resonant, `audio_samples`, `audio-analyzer-rs`, Tono | Shared spectral IR, explicit FFT normalization/window/aggregation recipe, differential tests. |
| MFCC/GFCC/chroma/CQT | EXISTS + UNVALIDATED | `audio_samples`, Resonant; GFCC mainly Essentia reference | Defer public vectors until dimensionality, normalization, and comparison use are fixed. |
| Onset positions and event count | EXISTS + UNVALIDATED | `audio_samples` multi-ODF, Stratum consensus, Resonant flux, Tono envelope heuristic | First competitive bake-off using onset corpora plus Punks SFX annotations. |
| Transient/sustained decomposition | EXISTS + UNVALIDATED | `audio_samples` HPSS; `audio-processor-analysis`; Stratum/audio-analyzer internal HPSS | Private candidates first; publish task-defined components only. A scalar transientness descriptor is excluded from `sfx-v1`. |
| Attack, decay, sustain, head/tail silence | APP-INTERNAL / UNVALIDATED | Tono; Essentia SFX reference | **Primary Linda gap.** Define perceptual/operational semantics and annotate a Punks corpus. |
| Effective duration and temporal centroid | COPYLEFT REFERENCE / MISSING permissive cohesive Rust | Essentia `EffectiveDuration`, `TCToTotal` ([docs](https://essentia.upf.edu/reference/std_EffectiveDuration.html)) | Clean implementation from papers/spec; validate boundary error and gain invariance. |
| Monophonic pitch + confidence | EXISTS + UNVALIDATED | `audio_samples` and Resonant YIN | Bake off against synthetic and annotated instrument/SFX corpora; score voicing and cents, not only Hz. |
| Pitch salience/stability/tonalness | EXISTS + NARROW | Essentia reference; Tono flatness/inharmonicity; candidate pitch confidences | **Primary Linda gap.** Output `not applicable` for unpitched sounds instead of a forced pitch. |
| Inharmonicity/harmonic structure | EXISTS + UNVALIDATED | Tono heuristic; `audio_samples`; Essentia reference | Compare missing-fundamental, bells/metal, noise and polyphony; document applicability. |
| Stereo correlation, M/S width, balance/pan | APP-INTERNAL | `audio-analyzer-rs`; Essentia panning reference | Reimplement separate energy balance, mean-centered correlation, time-varying correlation, and side-energy fraction; never publish one width scalar. |
| Tempo and beat grid | Tempo EXISTS + NARROW; Stratum beat-grid claim is defective | Stratum tempogram candidates; `audio_samples`; Resonant tempo | Defer. If loop tempo becomes necessary, adapt only a validated algorithm-sized candidate; do not adopt a donor MIR crate. |
| Loop BPM/loopness | EXISTS + NARROW / COPYLEFT REFERENCE | Essentia loop algorithms; public FSLD benchmark | Later Linda tranche after one-shot negatives are added. |
| Clean loop-region candidates | MISSING in audited Rust set | Papers/product-specific work | Research project, not v1. Requires seam annotations and listening tests. |
| Timbral sample similarity | EXISTS + NARROW / COPYLEFT | bliss song vector; generic MFCC/spectral summaries | **Primary Linda gap.** Create human sample triplets and retrieval metrics before freezing a vector. |
| One-shot versus loop classification | MISSING in audited Rust set | FSLD loops plus a new one-shot negative corpus | Research project after morphology/event descriptors. |
| Sections/segmentation | APP-INTERNAL / COPYLEFT REFERENCE | `audio-analyzer-rs`; Essentia SBic/novelty | Defer; not central to one-shots and short SFX. |
| Chords/predominant melody | COPYLEFT/FFI reference; no cohesive audited pure-Rust equivalent | Essentia | Defer completely. |
| Sound classifiers/embeddings | Model/runtime and license dependent | Essentia models; external ML ecosystems | Defer. Each model needs its own license, dataset, calibration and runtime decision. |

The actual opportunity is therefore not “Rust lacks BPM.” It is a permissive, cohesive,
well-specified, reproducibly validated layer for sample morphology, applicability-aware tonal/noise
descriptors, stereo, loop analysis, and sample similarity.

## Linda's internal concept

### One crate first

Start with one `linda` crate, not a workspace of `linda-core`, `linda-fft`, `linda-stream`, and
adapters. A crate boundary is earned by an independent consumer, release cadence, dependency
boundary, or invariant. Punks' own crate audit rejected a separate analysis crate when it had only
one consumer (boundary audit, not in this repository). Linda earns
independence through publication and its validation/provenance contract, but its internal modules
do not yet earn separate packages.

No `linda-symphonia` adapter should exist until a second host needs it. The Punks adapter is a few
checked fields at the decode/analysis seam and belongs in Punks.

### A typed recipe, not an Essentia clone

Essentia composes named algorithms through factories, typed ports, streaming networks, composites,
and a string-keyed `Pool` ([design overview](https://github.com/MTG/essentia/blob/master/doc/sphinxdoc/design_overview.rst),
[streaming architecture](https://github.com/MTG/essentia/blob/master/doc/sphinxdoc/streaming_architecture.rst),
[composites](https://github.com/MTG/essentia/blob/master/doc/sphinxdoc/composite_api.rst)). Linda
should borrow the reusable idea—explicit algorithms, shared intermediates, composable recipes—without
copying the dynamic factory/Pool architecture.

Use closed, typed descriptor requests. Internally, an `AnalysisPlan` resolves them into a shared
computation DAG so one envelope, framing pass, STFT, mel bank, or onset curve feeds every dependent
descriptor. Do not expose a plugin trait or generic graph before a second implementation requires
it. Scheduling remains with the host.

Every recipe must fix the parameters that otherwise make descriptor names misleading:

- channel and mixdown policy;
- source coverage;
- analysis sample rate or rate-aware scaling;
- frame/window/hop/padding rules;
- FFT amplitude/power normalization;
- frequency-band definitions;
- silence/active thresholds and reference levels;
- time-series aggregation statistics;
- per-descriptor algorithm and recipe version.

### Results are observations, not truth

A scalar or label alone is insufficient. A Linda observation conceptually carries:

- typed value and unit;
- temporal support (whole complete input, source window, frame, or event);
- applicability: measured, not applicable, insufficient coverage, or failed;
- confidence where the task supports meaningful calibration;
- algorithm ID/version and recipe version;
- warnings such as clipping, non-finite input repair, or short-input degradation.

This distinction maps cleanly to Punks' philosophy. Generated analysis remains disposable;
user corrections remain independent user data, including explicit “not applicable” overrides
([storage model](../../crates/punks-library/src/lib.rs)). Linda never owns overrides, tags,
descriptions, persistence, or user intent.

### Complete buffers first, honest windows always

The first release may optimize for complete short samples. It must still accept and report a
window-scoped analysis so Punks can analyze bounded previews without lying. Whole-source metrics
must refuse partial coverage or return an explicit window result. A later bounded-memory session
can aggregate complete long recordings block by block; algorithms that need global context can
consume downsampled summaries rather than retain multi-gigabyte PCM.

## Upstream admission pipeline

No upstream implementation enters Linda because it “looks good.” Each capability gets a candidate
card and bake-off:

1. **Specify the output.** Define unit, range, channel semantics, coverage, parameter recipe,
   applicability, and expected invariances before selecting code.
2. **Collect candidates.** Include the simplest local kernel, eligible source adaptations,
   independent primary-paper implementations, and pinned reference executables where useful.
3. **Audit provenance.** Record repository, immutable commit, files/functions, copyright holder,
   SPDX license, upstream provenance, modifications, and dependencies.
4. **Run the evidence ladder.** Analytic fixtures, standard conformance, differential comparison,
   public task corpus, and Punks human/product evaluation are separate results.
5. **Choose the smallest winner.** Accuracy, abstention behavior, failure modes, allocations,
   throughput, maintenance surface, and license all count. Familiarity does not.
6. **Keep losers out.** Failed candidates stay in research notes or benchmark harnesses, not public
   “alternative algorithms” without consumers.
7. **Freeze evidence.** Pin source/data versions, hashes, parameters, result summaries, and known
   failures next to the admitted algorithm.

Initial bake-offs should be:

| Output | Candidates | Admission evidence |
|---|---|---|
| Active region + attack/decay/event count | Tono heuristics, `audio_samples` envelopes/onsets, a Linda baseline, Essentia black-box | Manual Punks boundary/event annotations, inter-rater spread, synthetic envelopes, gain/noise stress |
| Onset positions | `audio_samples` flux/complex ODF, Resonant flux, Stratum consensus, Tono envelope events | CPJKU onset annotations plus Punks one-shots/foley; timing and false-event analysis |
| Pitch/voicing/salience/stability | `audio_samples` YIN, Resonant YIN, clean implementation from the YIN paper | Synthetic sweeps/harmonics/noise, NSynth, pitched Punks samples, voiced/unvoiced and cents metrics |
| LUFS/true peak | Resonant, Tono, fresh standard implementation | ITU/EBU vectors and cross-rate/channel conformance; no tolerance chosen after seeing results |
| Stereo | small clean kernels informed by `audio-analyzer-rs` | Analytic mono, hard-pan, swapped, inverted, delayed and decorrelated pairs |
| Loop BPM/loopness | clean implementation, Essentia black-box, possibly specialized upstream | FSLD loop corpus plus one-shot negatives and abstention evaluation |
| Timbral similarity | MFCC/spectral/envelope summaries, learned method only later | Punks human triplets, same-source leakage controls, Recall@k/nDCG and explanation utility |

## License and provenance controls

Linda's proposed package license is `MIT OR Apache-2.0`, matching Punks
([Punks manifest](../../crates/punks-audio/Cargo.toml)). The compatibility posture is:

| Source | Declared license | Code policy |
|---|---|---|
| Resonant, Stratum | MIT OR Apache-2.0 | Algorithm-sized attributed source adaptation allowed after technical admission; no MIR-crate dependency. |
| dasp and focused math/FFT infrastructure | MIT OR Apache-2.0 | An exact infrastructure dependency or attributed adaptation may be allowed after dependency review. |
| `audio_samples`, `audio-processor-analysis`, `audio-analyzer-rs`, Tono | MIT | Algorithm-sized attributed source adaptation allowed; retain copyright and permission notices in copied/substantially derived files and distributions. No donor MIR-crate dependency. |
| Symphonia | MPL-2.0 | Existing dependency at host edge; do not copy source into permissive Linda files. |
| bliss-rs / aubio | GPL-3.0-only | No linking, copying, or adaptation into Linda; separate black-box oracle only. |
| Essentia | AGPL-3.0 or commercial agreement | No code or test copying under the permissive policy; separate black-box oracle or obtain explicit commercial/legal clearance. |

These rows summarize repository declarations, not a legal determination. Essentia also warns that
third-party dependencies require separate rights analysis, and its model artifacts have separate
licenses; the current models page must be checked per artifact
([licensing information](https://github.com/MTG/essentia/blob/master/doc/sphinxdoc/licensing_information.rst),
[model catalogue](https://essentia.upf.edu/models/)).

Linda should keep a machine-readable provenance ledger and human `NOTICE` document. Each derived
module record should include:

```text
Linda algorithm and version
origin kind: infrastructure dependency | adapted source | independent implementation | original
upstream repository + immutable commit + source paths
upstream copyright + SPDX license + retained notice path
primary paper/standard
summary of modifications
validation artifact versions and result report
reviewer and admission date
```

For GPL/AGPL or otherwise unsuitable implementations, use a clean implementation protocol:
derive the behavioral specification from papers/standards; do not copy source or test vectors from
the restricted repository; have Linda-owned fixtures; compare outputs by running a pinned external
binary. An executable's agreement is regression/conformance evidence, not ground truth.

Dataset provenance is independent of source-code provenance. FSD50K, for example, is curated under
CC BY but its individual clips include CC0, CC BY, CC BY-NC and Sampling+ terms
([official record](https://zenodo.org/records/4060432)). Do not redistribute a corpus or commit
audio fixtures merely because the annotations are public. Keep per-clip licenses and hashes, use
generated signals freely, and create a small redistributable Linda fixture set deliberately.

## Validation program

### Four evidence gates

Every descriptor reports four evidence levels separately:

1. **Analytic/spec conformance:** known signals, equations, standards and metamorphic properties.
2. **Differential conformance:** agreement with a pinned Essentia or other reference executable.
3. **Task validity:** performance against independently annotated public corpora.
4. **Punks utility:** performance and failure modes on the actual sample/SFX workflow, including
   human judgments where no objective ground truth exists.

Passing one gate does not imply another. Essentia's own guide explicitly notes that regression
reference values may come from an earlier implementation and are not necessarily correct ground
truth ([test policy](https://github.com/MTG/essentia/blob/master/FAQ.md#writing-tests)).

### Core deterministic suite

Every algorithm needs short, generated fixtures: silence, constants, impulses, clicks, sine/harmonic
stacks, missing fundamentals, AM/FM tones, chirps, white/pink noise, analytic attack/decay envelopes,
multi-hit signals, clipped/non-finite input, and stereo pairs with known correlation/polarity/delay.

Add metamorphic checks where semantically valid:

- gain, polarity, leading/trailing silence, channel swap and duplicated-channel transformations;
- resampling and chunk-boundary stability;
- time shifts and padding;
- no NaN/inf outputs and no panic for empty, tiny, extreme-rate, or malformed layouts;
- deterministic results within stated cross-architecture floating-point tolerances.

### Standards and public corpora

- **Loudness/true peak:** target the current ITU-R BS.1770 recommendation, not an implementation's
  self-description ([BS.1770-5](https://www.itu.int/rec/R-REC-BS.1770-5-202311-I/en)). Use official
  test material where redistribution permits and report absolute LU/dBTP error by rate and channel
  layout.
- **Onsets:** CPJKU's `onset_db` provides annotations from several published onset datasets but not
  all audio and has no single corpus-wide redistribution license
  ([dataset README](https://github.com/CPJKU/onset_db/blob/master/README.md)). Use precision,
  recall, F1 at predeclared ±25/50 ms windows, timing MAE, and breakdowns by percussive/pitched/mixed
  material. `mir_eval` defines one-to-one event matching and a default 50 ms window
  ([implementation](https://github.com/craffel/mir_eval/blob/main/mir_eval/onset.py)).
- **Pitch/timbre:** NSynth contains 305,979 four-second monophonic notes from 1,006 instruments with
  pitch, velocity, and instrument-family/source labels and instrument-disjoint splits
  ([official dataset](https://magenta.tensorflow.org/datasets/nsynth)). Use it for voicing/pitch and
  timbre stress, not as proof of field-SFX performance.
- **Loop tempo/key:** FSLD contains 9,455 Freesound loops with tempo/key/genre/instrumentation,
  expert annotations for a subset, and benchmark outputs
  ([official record](https://zenodo.org/records/3967852)). It is useful for loop BPM/role but is
  query-selected for loops, so Linda must add one-shot negatives and exact seam judgments before
  claiming loop detection. GiantSteps supplies independent EDM tempo and key annotations for song
  checks if that scope later becomes real
  ([tempo](https://github.com/GiantSteps/giantsteps-tempo-dataset),
  [key](https://github.com/GiantSteps/giantsteps-key-dataset)).
- **Broad SFX robustness/classification:** FSD50K contains 51,197 human-labeled clips across 200
  hierarchical sound classes with uploader-disjoint dev/eval sets, but only clip-level labels
  ([official record](https://zenodo.org/records/4060432)). It can test broad-domain retrieval/tag
  behavior, not onset timing, attack boundaries, or perceptual similarity ground truth.

### Punks-owned benchmark

Public corpora do not directly answer whether two kicks sound usefully similar, where a foley tail
becomes irrelevant, or which loop seam a sound editor prefers. Linda therefore needs a small,
versioned Punks benchmark with multiple raters:

- active start/end and salient event times;
- perceived attack class and decay/tail endpoint;
- pitched/unpitched, pitch stability and approximate note where applicable;
- transient/sustained/noisy/tonal judgments;
- loop/one-shot labels and preferred seam regions;
- timbral similarity triplets and retrieval relevance;
- stereo balance/correlation/side-energy and mono-compatibility problem labels.

Split by source pack/uploader/recording session so near-duplicates cannot leak across tuning and
evaluation. Preserve disagreement instead of manufacturing a single precise “truth.” The test
report should include per-class and per-duration failures, abstention coverage, and examples that a
Punks user can audit by ear.

Keep executable manifests such as `corpus/development.toml` and `corpus/holdout.toml`, require an
explicit `--split` in evaluation commands, and commit a checksum for each manifest. Tuning commands
must refuse the holdout split. If a clip from a normal Punks library enters research, ingestion must
be explicit and record rights/provenance; the evaluator must never silently harvest user libraries.

Freeze a stratified development/calibration split and a locked holdout split before choosing an
algorithm. The development split may tune thresholds, merge gaps, and detector choices; the
holdout split is never inspected during bake-off. Around 140/60 clips is a plausible split for a
200-clip seed, but category balance and source-pack separation matter more than the exact ratio.
Keep acoustic annotations (boundaries, attacks, merge/split, decay applicability) separate from
perceptual/product judgments such as which attack feels primary. Linda's formal primary remains
the earliest qualified attack.

Descriptor admission is a state machine:

```text
experimental → evidence-complete → profile-candidate → stable-in-profile
```

Each transition is represented in the profile manifest with descriptor/evidence versions,
specification and fixture hashes, the external evaluation report, dataset checksum, evaluated Linda
commit, and status. A recorded external report may be checked by normal CI without redistributing
restricted corpora or rerunning heavyweight oracles.

Recommended task metrics are onset P/R/F1 and timing MAE; trimming boundary MAE and active-region
IoU; pitch voicing F1, raw pitch/chroma accuracy and cents error; loop tempo exact/±1 plus metrical
Acc1/Acc2; similarity triplet accuracy, Recall@k and nDCG; tag mAP/d-prime; and confidence Brier/ECE.
Metric definitions and tolerances must be frozen before a candidate bake-off.

### Confidence and abstention

Do not expose correlation peaks or template margins as “confidence” merely because they lie in
`[0,1]`. Confidence-bearing descriptors need held-out reliability curves, Brier/ECE, and risk versus
coverage. If calibration is unsupported, return a diagnostic score with a precise name or no
confidence. Linda should prefer “not applicable: insufficient tonal salience” over a confident key
or pitch for a door slam.

### Performance

Benchmark complete pipeline throughput, peak memory, allocation count, and shared-IR savings on
x86-64 and ARM. Separate short one-shots from long ambiences. Punks analysis is a background task,
so deterministic bounded resource use matters more than claiming real-time processing. A public
algorithm is not admitted solely because it is fast; performance is evaluated after correctness and
applicability.

## Phased research/build recommendation

### Phase 0 — evidence infrastructure

- Freeze `AudioView`, coverage, observation semantics, recipe/version and provenance record.
- Build the generated-signal suite, external-oracle runner, dataset manifest format and benchmark
  report format.
- Label the first Punks sample/SFX corpus before tuning algorithms.
- Run dependency/license review and choose the transform spine through a measured bake-off.

Exit gate: the harness can compare multiple private candidates without exposing any public
descriptor API, and every input/result is reproducible from pinned hashes and recipes.

### Phase 1 — temporal morphology, attack events and stereo statistics

- Frame/window/envelope/shared spectral infrastructure only as demanded by public outputs.
- Silence and active-region boundaries; temporal attack/decay and temporal centroid.
- Qualified attack-event positions and count, with explicit localization resolution.
- Attack morphology, decay fit, temporal centroid, and active-span/active-time distinctions.
- Energy balance, mean-centered correlation, time-varying negative-correlation fraction, and
  side-energy fraction; no public width scalar.
- Adapt Tono vocabulary/kernels and compare `audio_samples`, Resonant and Stratum onset candidates.
- Adapt or independently implement the small stereo kernels, with analytic polarity, pan, delay and
  decorrelation fixtures.

The detector family is private Rust API but profile-bound semantics. A detector refactor that stays
within the existing event conformance contract may preserve the profile version; changing detector
family, peak-picking, merge policy, latency correction, or event identity requires a new evidence
version and normally a profile bump.

Exit gate: the selected outputs beat the predeclared baseline on the Punks corpus, survive onset
corpus checks, pass analytic stereo cases, and publish known level/noise/polyphony failure modes.

### Phase 2 — tonalness and pitch structure

- Tonalness with explicit unpitched/not-applicable behavior.
- Pitch salience and stability with abstention.
- Inharmonicity.

Exit gate: pitch/voicing generalizes beyond synthetic tones and all outputs are stable across
supported sample rates/channel policies, gain/noise conditions and representative pitched,
inharmonic and unpitched Punks sounds.

### Phase 3 — loop likelihood and timbral similarity

- Loop likelihood with honest abstention, using FSLD positives plus one-shot negatives.
- Sample similarity representation and distances selected by Punks human triplets and retrieval.
- Explain which feature families caused similarity; do not expose an opaque normalized vector as
  permanent ABI prematurely.

Exit gate: the loop classifier is evaluated against positives and negatives, and held-out source
packs show useful retrieval gains over simple MFCC/spectral baselines. Loop BPM and clean seam
suggestion remain separate later proposals rather than implicit parts of loop likelihood.

### Explicit deferrals

Do not build chords, predominant melody, generic song sections, genre/mood classifiers, model
inference, a streaming graph, plugin traits, a Symphonia adapter crate, or a multi-crate Linda
workspace in the initial project. Do not absorb Stratum's DJ stack merely to advertise BPM/key.
Do not add public loudness, generic spectral-vector, MFCC/GFCC/chroma/CQT, or broad descriptor
catalogue work outside the locked Phase 1–3 outputs; such primitives may exist internally when a
phase output requires them. Each deferred public capability is a later proposal requiring a Punks
use case, suitable data, and its own license/evidence review.

## Final recommendation

Proceed with Linda as a **curated, validated sample/SFX MIR library**, not a code dump and not an
Essentia rewrite.

The credible “hodgepodge” is at the research bench, where several upstream-derived candidates
compete behind one Linda-owned specification. The shipped library contains only the smallest
winner for each descriptor, its provenance, and its evidence. Tono is the best first vocabulary and
metering donor; `audio_samples` is the strongest broad permissive onset/YIN/HPSS candidate;
Resonant is a cohesive but young permissive source quarry, not a trusted foundation;
`audio-processor-analysis` and
`audio-analyzer-rs` are experimental idea sources; Stratum should remain a specialized DJ
reference/source quarry; focused math/FFT dependencies and possibly dasp are optional low-level
machinery; Symphonia stays at decode; bliss and Essentia stay
outside the permissive code graph.

The first implementation milestone should not be “50 algorithms.” It should be one vertical slice:
complete/window-aware PCM input → validated Phase 1 boundaries/temporal centroid/attack/decay/attack
events/transient morphology/stereo statistics → typed observations with applicability/version/
provenance → Punks generated facts. If that slice survives the evidence gates and improves actual
browsing, Linda has earned the right to grow.

The staged public profile is deliberately narrower at first:

```text
SfxV1Alpha1: coverage, activity, attack events
SfxV1Alpha2: + attack morphology
SfxV1Alpha3: + decay fit, temporal centroid
SfxV1Alpha4: + stereo statistics
SfxV1:       evidence-complete integrated profile
```

Each descriptor must be evidence-admitted before entering an alpha report. The alpha label describes
profile integration maturity, not permission to expose undefined descriptor semantics. Crate
identity, profile identity, and evidence admission state remain independent axes; Punks stores the
profile's durable machine ID and recomputes stale generated facts rather than translating values
between semantic profiles.
