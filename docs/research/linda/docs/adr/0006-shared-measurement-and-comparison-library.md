# Linda is a shared measurement and comparison library

Status: accepted as a direction, 2026-12-14.

Linda was planned as a sample and SFX analysis library with Punks as its first user. It becomes the common audio measurement and comparison library for several applications instead. Punks is the first consumer and needs retrieval. Acetate is a later consumer and needs editing, production and reference comparison. Teardown, which analyses whole songs in the browser, is another. Linda observes audio; applications decide what to do with the observations.

The implementation stays in Rust, with a C ABI as a planned public interface, because later consumers are not all written in Rust. The ABI is designed now and built when a second consumer needs it.

Linda does not wait for [M0](../../../../similarity-m0.md) to settle which algorithm is best. Being able to replace, version and compare methods is worth more than getting the first one right, so the core exists now with experimental profiles.

## What changes in earlier records

Records 0001 to 0005 are left as written. This one takes precedence where they disagree.

| Earlier decision | Where | Now |
|---|---|---|
| Decoder-independent borrowed PCM in, typed observations out | 0001 | Kept |
| Half-open `u64` frame coordinates, explicit coverage | 0001 | Kept |
| Every public descriptor needs an evidence bundle | 0001, 0004 | Kept |
| Synchronous, CPU-only, host owns threads | 0001 | Kept |
| `MIT OR Apache-2.0`, no GPL or AGPL source | 0002 | Kept |
| No scalar `transientness` or `width` | 0003 | Kept |
| Holdout frozen before tuning | 0004 | Kept, and strengthened: near copies must not cross the split either |
| Profile IDs are durable and never reused; stale results are recomputed | 0005 | Kept, and extended to similarity representations |
| One public profile, for SFX | 0001 | Superseded. Several profiles over time, each admitted on its own evidence. One-shots come first |
| Similarity last | [audit](../../../linda-landscape-audit.md), phase 3 | Superseded. Similarity comes first |
| No FFI | audit, "Locked project definition" | Superseded by a separate C ABI layer |
| No Linda-owned unsafe code | 0001 | Narrowed. The core forbids it; the C ABI layer may use it, only for crossing the boundary |
| Separate repository from the start | [boundary](../../external-boundary.md), 0001 | Deferred. Linda is `crates/linda` in the Punks repository, with no dependency on Punks, until a second consumer uses it |
| Public means evidence-complete | 0001, 0004 | Relaxed for experimental profiles, which may be public if marked so everywhere a person or program sees them |
| One crate | audit, "One crate first" | Kept until the C ABI exists. That layer is a second crate, because the core's ban on unsafe code has to be enforceable |
| No model runtime | 0001, audit | Kept for the core. A host may supply an embedding computed elsewhere; Linda does not run models |

## What Linda does not own

Files, decoding, databases, caches, playback, projects, edits, user intent and agent orchestration. The [contracts](../../contracts.md) list who owns what.

## Three things, kept apart

A **measurement** is a claim about the sound, with a unit, that a person or agent may act on: attack time, active duration, fundamental frequency. Each needs its own evidence.

A **representation** exists to be compared: a grid of 256 levels, or a small auditory image. It has an identity and a version, and the evidence is about the comparisons it produces. Its single numbers are not published as measurements.

A **comparison** says how far apart two representations are for a stated purpose: the whole sound, only its attack, only its tail. One representation can serve several.

## Rules for the C ABI

These constrain the Rust API now, so that the ABI can be added without reshaping it.

- Fixed-width integers and `f32`/`f64`; no Rust layouts, no `bool`, no bare `enum` in structures.
- Borrowed interleaved or planar PCM, never copied without need and never kept after the call returns.
- The caller supplies output memory, or calls a paired free function for an opaque handle.
- Structures begin with their size, so fields can be added.
- Every call returns a status code. A panic never crosses the boundary.
- Calls work on whole buffers or batches, never one sample or one bin at a time.
- No global state. One handle belongs to one thread at a time.

## Consequences

`punks-bench` uses Linda's recipes and varies their parameters, so what is measured is what ships. A test checks that the profiles rank sounds exactly as the benchmarked systems do.

A changed recipe gets a new profile id. Punks then recomputes what it stored under the old one.

Standards-based measurements for Acetate, such as loudness and true peak, are judged by conformance to ITU-R BS.1770, not by similarity benchmarks.

No application's current work waits for Linda.
