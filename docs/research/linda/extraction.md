# Proposal: give Linda its own repository

Date: 2026-12-15. Status: **proposal, nothing moved.** Owner's decision.

The plan was to wait until a second application uses the same Linda. It nearly does: Punks searches with it natively, and Teardown measures with it in the browser, in an [experiment that is off by default](https://github.com/Carnival-Science/ttdown/pull/74) and not merged.

**Recommendation: extract after that pull request is merged**, not before. If it is declined, Linda has one user again and moving it only adds work.

## What moves to `Carnival-Science/Linda`

| Path here | There | Why |
|---|---|---|
| `crates/linda`, `crates/linda-wasm` | the same | The library. Neither depends on Punks |
| `.github/workflows/linda.yml`, `.gitattributes` lines | the same | The platform and browser checks |
| `docs/research/linda/`, `docs/research/linda-landscape-audit.md` | `docs/` | Its decisions and their history |

## What stays

| Path | Why |
|---|---|
| `crates/punks-bench` | Builds its corpus with Punks' decoder and tests what Punks ships. It would need a decoder of its own in Linda's repository, which Linda deliberately has not |
| `docs/similarity-m0.md`, the benchmark audit | Reports about that benchmark. Linda's documents can link to them |
| `punks-core::similarity`, `punks-cli` | Storage and search are Punks' |

`linda-ffi` should not be created until Acetate needs it.

## History

Keep it, with [`git filter-repo`](https://github.com/newren/git-filter-repo) on a fresh clone, selecting the paths above. Commits that also touched other crates are kept with only Linda's part. Commit ids change, so the new README should name the last Punks commit before the move. `SOURCE.txt` in Teardown points at a Punks commit and build, which stay valid.

## How the applications would depend on it

- **Punks:** `linda = { git = "…/Linda", rev = "…" }`. A full revision, not a branch, so that indexes change only on purpose.
- **Teardown:** the files built by Linda's own workflow, copied in with their hashes, as now.

Packages on crates.io and npm can wait until a profile is no longer experimental. The names `linda` and `linda-wasm` should be checked before anyone gets attached to them.

## Before moving

1. **Licence files.** The crates say `MIT OR Apache-2.0`, but this repository only contains the MIT text, with "punks authors" as the holder. Linda needs both texts and its own line.
2. **Consent.** Every commit in this repository is by one person, so nobody else has to agree. Check again on the day.
3. **The name of the first release.** `0.1.0` is what Teardown has vendored. Any change to what it returns needs a new number.
4. **A break in the checks.** `punks-bench` has the test that Linda's profiles rank sounds like the systems that were measured. It stays with the benchmark and then tests a pinned Linda, so a change to a profile is caught when Punks updates, not when Linda changes. Linda's stored references catch it earlier.

Moving takes a few hours, most of it checking. Undoing it means vendoring Linda back into Punks.
