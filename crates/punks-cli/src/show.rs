//! What people and programs get to read.

use std::fmt::Write;
use std::path::Path;

use punks_core::similarity::{
    Case, IndexReport, Match, MatchPart, PreparedQuery, Query, Replayed, SearchMethod,
};
use punks_core::ScanSummary;
use serde_json::{json, Value};

pub fn index(files: &ScanSummary, report: &IndexReport, list_failures: bool) -> String {
    let mut out = String::new();
    let w = &mut out;
    let _ = writeln!(
        w,
        "{} files: {} new, {} changed, {} moved, {} gone",
        report.files, files.added, files.modified, files.moved, files.missing
    );
    let _ = writeln!(
        w,
        "{} distinct sounds can be searched; {} analyzed now in {:.0} s",
        report.sounds, report.analyzed, report.seconds
    );
    for (reason, n) in &report.skipped {
        let why = match reason.as_str() {
            "too_long" => format!("longer than {} s, so not one-shots", linda::MAX_SECONDS),
            "silent" => "silent".into(),
            other => other.into(),
        };
        let _ = writeln!(w, "{n} left out: {why}");
    }
    if files.errors > 0 {
        let _ = writeln!(w, "{} could not be read", files.errors);
    }
    if !report.failed.is_empty() {
        let hint = if list_failures {
            ":"
        } else {
            "; list them with --failures"
        };
        let _ = writeln!(w, "{} could not be decoded{hint}", report.failed.len());
        if list_failures {
            for (path, why) in &report.failed {
                let _ = writeln!(w, "  {}: {why}", path.display());
            }
        }
    }
    out
}

pub fn index_json(root: &Path, files: &ScanSummary, report: &IndexReport) -> Value {
    json!({
        "library": root,
        "files": report.files,
        "new": files.added,
        "changed": files.modified,
        "moved": files.moved,
        "gone": files.missing,
        "unreadable": files.errors,
        "searchable_sounds": report.sounds,
        "analyzed_now": report.analyzed,
        "skipped": report.skipped,
        "failed": report.failed.iter()
            .map(|(path, why)| json!({ "path": path, "reason": why }))
            .collect::<Vec<_>>(),
        "seconds": report.seconds,
    })
}

pub fn similar(root: &Path, query_ms: f64, results: &[(SearchMethod, Vec<Match>)]) -> String {
    let mut out = String::new();
    let w = &mut out;
    for (n, (method, found)) in results.iter().enumerate() {
        if results.len() > 1 {
            let gap = if n > 0 { "\n" } else { "" };
            let _ = writeln!(w, "{gap}{}", method.name());
        }
        if found.is_empty() {
            let _ = writeln!(w, "Nothing to show.");
            continue;
        }
        let parts = found.iter().any(|m| m.attack.is_some());
        let columns = if parts { "  attack    tail" } else { "" };
        let _ = writeln!(w, "  #  distance{columns}     length  sound");
        for (i, m) in found.iter().enumerate() {
            let _ = write!(w, "{:3}  {:8.2}", i + 1, m.distance);
            if parts {
                for part in [m.attack, m.tail] {
                    let _ = match part {
                        Some(d) => write!(w, "{d:8.2}"),
                        None => write!(w, "{:>8}", "-"),
                    };
                }
            }
            let path = m.path.strip_prefix(root).unwrap_or(&m.path);
            let _ = write!(w, "  {:6.0} ms  {}", m.active_ms, path.display());
            let _ = match m.copies.len() {
                0 => writeln!(w),
                1 => writeln!(w, "  (and 1 copy)"),
                n => writeln!(w, "  (and {n} copies)"),
            };
        }
    }
    let _ = writeln!(w, "\nThe query lasts {query_ms:.0} ms.");
    out
}

/// Follows Linda's `docs/contracts.md` (https://github.com/Carnival-Science/Linda): every value says whether it was
/// measured or why it was not.
pub fn similar_json(
    root: &Path,
    query: &Query,
    prepared: &PreparedQuery,
    part: MatchPart,
    results: &[(SearchMethod, Vec<Match>)],
) -> Value {
    let distance = |d: Option<f32>| match d {
        Some(d) => json!({ "status": "measured", "distance": d }),
        None => json!({ "status": "not_applicable", "reason": "unsupported_by_profile" }),
    };
    let methods: Vec<Value> = results
        .iter()
        .map(|(method, found)| {
            let results: Vec<Value> = found
                .iter()
                .enumerate()
                .map(|(i, m)| {
                    json!({
                        "rank": i + 1,
                        "path": m.path,
                        "asset_id": m.asset_id,
                        "copies": m.copies,
                        "instrument": m.instrument,
                        "distance": m.distance,
                        "parts": { "attack": distance(m.attack), "tail": distance(m.tail) },
                        "active_duration": {
                            "status": "measured", "value": m.active_ms, "unit": "ms"
                        },
                    })
                })
                .collect();
            json!({
                "method": method.name(),
                "profile": {
                    "id": method.profile().id(),
                    "name": method.profile().name(),
                    "status": "experimental",
                },
                "results": results,
            })
        })
        .collect();
    json!({
        "library": root,
        "query": {
            "path": query.path,
            "start_seconds": query.selection.map(|s| s.0),
            "duration_seconds": query.selection.map(|s| s.1),
            "active_duration": {
                "status": "measured", "value": prepared.active_ms, "unit": "ms"
            },
        },
        "match": part,
        "distance_scale": "0 is identical, about 1 is usual for unrelated sounds; comparable only within one method and match",
        "methods": methods,
    })
}

type Outcome = Result<Vec<Replayed>, String>;

/// How many results a person would look through.
const LOOKED_AT: usize = 10;

pub fn cases(kept: &[Case], replayed: &[Outcome]) -> String {
    let mut out = String::new();
    let w = &mut out;
    let ranks = |r: &[Option<usize>]| match r.is_empty() {
        true => "-".into(),
        false => r
            .iter()
            .map(|r| r.map_or("gone".into(), |r| r.to_string()))
            .collect::<Vec<_>>()
            .join(", "),
    };
    for (n, (case, outcome)) in kept.iter().zip(replayed).enumerate() {
        let name = case.query.path.file_name().unwrap_or_default();
        let _ = write!(w, "{}. {}", n + 1, name.to_string_lossy());
        if let Some((start, length)) = case.query.selection {
            let _ = write!(w, " at {start} s for {length} s");
        }
        let _ = match case.part {
            MatchPart::All => Ok(()),
            MatchPart::Attack => write!(w, ", attack only"),
            MatchPart::Tail => write!(w, ", tail only"),
        };
        let _ = match case.note.is_empty() {
            true => writeln!(w),
            false => writeln!(w, ": {}", case.note),
        };
        match outcome {
            Err(e) => {
                let _ = writeln!(w, "   cannot be repeated: {e}");
            }
            Ok(all) => {
                for r in all {
                    let _ = writeln!(
                        w,
                        "   {:9} good at {:12} bad at {}",
                        r.method.name(),
                        ranks(&r.good),
                        ranks(&r.bad)
                    );
                }
            }
        }
    }
    let _ = writeln!(
        w,
        "\nIn the top {LOOKED_AT}:            good       bad    (higher good and lower bad is better)"
    );
    for method in SearchMethod::ALL {
        let (good, bad) = tally(replayed, method);
        let _ = writeln!(
            w,
            "   {:12} {:>10} {:>9}",
            method.name(),
            format!("{} of {}", good.0, good.1),
            format!("{} of {}", bad.0, bad.1)
        );
    }
    let _ = writeln!(
        w,
        "Cases favour the method that found them, so judge results from each."
    );
    out
}

/// `(in the top ten, in all)` for good and for bad sounds still in the index.
fn tally(replayed: &[Outcome], method: SearchMethod) -> ((usize, usize), (usize, usize)) {
    let count = |of: &dyn Fn(&Replayed) -> Vec<Option<usize>>| {
        let ranks: Vec<usize> = replayed
            .iter()
            .flatten()
            .flatten()
            .filter(|r| r.method == method)
            .flat_map(of)
            .flatten()
            .collect();
        (
            ranks.iter().filter(|r| **r <= LOOKED_AT).count(),
            ranks.len(),
        )
    };
    (count(&|r| r.good.clone()), count(&|r| r.bad.clone()))
}

pub fn cases_json(kept: &[Case], replayed: &[Outcome]) -> Value {
    let all: Vec<Value> = kept
        .iter()
        .zip(replayed)
        .map(|(case, outcome)| match outcome {
            Ok(methods) => json!({ "case": case, "ranks_now": methods }),
            Err(e) => json!({ "case": case, "error": e }),
        })
        .collect();
    json!({ "cases": all })
}
