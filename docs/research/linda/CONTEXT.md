# Linda audio analysis

Linda is a decoder-independent Rust library that makes evidence-backed observations about production sound and samples. This glossary is staged in the Punks research area and moves to Linda's separate repository when that repository is created.

## Language

**Analysis profile**:
A versioned, cohesive recipe whose result meanings and numerical expectations are validated together. The profile itself fixes v0.x semantics; configuration appears only when an evidenced semantic choice has a real consumer.
_Avoid_: Algorithm bundle, configurable pipeline, preset

**Descriptor**:
A specified observation about audio with defined units, channel policy, applicability, numerical tolerance, provenance, and validation evidence.
_Avoid_: Feature, metric, algorithm

**Stable descriptor**:
A descriptor admitted to Linda's public contract after its required evidence and provenance records pass review and automated checks.
_Avoid_: Finished algorithm, supported metric

**Experimental descriptor**:
A private candidate whose implementation or evidence is incomplete. It is not part of Linda's public contract.
_Avoid_: Beta descriptor, unstable public feature

**Evidence bundle**:
The specification, provenance, mathematical definition, units, deterministic fixtures, reference comparison, applicable corpus evaluation, failure modes, confidence semantics, and numerical tolerances required to stabilize a descriptor.
_Avoid_: Test coverage, benchmark results

**Incorporation mode**:
The recorded relationship between a Linda implementation and prior work: adapted source, translated implementation, independent implementation, paper-derived algorithm, or original Linda algorithm.
_Avoid_: Inspired by, borrowed, stolen

**SFX profile**:
Linda's initial public analysis profile for production sound and samples. Its initial entry point is `analyze_sfx(audio)` with no algorithm selection or configuration object.
_Avoid_: Essentia clone, DSP toolkit

**Profile manifest**:
The machine-readable mapping from one SFX profile version to the exact descriptor evidence versions that define it.
_Avoid_: Crate version, lockfile

**Profile identity**:
A durable, never-reused machine ID for the semantic meaning of a complete SFX profile. It is persisted with generated results and is independent of Linda's crate version and evidence admission status.
_Avoid_: Package version, display name, migration version

**Frame index**:
An integer source-relative frame boundary represented with `u64`.
_Avoid_: Timestamp, sample position

**Frame position**:
A source-relative position expressed in frame units that may be fractional, used when a weighted statistic such as temporal centroid does not fall on an integer frame.
_Avoid_: Floating-point seconds, approximate sample index

**Frame region**:
A source-relative half-open interval `[start, end)` of frame coordinates. Frames, not floating-point seconds, are authoritative.
_Avoid_: Time range, inclusive range, sample range

**Analysis coverage**:
The source-relative frame interval actually observed by Linda, with optional source length. Full-asset coverage is derived only when the interval starts at zero and spans a known source length.
_Avoid_: Full-file flag, analysis duration

**Estimated frame region**:
A frame region whose boundaries are detector estimates accompanied by a localization resolution. Resolution describes detector granularity, not a confidence interval or perceptual truth claim.
_Avoid_: Sample-accurate region, error bar

**Estimated frame position**:
A potentially fractional source-relative position accompanied by detector localization resolution. Interpolation refines a hop-grid estimate without claiming sample-accurate or perceptual certainty.
_Avoid_: Exact onset, confidence interval

**Attack event**:
A qualified acoustic attack produced by the versioned Linda onset procedure. It is not a semantic label such as a drum hit, note, or source event.
_Avoid_: Event, onset truth, detected object

**Transient morphology**:
The typed family of active boundaries, attack crossings, rise time, decay fit, centroid, and attack-event structure. Linda does not reduce this family to one scalar transientness score.
_Avoid_: Transientness, punch score

**Stereo statistics**:
Orthogonal measurements over an explicitly stereo layout: energy balance, mean-centered correlation, time-varying correlation behavior, and side-energy fraction. Linda does not call any one of them width.
_Avoid_: Width, stereo image score

**Profile-bound detector**:
The private onset implementation and its frame, threshold, peak-picking, merge, and latency rules whose observable event contract belongs to a profile evidence version.
_Avoid_: Swappable detector, implementation detail

**Locked holdout**:
A stratified, source-separated evaluation split frozen before algorithm tuning. It is not inspected during candidate selection and is used for final admission evidence.
_Avoid_: Test set, tuning corpus

**Admission state**:
The evidence lifecycle of a descriptor: experimental, evidence-complete, profile-candidate, or stable-in-profile.
_Avoid_: Public means stable, release status

**Semantic invalidation**:
The rule that generated Linda results from an older profile identity become stale and are recomputed; their values are never translated into the newer profile's meaning.
_Avoid_: Value migration, compatibility conversion

**Profile prerelease**:
An alpha, beta, or release-candidate integration stage whose fields have descriptor evidence but whose complete profile has not yet reached stable-in-profile status.
_Avoid_: Experimental descriptor, Cargo stability

**Not-applicable outcome**:
A valid result stating that a descriptor cannot responsibly measure the supplied audio, with a reason such as silence, insufficient active audio, unsupported channel layout, or no stable pitch.
_Avoid_: Zero value, missing result, analysis error

**Generated fact**:
A Punks-owned, disposable scalar or textual observation adapted from a Linda report. It is distinct from user corrections and file metadata.
_Avoid_: Metadata, detected truth

**Waveform annotation**:
A Punks-owned source-relative region or event adapted from a Linda report for inspection and navigation. It never changes audio content by itself.
_Avoid_: Edit, trim, cue write

**Offline analysis**:
Input-size-dependent work that may allocate and has no audio-callback deadline guarantee. Future bounded-memory streaming remains offline analysis.
_Avoid_: Real-time DSP, callback-safe analysis

**External evaluation report**:
A recorded successful evaluation of one evidence version against pinned reference tools or corpora that ordinary CI cannot redistribute or rerun. Its existence and exact profile mapping are checked before stabilization.
_Avoid_: CI pass, benchmark log
