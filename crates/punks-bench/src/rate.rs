//! The listening test that matches the product's promise: the original is not in
//! the library, so is anything the search returns good enough to use instead?
//!
//! Results of every system are pooled, so each sound is rated once however many
//! systems found it, and two random sounds of the same instrument are slipped in
//! to show what picking blindly would score.

use std::collections::BTreeMap;
use std::fmt::Write;
use std::path::Path;

use serde::{Deserialize, Serialize};

use crate::corpus::{Category, Entry, Pcm};
use crate::dsp::Rng;
use crate::engine::{Bank, System};
use crate::listen::{alternatives, page, references, save};
use crate::methods::Clip;
use crate::stats::{estimate, mean};
use punks_core::similarity::parallel;

/// "A viable substitute" on the page's 0-4 scale.
const VIABLE: u8 = 3;
const CONTROL: &str = "random, same instrument";

#[derive(Serialize, Deserialize)]
pub struct Key {
    test: String,
    depth: usize,
    trials: Vec<Trial>,
}

#[derive(Clone, Serialize, Deserialize)]
struct Trial {
    reference: String,
    pack: String,
    class: Option<String>,
    /// The sounds, in the order presented.
    candidates: Vec<String>,
    /// System -> its results as positions in `candidates`, best first.
    results: BTreeMap<String, Vec<usize>>,
    /// Index of the earlier trial this repeats in another order.
    repeat_of: Option<usize>,
}

#[derive(Deserialize)]
pub struct Ratings {
    test: String,
    rater: String,
    /// One list per trial, 0-4 per candidate. `None` where nothing was given.
    answers: Vec<Vec<Option<u8>>>,
}

/// A system's name and the samples it returned, best first.
type Found = (String, Vec<usize>);

pub fn build(
    entries: &[Entry],
    pcm: &Pcm,
    systems: &[&'static System],
    wanted: usize,
    depth: usize,
    out: &Path,
) -> Result<(), String> {
    let load = |i: usize| pcm.load(entries[i].audio);
    let bank = Bank::build(systems, entries.len(), |i| load(i).map(Clip::new))?;
    let chosen: Vec<usize> = references(entries).into_iter().take(wanted).collect();
    let found: Vec<Vec<Vec<usize>>> = parallel(chosen.len(), |r| {
        systems
            .iter()
            .map(|s| {
                let mut top = Vec::new();
                let mut groups = Vec::new();
                // Near copies of one result count as one result.
                for i in alternatives(&bank, s, entries, chosen[r]) {
                    if !groups.contains(&entries[i].group) {
                        groups.push(entries[i].group);
                        top.push(i);
                    }
                    if top.len() == depth {
                        break;
                    }
                }
                top
            })
            .collect()
    });
    let mut rng = Rng::new(33);
    let (mut trials, mut sounds) = (Vec::new(), Vec::new());
    let mut present = |r: usize, results: &[Found], repeat_of, rng: &mut Rng| {
        let mut pool: Vec<usize> = results.iter().flat_map(|(_, v)| v.clone()).collect();
        pool.sort_unstable();
        pool.dedup();
        rng.shuffle(&mut pool);
        let at = |i: &usize| pool.iter().position(|p| p == i).expect("pooled");
        let name = |i: usize| entries[i].path.display().to_string();
        trials.push(Trial {
            reference: name(r),
            pack: entries[r].pack.clone(),
            class: entries[r].class.clone(),
            candidates: pool.iter().map(|&i| name(i)).collect(),
            results: results
                .iter()
                .map(|(s, v)| (s.clone(), v.iter().map(at).collect()))
                .collect(),
            repeat_of,
        });
        sounds.push(std::iter::once(r).chain(pool).collect());
    };
    // (position in the test, reference, results)
    let mut shown: Vec<(usize, usize, Vec<Found>)> = Vec::new();
    let mut at = 0;
    for (&r, found) in chosen.iter().zip(found) {
        let e = &entries[r];
        let control = (0..10_000)
            .map(|_| rng.below(entries.len()))
            .filter(|&i| {
                let o = &entries[i];
                o.class == e.class && o.group != e.group && o.category == Category::OneShot
            })
            .take(2)
            .collect();
        let results: Vec<Found> = systems
            .iter()
            .map(|s| s.name.to_owned())
            .zip(found)
            .chain([(CONTROL.to_owned(), control)])
            .collect();
        present(r, &results, None, &mut rng);
        shown.push((at, r, results));
        at += 1;
        // Every tenth reference, one from a while ago comes back in another
        // order. Spreading repeats out keeps them in a test stopped early.
        if shown.len().is_multiple_of(10) {
            let (first, r, results) = &shown[shown.len() - 8];
            present(*r, results, Some(*first), &mut rng);
            at += 1;
        }
    }
    if shown.is_empty() {
        return Err("no one-shots to use as references".into());
    }
    let (test, html) = page(include_str!("rate.html"), &load, &sounds)?;
    eprintln!(
        "{} references, {} ratings to give",
        trials.len(),
        trials.iter().map(|t| t.candidates.len()).sum::<usize>()
    );
    let key = Key {
        test,
        depth,
        trials,
    };
    save(out, "rate.html", html, &key)
}

pub fn report(key: &Key, raters: &[Ratings]) -> Result<String, String> {
    for r in raters {
        let fits = |(a, t): (&Vec<_>, &Trial)| a.len() == t.candidates.len();
        if r.test != key.test
            || r.answers.len() != key.trials.len()
            || !r.answers.iter().zip(&key.trials).all(fits)
        {
            return Err(format!(
                "{} answered a different test than this key",
                r.rater
            ));
        }
    }
    let mut out = String::new();
    let w = &mut out;
    let fresh: Vec<usize> = (0..key.trials.len())
        .filter(|&t| key.trials[t].repeat_of.is_none())
        .collect();
    let _ = writeln!(w, "{} references, {} rater(s)\n", fresh.len(), raters.len());
    for r in raters {
        let given = fresh.iter().flat_map(|&t| &r.answers[t]).flatten().count();
        let mut apart = Vec::new();
        for (t, trial) in key.trials.iter().enumerate() {
            let Some(first) = trial.repeat_of else {
                continue;
            };
            for (c, name) in trial.candidates.iter().enumerate() {
                let before = key.trials[first].candidates.iter().position(|n| n == name);
                let before = before.and_then(|b| r.answers[first][b]);
                if let (Some(a), Some(b)) = (before, r.answers[t][c]) {
                    apart.push(a.abs_diff(b) as f32);
                }
            }
        }
        let repeats = if apart.is_empty() {
            "reached no repeated reference, so consistency is unknown".into()
        } else {
            format!(
                "on {} repeated sounds, {:.0}% within one point",
                apart.len(),
                100.0 * mean(apart.iter().map(|d| f32::from(*d <= 1.0)))
            )
        };
        let _ = writeln!(w, "{}: {given} ratings; {repeats}", r.rater);
    }
    // A system's results for one reference from one rater, best first, if all
    // of them were rated.
    let rated = |system: &str, t: usize, r: &Ratings| -> Option<Vec<u8>> {
        let results = key.trials[t].results.get(system)?;
        let all: Option<Vec<u8>> = results.iter().map(|&c| r.answers[t][c]).collect();
        all.filter(|v| !v.is_empty())
    };
    let mut systems: Vec<&String> = key.trials.iter().flat_map(|t| t.results.keys()).collect();
    systems.sort();
    systems.dedup();
    let _ = writeln!(
        w,
        "\n| system | a viable substitute in the top {} % (95% CI) | first result viable % | mean rating (0-4) | references |\n|---|---|---|---|---|",
        key.depth
    );
    let mut rows = Vec::new();
    for system in systems {
        let per = |f: &dyn Fn(&[u8]) -> f32| {
            // Raters are averaged within a reference: references are the sample.
            let rows = fresh.iter().filter_map(|&t| {
                let votes: Vec<f32> = raters
                    .iter()
                    .filter_map(|r| Some(f(&rated(system, t, r)?)))
                    .collect();
                (!votes.is_empty()).then(|| (key.trials[t].pack.as_str(), mean(votes)))
            });
            estimate(rows)
        };
        let Some(any) = per(&|v| f32::from(v.iter().any(|r| *r >= VIABLE))) else {
            continue;
        };
        let first = per(&|v| f32::from(v[0] >= VIABLE)).map_or(0.0, |e| e.mean);
        let score = per(&|v| mean(v.iter().map(|r| *r as f32))).map_or(0.0, |e| e.mean);
        let any_cell = if system == CONTROL {
            // Two sounds cannot be compared with a system's five.
            "-".into()
        } else {
            format!(
                "{:.0} ({:.0}-{:.0})",
                any.mean * 100.0,
                any.lo * 100.0,
                any.hi * 100.0
            )
        };
        rows.push((
            score,
            format!(
                "| {system} | {any_cell} | {:.0} | {score:.2} | {} |",
                first * 100.0,
                any.n
            ),
        ));
    }
    rows.sort_by(|a, b| b.0.total_cmp(&a.0));
    for (_, row) in rows {
        let _ = writeln!(w, "{row}");
    }
    let _ = writeln!(
        w,
        "\nViable means rated {VIABLE} or more. References a rater did not finish are left out."
    );
    Ok(out)
}

/// How often a system puts two sounds in the order a listener did.
///
/// Uses every rating, not only a system's own top results, so it separates
/// systems with far fewer references, and it can judge systems that were not in
/// the test. It is still about sounds that some system in the test returned.
pub fn agreement(
    key: &Key,
    raters: &[Ratings],
    entries: &[Entry],
    pcm: &Pcm,
    systems: &[&'static System],
) -> Result<String, String> {
    report(key, raters)?;
    let at: BTreeMap<String, usize> = entries
        .iter()
        .enumerate()
        .map(|(i, e)| (e.path.display().to_string(), i))
        .collect();
    let find = |path: &String| {
        let found = at.get(path).copied();
        found.ok_or("the test was built from another corpus or selection")
    };
    let bank = Bank::build(systems, entries.len(), |i| {
        pcm.load(entries[i].audio).map(Clip::new)
    })?;
    // [system][reference] -> (pack, class, share of pairs in the same order)
    let mut rows: Vec<Vec<(&str, &str, f32)>> = vec![Vec::new(); systems.len()];
    let mut pairs = 0;
    for (t, trial) in key.trials.iter().enumerate() {
        if trial.repeat_of.is_some() {
            continue;
        }
        let rated: Vec<(usize, f32)> = trial
            .candidates
            .iter()
            .enumerate()
            .filter_map(|(c, path)| {
                let given: Vec<f32> = raters
                    .iter()
                    .filter_map(|r| r.answers[t][c].map(f32::from))
                    .collect();
                (!given.is_empty()).then(|| find(path).map(|i| (i, mean(given))))
            })
            .collect::<Result<_, _>>()?;
        let query = bank.features(find(&trial.reference)?);
        let ordered: Vec<(usize, usize)> = (0..rated.len())
            .flat_map(|a| (0..rated.len()).map(move |b| (a, b)))
            .filter(|&(a, b)| rated[a].1 > rated[b].1)
            .collect();
        // A reference whose results all sound equally good orders nothing.
        if ordered.is_empty() {
            continue;
        }
        pairs += ordered.len();
        for (row, system) in rows.iter_mut().zip(systems) {
            let d: Vec<f32> = rated
                .iter()
                .map(|&(i, _)| bank.pair(system, &query, [i, i])[0])
                .collect();
            let share =
                mean(
                    ordered
                        .iter()
                        .map(|&(better, worse)| match d[better].total_cmp(&d[worse]) {
                            std::cmp::Ordering::Less => 1.0,
                            std::cmp::Ordering::Equal => 0.5,
                            std::cmp::Ordering::Greater => 0.0,
                        }),
                );
            let class = trial.class.as_deref().unwrap_or("-");
            row.push((trial.pack.as_str(), class, share));
        }
    }
    let mut table: Vec<(f32, String)> = Vec::new();
    let best = (0..rows.len())
        .max_by(|&a, &b| {
            mean(rows[a].iter().map(|r| r.2)).total_cmp(&mean(rows[b].iter().map(|r| r.2)))
        })
        .ok_or("no systems to judge")?;
    for (s, system) in systems.iter().enumerate() {
        let Some(e) = estimate(rows[s].iter().map(|r| (r.0, r.2))) else {
            return Err("nothing has been rated yet".into());
        };
        let gap = rows[s]
            .iter()
            .zip(&rows[best])
            .map(|(a, b)| (a.0, a.2 - b.2));
        let gap = estimate(gap).expect("rated");
        let cell = |e: &crate::stats::Estimate| {
            format!(
                "{:.0} ({:.0} to {:.0})",
                e.mean * 100.0,
                e.lo * 100.0,
                e.hi * 100.0
            )
        };
        let gap = if s == best { "best".into() } else { cell(&gap) };
        table.push((
            e.mean,
            format!("| {} | {} | {gap} |", system.name, cell(&e)),
        ));
    }
    table.sort_by(|a, b| b.0.total_cmp(&a.0));
    let mut out = format!(
        "{pairs} pairs of sounds rated differently, from {} references. 50% is a coin flip.\n\n| system | same order as the listener, % (95% CI) | against the best |\n|---|---|---|\n",
        rows[best].len()
    );
    for (_, row) in table {
        out.push_str(&row);
        out.push('\n');
    }
    let _ = write!(out, "\n| by instrument, % |");
    for s in systems {
        let _ = write!(out, " {} |", s.name);
    }
    let _ = write!(out, "\n|---|{}\n", "---|".repeat(systems.len()));
    let mut classes: Vec<&str> = rows[best].iter().map(|r| r.1).collect();
    classes.sort_unstable();
    classes.dedup();
    for class in classes {
        let _ = write!(out, "| {class} |");
        for row in &rows {
            let share = mean(row.iter().filter(|r| r.1 == class).map(|r| r.2));
            let _ = write!(out, " {:.0} |", share * 100.0);
        }
        out.push('\n');
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn trial(results: &[(&str, &[usize])], repeat_of: Option<usize>, order: [&str; 3]) -> Trial {
        Trial {
            reference: "r".into(),
            pack: "p".into(),
            class: None,
            candidates: order.map(String::from).to_vec(),
            results: results
                .iter()
                .map(|(s, v)| ((*s).to_owned(), v.to_vec()))
                .collect(),
            repeat_of,
        }
    }

    #[test]
    fn a_system_is_credited_for_any_viable_result_and_repeats_are_left_out() {
        let good: (&str, &[usize]) = ("good", &[0, 1]);
        let bad: (&str, &[usize]) = ("bad", &[1, 2]);
        let key = Key {
            test: "t".into(),
            depth: 2,
            trials: vec![
                trial(&[good, bad], None, ["a", "b", "c"]),
                trial(&[good, bad], Some(0), ["c", "b", "a"]),
            ],
        };
        let rater = |answers: Vec<Vec<Option<u8>>>| Ratings {
            test: "t".into(),
            rater: "me".into(),
            answers,
        };
        let some = |v: [u8; 3]| v.map(Some).to_vec();
        let text = report(&key, &[rater(vec![some([4, 1, 0]), some([3, 1, 4])])]).unwrap();
        assert!(
            text.contains("| good | 100 (100-100) | 100 | 2.50 | 1 |"),
            "{text}"
        );
        assert!(text.contains("| bad | 0 (0-0) | 0 | 0.50 | 1 |"), "{text}");
        // c: 0 then 3, b: 1 then 1, a: 4 then 4.
        assert!(
            text.contains("3 repeated sounds, 67% within one point"),
            "{text}"
        );
        assert!(report(&key, &[rater(vec![some([1, 1, 1])])]).is_err());
    }

    #[test]
    fn unfinished_references_count_for_nobody() {
        let key = Key {
            test: "t".into(),
            depth: 2,
            trials: vec![trial(&[("x", &[0, 1]), ("y", &[2])], None, ["a", "b", "c"])],
        };
        let rater = Ratings {
            test: "t".into(),
            rater: "me".into(),
            answers: vec![vec![Some(4), None, Some(3)]],
        };
        let text = report(&key, &[rater]).unwrap();
        assert!(!text.contains("| x |"), "{text}");
        assert!(text.contains("| y | 100"), "{text}");
    }
}
