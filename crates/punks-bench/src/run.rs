//! Runs search systems through separate tasks, because one average over all of
//! them hides what each is good at.
//!
//! 1. **Known item.** Edit or process a library sample and ask for it back.
//! 2. **Imperfect isolation.** The same with real music around the sample.
//! 3. **Substitution, by proxy.** With the original and its near copies hidden,
//!    are the nearest neighbours the same instrument from another pack? Only
//!    listening (`rate`) can say whether they are good substitutes.
//! 4. **Attribute search.** Graft one sound's attack onto another's body and
//!    ask for either by name.
//!
//! The first two measure robustness, not musical similarity.

use std::collections::BTreeMap;
use std::fmt::Write;

use serde::Serialize;

use crate::corpus::{Bed, Category, Entry, Pcm};
use crate::dsp::Rng;
use crate::engine::{order, Bank, System};
use crate::methods::{Clip, Focus, ATTACK_MS};
use crate::stats::{estimate, mean, Estimate};
use crate::transforms::{self, Condition, Material, Task, LEVELS};
use punks_core::similarity::parallel;

pub const CLASS_K: usize = 5;

#[derive(Serialize)]
pub struct Report {
    pub split: String,
    category: Category,
    samples: usize,
    queries: usize,
    packs: usize,
    query_packs: usize,
    beds: usize,
    classes: BTreeMap<String, usize>,
    /// Class P@5 of a random ranking, macro-averaged like the systems' own.
    class_p5_chance: Option<f32>,
    conditions: Vec<String>,
    systems: Vec<SystemReport>,
}

#[derive(Serialize)]
struct SystemReport {
    name: String,
    tasks: Vec<TaskReport>,
    /// Share of queries ranked first, per condition.
    hit1: Vec<f32>,
    /// Known-item hit@1 restricted to each class.
    hit1_by_class: BTreeMap<String, f32>,
    /// Macro-averaged precision@5 with same-pack same-class sounds hidden.
    class_p5: Option<f32>,
    class_p5_by_class: BTreeMap<String, Estimate>,
    attribute: Option<Attribute>,
    extract_ms: f32,
    query_ms: f32,
    bytes_per_sample: usize,
}

#[derive(Serialize)]
struct TaskReport {
    task: String,
    /// Mean over conditions, with intervals from resampling packs.
    hit1: Estimate,
    hit5: Estimate,
    hit10: Estimate,
    /// This system's hit@1 minus the task's best system's, on the same queries.
    behind_best: Estimate,
}

/// hit@10 for grafted queries, looking at the whole sound or only one part.
#[derive(Serialize)]
struct Attribute {
    attack_whole: Estimate,
    attack_focused: Estimate,
    tail_whole: Estimate,
    tail_focused: Estimate,
}

pub struct Options<'a> {
    pub queries: usize,
    pub category: Category,
    pub systems: &'a [&'static System],
}

/// A number only this sound has, whatever corpus it is in.
pub fn seed_of(e: &Entry) -> u64 {
    u64::from_str_radix(&e.pcm_sha256[..16], 16).expect("the manifest holds hex hashes")
}

/// At most one sample per near-duplicate group, taking packs in turn, so a
/// large pack cannot speak for the library.
pub fn pick_queries(entries: &[Entry], wanted: usize, keep: impl Fn(&Entry) -> bool) -> Vec<usize> {
    let mut packs: BTreeMap<&str, Vec<usize>> = BTreeMap::new();
    let mut groups = std::collections::HashSet::new();
    for (i, e) in entries.iter().enumerate() {
        if keep(e) && groups.insert(e.group) {
            packs.entry(&e.pack).or_default().push(i);
        }
    }
    let mut packs: Vec<Vec<usize>> = packs.into_values().collect();
    Rng::new(7).shuffle(&mut packs);
    let deepest = packs.iter().map(Vec::len).max().unwrap_or(0);
    let mut out: Vec<usize> = (0..deepest)
        .flat_map(|d| packs.iter().filter_map(move |p| p.get(d).copied()))
        .collect();
    out.truncate(wanted);
    out
}

pub fn run(
    split: &str,
    entries: &[Entry],
    beds: &[Bed],
    pcm: &Pcm,
    options: &Options,
) -> Result<Report, String> {
    let load = |i: usize| pcm.load(entries[i].audio);
    let queries = pick_queries(entries, options.queries, |e| e.category == options.category);
    if queries.is_empty() {
        return Err(format!("no {:?} sounds to query with", options.category));
    }
    let conditions = transforms::all();
    let systems = options.systems;
    eprintln!("extracting features of {} samples", entries.len());
    let bank = Bank::build(systems, entries.len(), |i| load(i).map(Clip::new))?;
    let mut groups: BTreeMap<u32, Vec<usize>> = BTreeMap::new();
    for (i, e) in entries.iter().enumerate() {
        groups.entry(e.group).or_default().push(i);
    }

    eprintln!(
        "{} queries x {} conditions",
        queries.len(),
        conditions.len()
    );
    // [query][condition][system]
    let ranks: Vec<Vec<Vec<usize>>> = parallel(queries.len(), |q| {
        let e = &entries[queries[q]];
        let mut rng = Rng::new(seed_of(e));
        let other = stranger(entries, e, &mut rng).map_or(Ok(vec![0.0]), load)?;
        let far: Vec<&Bed> = beds.iter().filter(|b| b.pack != e.pack).collect();
        let bed = match far.is_empty() {
            true => return Err("the corpus has no music beds".into()),
            false => pcm.load(far[rng.below(far.len())].audio)?,
        };
        let x = load(queries[q])?;
        let material = Material {
            x: &x,
            other: &other,
            bed: &bed,
        };
        Ok(conditions
            .iter()
            .map(|c| {
                let y = bank.extract(&Clip::new(c.query(&material, seed_of(e))));
                systems
                    .iter()
                    .map(|s| bank.rank(s, &y, &groups[&e.group]))
                    .collect()
            })
            .collect())
    })
    .into_iter()
    .collect::<Result<_, String>>()?;

    eprintln!("substitution proxy");
    let labelled = pick_queries(entries, options.queries, |e| {
        e.category == options.category && e.class.is_some()
    });
    // [labelled query] -> chance, then precision per system.
    let precision: Vec<Option<(f32, Vec<f32>)>> = parallel(labelled.len(), |q| {
        let e = &entries[labelled[q]];
        let chance = class_chance(entries, e)?;
        let features = bank.features(labelled[q]);
        let of = |s: &System| {
            let right = bank
                .search(s, &features)
                .into_iter()
                .map(|i| &entries[i])
                .filter(|o| comparable(e, o))
                .take(CLASS_K)
                .filter(|o| o.class == e.class)
                .count();
            right as f32 / CLASS_K as f32
        };
        Some((chance, systems.iter().map(|s| of(s)).collect()))
    });

    eprintln!("attribute search");
    let attribute = attribute(entries, pcm, &bank, systems, &groups)?;

    eprintln!("timing");
    let clips: Vec<Clip> = queries
        .iter()
        .take(100)
        .map(|&q| load(q).map(Clip::new))
        .collect::<Result<_, _>>()?;

    let pack = |q: usize| entries[queries[q]].pack.as_str();
    let tasks = [
        ("known item", Task::KnownItem),
        ("imperfect isolation", Task::Isolation),
    ];
    // Per query, a system's mean success over a task's conditions.
    let score = |s: usize, t: Task, k: usize| -> Vec<f32> {
        let picked: Vec<usize> = (0..conditions.len())
            .filter(|&c| conditions[c].task == t)
            .collect();
        ranks
            .iter()
            .map(|r| mean(picked.iter().map(|&c| f32::from(r[c][s] <= k))))
            .collect()
    };
    let by_pack = |values: Vec<f32>| {
        let rows = values.into_iter().enumerate().map(|(q, v)| (pack(q), v));
        estimate(rows).expect("there are queries")
    };
    let best: Vec<Vec<f32>> = tasks
        .iter()
        .map(|(_, t)| {
            (0..systems.len())
                .map(|s| score(s, *t, 1))
                .max_by(|a, b| mean(a.iter().copied()).total_cmp(&mean(b.iter().copied())))
                .expect("there are systems")
        })
        .collect();

    let mut reports = Vec::new();
    for (s, (system, attribute)) in systems.iter().zip(attribute).enumerate() {
        let mut by_class: BTreeMap<String, Vec<f32>> = BTreeMap::new();
        for (q, v) in score(s, Task::KnownItem, 1).into_iter().enumerate() {
            if let Some(class) = &entries[queries[q]].class {
                by_class.entry(class.clone()).or_default().push(v);
            }
        }
        let mut rows: BTreeMap<String, Vec<(&str, f32)>> = BTreeMap::new();
        for (q, p) in precision.iter().enumerate() {
            let e = &entries[labelled[q]];
            if let (Some((_, p)), Some(class)) = (p, &e.class) {
                rows.entry(class.clone()).or_default().push((&e.pack, p[s]));
            }
        }
        let class_p5_by_class: BTreeMap<String, Estimate> = rows
            .into_iter()
            .filter(|(_, v)| v.len() >= MIN_CLASS_QUERIES)
            .filter_map(|(k, v)| Some((k, estimate(v)?)))
            .collect();
        let (extract_ms, query_ms) = bank.cost(system, &clips);
        reports.push(SystemReport {
            name: system.name.into(),
            tasks: tasks
                .iter()
                .zip(&best)
                .map(|((name, t), best)| TaskReport {
                    task: (*name).into(),
                    hit1: by_pack(score(s, *t, 1)),
                    hit5: by_pack(score(s, *t, 5)),
                    hit10: by_pack(score(s, *t, 10)),
                    behind_best: by_pack(
                        score(s, *t, 1)
                            .iter()
                            .zip(best)
                            .map(|(a, b)| a - b)
                            .collect(),
                    ),
                })
                .collect(),
            hit1: (0..conditions.len())
                .map(|c| mean(ranks.iter().map(|r| f32::from(r[c][s] == 1))))
                .collect(),
            hit1_by_class: by_class
                .into_iter()
                .filter(|(_, v)| v.len() >= MIN_CLASS_QUERIES)
                .map(|(k, v)| (k, mean(v)))
                .collect(),
            class_p5: (!class_p5_by_class.is_empty())
                .then(|| mean(class_p5_by_class.values().map(|e| e.mean))),
            class_p5_by_class,
            attribute,
            extract_ms,
            query_ms,
            bytes_per_sample: bank.bytes(system),
        });
    }

    let mut classes = BTreeMap::new();
    for e in entries {
        *classes
            .entry(e.class.clone().unwrap_or_else(|| "(unlabelled)".into()))
            .or_default() += 1;
    }
    let mut chance: BTreeMap<&str, Vec<f32>> = BTreeMap::new();
    for (p, &i) in precision.iter().zip(&labelled) {
        if let (Some((c, _)), Some(class)) = (p, &entries[i].class) {
            chance.entry(class).or_default().push(*c);
        }
    }
    chance.retain(|_, v| v.len() >= MIN_CLASS_QUERIES);
    let distinct = |packs: &mut dyn Iterator<Item = &str>| {
        packs.collect::<std::collections::HashSet<_>>().len()
    };
    Ok(Report {
        split: split.into(),
        category: options.category,
        samples: entries.len(),
        queries: queries.len(),
        packs: distinct(&mut entries.iter().map(|e| e.pack.as_str())),
        query_packs: distinct(&mut (0..queries.len()).map(pack)),
        beds: beds.len(),
        classes,
        class_p5_chance: (!chance.is_empty()).then(|| mean(chance.into_values().map(mean))),
        conditions: conditions.iter().map(Condition::name).collect(),
        systems: reports,
    })
}

/// Classes with fewer queries than this are left out of per-class tables.
const MIN_CLASS_QUERIES: usize = 10;

/// A sample from another pack that is not a near copy.
fn stranger(entries: &[Entry], e: &Entry, rng: &mut Rng) -> Option<usize> {
    (0..1000)
        .map(|_| rng.below(entries.len()))
        .find(|&i| entries[i].group != e.group && entries[i].pack != e.pack)
}

/// Pampalk's pack filter, extended to near copies: a labelled sample that is
/// neither the same recording nor a same-class sibling from the query's pack.
fn comparable(query: &Entry, other: &Entry) -> bool {
    other.class.is_some()
        && other.group != query.group
        && !(other.pack == query.pack && other.class == query.class)
}

/// Precision a random ranking would get, or `None` when fewer than `CLASS_K`
/// right answers exist outside the query's pack and it cannot score fairly.
fn class_chance(entries: &[Entry], query: &Entry) -> Option<f32> {
    let pool = entries.iter().filter(|o| comparable(query, o));
    let (right, total) = pool.fold((0, 0), |(r, t), o| {
        (r + usize::from(o.class == query.class), t + 1)
    });
    (right >= CLASS_K).then(|| right as f32 / total as f32)
}

const ATTRIBUTE_QUERIES: usize = 300;

fn attribute(
    entries: &[Entry],
    pcm: &Pcm,
    bank: &Bank,
    systems: &[&System],
    groups: &BTreeMap<u32, Vec<usize>>,
) -> Result<Vec<Option<Attribute>>, String> {
    // Both sounds need something after the attack to look for.
    let long_enough = |e: &Entry| e.category == Category::OneShot && e.seconds > 0.15;
    let donors = pick_queries(entries, ATTRIBUTE_QUERIES, long_enough);
    // [query][system] -> hits for attack whole/focused, tail whole/focused.
    let hits: Vec<Vec<Option<[f32; 4]>>> = parallel(donors.len(), |q| {
        let attack = &entries[donors[q]];
        let mut rng = Rng::new(seed_of(attack) ^ 0xa77ac);
        let found = (0..1000)
            .filter_map(|_| stranger(entries, attack, &mut rng))
            .find(|&i| long_enough(&entries[i]));
        let Some(body) = found else {
            return Ok(vec![None; systems.len()]);
        };
        let (x, y) = (pcm.load(attack.audio)?, pcm.load(entries[body].audio)?);
        let features = bank.extract(&Clip::new(transforms::graft(&x, &y, ATTACK_MS)));
        let hit = |distances: &[f32], group: u32| {
            let targets = &groups[&group];
            let top = order(distances);
            f32::from(top.iter().take(10).any(|i| targets.contains(i)))
        };
        Ok(systems
            .iter()
            .map(|s| {
                let on_attack = bank.focused(s, &features, Focus::Attack)?;
                let on_tail = bank.focused(s, &features, Focus::Tail)?;
                let whole = bank.distances(&[s.name], &features);
                let (a, b) = (attack.group, entries[body].group);
                Some([
                    hit(&whole, a),
                    hit(&on_attack, a),
                    hit(&whole, b),
                    hit(&on_tail, b),
                ])
            })
            .collect())
    })
    .into_iter()
    .collect::<Result<_, String>>()?;
    Ok((0..systems.len())
        .map(|s| {
            let column = |k: usize| {
                let rows = hits
                    .iter()
                    .zip(&donors)
                    .filter_map(|(h, &d)| Some((entries[d].pack.as_str(), h[s]?[k])));
                estimate(rows)
            };
            Some(Attribute {
                attack_whole: column(0)?,
                attack_focused: column(1)?,
                tail_whole: column(2)?,
                tail_focused: column(3)?,
            })
        })
        .collect())
}

fn pct(v: f32) -> String {
    format!("{:.0}", v * 100.0)
}

fn interval(e: &Estimate) -> String {
    format!(
        "{:.1} ({:.1}-{:.1})",
        e.mean * 100.0,
        e.lo * 100.0,
        e.hi * 100.0
    )
}

impl Report {
    /// Aggregates only, so it can be published.
    pub fn markdown(&self) -> String {
        let mut out = String::new();
        let w = &mut out;
        let _ = writeln!(
            w,
            "Split {}: {} samples from {} packs, {} {:?} queries from {} packs, {} music beds. Chance: hit@1 {:.3}%, class P@5 {}%.\n\nClasses: {}",
            self.split,
            self.samples,
            self.packs,
            self.queries,
            self.category,
            self.query_packs,
            self.beds,
            100.0 / self.samples as f32,
            self.class_p5_chance.map_or("-".into(), pct),
            self.classes
                .iter()
                .map(|(k, v)| format!("{k} {v}"))
                .collect::<Vec<_>>()
                .join(", ")
        );
        for t in 0..self.systems[0].tasks.len() {
            let _ = writeln!(
                w,
                "\nTask: {}. Percent, 95% intervals from resampling packs.\n\n| system | hit@1 | hit@5 | hit@10 | hit@1 against the best |\n|---|---|---|---|---|",
                self.systems[0].tasks[t].task
            );
            for s in &self.systems {
                let t = &s.tasks[t];
                let _ = writeln!(
                    w,
                    "| {} | {} | {} | {} | {} |",
                    s.name,
                    interval(&t.hit1),
                    pct(t.hit5.mean),
                    pct(t.hit10.mean),
                    if t.behind_best.mean == 0.0 {
                        "best".into()
                    } else {
                        interval(&t.behind_best)
                    }
                );
            }
        }
        let _ = writeln!(
            w,
            "\nSubstitution proxy and cost\n\n| system | class P@5 % | extract ms | query ms | bytes/sample |\n|---|---|---|---|---|"
        );
        for s in &self.systems {
            let _ = writeln!(
                w,
                "| {} | {} | {:.2} | {:.2} | {} |",
                s.name,
                s.class_p5.map_or("-".into(), pct),
                s.extract_ms,
                s.query_ms,
                s.bytes_per_sample
            );
        }
        let _ = writeln!(
            w,
            "\nAttribute search, hit@10 %\n\n| system | attack, whole sound | attack only | tail, whole sound | tail only |\n|---|---|---|---|---|"
        );
        for s in &self.systems {
            if let Some(a) = &s.attribute {
                let cells = [
                    &a.attack_whole,
                    &a.attack_focused,
                    &a.tail_whole,
                    &a.tail_focused,
                ];
                let _ = writeln!(w, "| {} | {} |", s.name, cells.map(interval).join(" | "));
            }
        }
        let mut table = |title: &str, rows: Vec<(String, Vec<String>)>| {
            let _ = write!(w, "\n{title}\n\n| |");
            for s in &self.systems {
                let _ = write!(w, " {} |", s.name);
            }
            let _ = write!(w, "\n|---|{}\n", "---|".repeat(self.systems.len()));
            for (label, cells) in rows {
                let _ = writeln!(w, "| {label} | {} |", cells.join(" | "));
            }
        };
        // A family's three levels side by side: "97 / 80 / 41".
        let mut rows: Vec<(String, Vec<usize>)> = Vec::new();
        for (c, name) in self.conditions.iter().enumerate() {
            let family = LEVELS
                .iter()
                .find_map(|l| name.strip_suffix(&format!(" {l}")))
                .unwrap_or(name);
            match rows.last_mut() {
                Some((f, levels)) if f == family => levels.push(c),
                _ => rows.push((family.into(), vec![c])),
            }
        }
        table(
            "hit@1 % by condition: mild / moderate / severe",
            rows.into_iter()
                .map(|(family, levels)| {
                    let cell = |s: &SystemReport| {
                        let parts: Vec<_> = levels.iter().map(|&c| pct(s.hit1[c])).collect();
                        parts.join(" / ")
                    };
                    (family, self.systems.iter().map(cell).collect())
                })
                .collect(),
        );
        let keys = |m: &BTreeMap<String, f32>| m.keys().cloned().collect::<Vec<_>>();
        table(
            "Known item hit@1 % by class",
            keys(&self.systems[0].hit1_by_class)
                .into_iter()
                .map(|k| {
                    let cells = self.systems.iter().map(|s| pct(s.hit1_by_class[&k]));
                    (k.clone(), cells.collect())
                })
                .collect(),
        );
        table(
            "Class P@5 % by class",
            self.systems[0]
                .class_p5_by_class
                .iter()
                .map(|(k, e)| {
                    let cells = self
                        .systems
                        .iter()
                        .map(|s| pct(s.class_p5_by_class[k].mean));
                    (format!("{k} ({} queries)", e.n), cells.collect())
                })
                .collect(),
        );
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::corpus::tests::entry;

    #[test]
    fn queries_take_packs_in_turn_and_one_sample_per_group() {
        let mut entries: Vec<Entry> = (0..20).map(|i| entry("big", "kick", i)).collect();
        entries.extend([entry("small", "kick", 20), entry("small", "kick", 20)]);
        let picked = pick_queries(&entries, 4, |_| true);
        let small = picked.iter().filter(|&&i| entries[i].pack == "small");
        assert_eq!((picked.len(), small.count()), (4, 1));
    }

    #[test]
    fn near_copies_and_pack_siblings_are_not_comparable() {
        let q = entry("a", "kick", 1);
        assert!(!comparable(&q, &entry("b", "kick", 1)), "near copy");
        assert!(!comparable(&q, &entry("a", "kick", 2)), "sibling");
        assert!(comparable(&q, &entry("a", "snare", 2)));
        assert!(comparable(&q, &entry("b", "kick", 2)));
    }
}
