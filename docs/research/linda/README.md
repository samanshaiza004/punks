# Linda: an earlier analysis-library plan

Status: historical research from August 2026, kept for reference. Linda was never
built, and nothing in Punks depends on it.

Linda was to be a separate Rust library for measuring sound samples, with Punks as
its first user. The documents are unchanged apart from links that no longer
resolved.

| document | covers |
|---|---|
| [Landscape audit](../linda-landscape-audit.md) | existing Rust audio-analysis projects, licences, validation plan, phases |
| [Vocabulary](CONTEXT.md) | terms the plan defines |
| [Boundary with Punks](external-boundary.md) | why it would live in its own repository |
| [0001](docs/adr/0001-validated-sfx-profile-boundary.md), [0002](docs/adr/0002-permissive-source-provenance-boundary.md), [0003](docs/adr/0003-temporal-morphology-and-stereo-statistics.md), [0004](docs/adr/0004-profile-bound-detector-and-holdout-evidence.md), [0005](docs/adr/0005-durable-profile-identity-and-semantic-invalidation.md) | decisions made for Linda |

## How it relates to the current direction

The [roadmap](../../roadmap.md) supersedes it where they differ:

- Linda put similarity in its last phase. Punks now puts it first.
- Linda was to be a separate repository. Where analysis code should live is an
  open decision again.

Parts that still apply to the [similarity research](../../similarity-m0.md): judge
methods by human comparisons and retrieval, split data by sample pack and lock a
holdout before tuning, keep GPL and AGPL code out, and never harvest a user's
library silently.

Statements about other projects describe their state when audited on 2026-08-21.
