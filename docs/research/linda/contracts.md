# Boundaries and analysis contracts

Status: design, 2026-12-14, partly implemented. `crates/linda` has coverage, active region, levels (sample peak, RMS, crest, side energy, band balance) that can be measured in regions and merged, two experimental one-shot profiles and their comparisons. `crates/linda-wasm` returns the same states to JavaScript. `punks-cli similar --json` follows the rules below. Everything else here is a target. Decided in [0006](docs/adr/0006-shared-measurement-and-comparison-library.md).

## Who owns what

| Concern | Punks | Linda | Acetate |
|---|---|---|---|
| Finding, decoding and caching files | owns | never sees a file | owns |
| Mono mix, resampling for analysis | passes source PCM | owns, as part of a profile | passes source PCM |
| Meaning of a measurement | reads it | owns | reads it |
| How a representation is made and compared | calls it | owns | calls it |
| Storing representations, shortlists, re-ranking order | owns | defines identity and size only | owns |
| Threads, cancellation, progress | owns | none | owns |
| Trims, cues, edits, comps | suggests, user confirms | reports frames only | owns |
| Playing sound, listening tests | owns | none | owns |

Two consequences are easy to miss. Linda's frames are relative to the buffer it was given, so a host that passes a selection adds the selection's start itself. And a host stores the representation's identity next to every stored value, so a new version is recomputed and never compared with an old one.

## An analysis report

Illustrative values, not real output.

```json
{
  "profile": { "id": 3, "name": "one-shot" },
  "coverage": { "start_frame": 0, "end_frame": 19200, "source_frames": 19200, "sample_rate": 48000 },
  "measurements": {
    "active_duration": { "status": "measured", "value": 218.4, "unit": "ms" },
    "attack_time": { "status": "measured", "value": 3.2, "unit": "ms" },
    "fundamental": { "status": "estimated", "value": 52.8, "unit": "Hz", "resolution": 1.5 },
    "decay_time": { "status": "not_applicable", "reason": "no_decay_after_peak" },
    "integrated_loudness": { "status": "insufficient_coverage", "reason": "needs_whole_source" }
  },
  "events": [ { "type": "attack", "frame": 128, "resolution_frames": 64 } ]
}
```

| Status | Meaning | Carries |
|---|---|---|
| `measured` | Follows from the samples by definition | value, unit |
| `estimated` | Output of a detector or fit that can be wrong | value, unit, resolution |
| `not_applicable` | The question makes no sense for this sound | reason |
| `insufficient_coverage` | It does, but not from this part of the source | reason |
| `failed` | Something went wrong | reason |

Rules:

- A missing value is never `0`, an empty string or an absent key. A caller must be able to tell "silent" from "not measured".
- Whole-file claims require coverage from frame 0 to a known end. `source_frames` is absent when the length is unknown.
- `resolution` says how finely a detector can place something. It is not a confidence interval.
- A `confidence` field appears only where held-out data shows that it is calibrated.

## A comparison

Illustrative values.

```json
{
  "profile": { "id": 7, "name": "one-shot-similarity" },
  "distance": 0.41,
  "parts": {
    "attack": { "status": "measured", "distance": 0.12 },
    "tail": { "status": "measured", "distance": 0.77 },
    "duration_ratio": { "status": "measured", "value": 1.6, "unit": "candidate/reference" },
    "pitch_difference": { "status": "not_applicable", "reason": "reference_is_unpitched" }
  }
}
```

- Results are distances: 0 is identical and larger is further. They are not percentages and not probabilities. Turning a distance into a score of "0.87" would invite reading it as 87% certain.
- Distances compare only within one profile.
- A part is published once it has its own test. Attack and tail have a first one in M0. Pitch and timbre do not yet.
- What to do about a long tail ("shorten it" or "keep searching") is the caller's decision.

## Finding out what is supported

A later command-line tool lists its profiles, measurements, units and limits as JSON, so that a caller can ask instead of reading source. It decodes files itself. The library never does.

## Deliberately absent

A generic analysis graph, plugin interface, vector database, model runtime and MCP server. Each would need a consumer first.
