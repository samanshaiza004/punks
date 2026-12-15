# Linda: shared audio measurement and comparison

Status: a small experimental core exists in [`crates/linda`](../../../crates/linda), with
[JavaScript bindings](../../../crates/linda-wasm). Punks searches with it, and Teardown has
an [experiment](https://github.com/Carnival-Science/ttdown/pull/74) that measures with it. No profile has passed the evidence the research plan asks for.

Linda is a Rust library, later with a C interface, that measures and compares audio for
several applications. Punks is its first consumer. Acetate and Teardown are later ones.

| current document | covers |
|---|---|
| [0006](docs/adr/0006-shared-measurement-and-comparison-library.md) | the direction, and which earlier decisions it keeps or replaces |
| [Boundaries and contracts](contracts.md) | who owns what, and what reports look like |
| [Research plan](research-plan.md) | tasks, candidates, decision rule, roadmap |
| [Teardown](teardown-parity.md) | what a whole-song consumer needs, and how its first measurements compare |
| [Its own repository](extraction.md) | a proposal: what would move, when and how |

## Earlier plan, August 2026

Linda was first planned as a sample-analysis library for Punks alone. These documents
are unchanged apart from links that no longer resolved. Where they disagree with 0006,
0006 applies.

| document | covers |
|---|---|
| [Landscape audit](../linda-landscape-audit.md) | existing Rust audio-analysis projects, licences, validation plan, phases |
| [Vocabulary](CONTEXT.md) | terms the plan defines |
| [Boundary with Punks](external-boundary.md) | why it would live in its own repository |
| [0001](docs/adr/0001-validated-sfx-profile-boundary.md), [0002](docs/adr/0002-permissive-source-provenance-boundary.md), [0003](docs/adr/0003-temporal-morphology-and-stereo-statistics.md), [0004](docs/adr/0004-profile-bound-detector-and-holdout-evidence.md), [0005](docs/adr/0005-durable-profile-identity-and-semantic-invalidation.md) | decisions made for that plan |

Statements about other projects describe their state when audited on 2026-08-21.
