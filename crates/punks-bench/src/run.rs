//! Runs every candidate through the same two tasks.
//!
//! 1. **Known item.** Degrade a library sample and ask for it back. Objective,
//!    but it measures robustness, not musical similarity.
//! 2. **Class agreement.** Are the nearest neighbours the same instrument, when
//!    same-pack same-class samples are hidden? Pampalk et al. found this proxy
//!    tracked their listening tests.

use std::collections::BTreeMap;
use std::fmt::Write;
use std::time::Instant;

use serde::Serialize;

use crate::corpus::{load_mono, Entry};
use crate::dsp::Rng;
use crate::methods::{self, Blend, Clip, Grid, Method, Pampalk};
use crate::transforms;

/// Candidates the cheap index passes to the detailed comparison in the hybrid.
const SHORTLIST: usize = 50;
const CLASS_K: usize = 5;

#[derive(Serialize)]
pub struct Report {
    samples: usize,
    queries: usize,
    packs: usize,
    classes: BTreeMap<String, usize>,
    /// Class P@5 of a random ranking, macro-averaged like the methods' own.
    class_p5_chance: Option<f32>,
    methods: Vec<MethodReport>,
}

#[derive(Serialize)]
struct MethodReport {
    name: String,
    /// transform -> share of queries whose source ranked 1st.
    hit1: Vec<(String, f32)>,
    hit10: Vec<(String, f32)>,
    mean_hit1: f32,
    /// 95% bootstrap interval over samples.
    mean_hit1_ci: (f32, f32),
    mean_hit10: f32,
    /// Known-item hit@1 restricted to each class.
    hit1_by_class: BTreeMap<String, f32>,
    /// Macro-averaged precision@5 under the pack filter.
    class_p5: Option<f32>,
    class_p5_by_class: BTreeMap<String, f32>,
    extract_ms: f32,
    query_ms: f32,
    bytes_per_sample: usize,
}

struct Scored {
    ranks: Vec<Vec<usize>>,
    neighbours: Vec<Vec<usize>>,
    extract_ms: f32,
    query_ms: f32,
    bytes: usize,
}

pub fn run(entries: &[Entry], max_queries: usize, only: Option<&[&str]>) -> Result<Report, String> {
    let clips: Vec<Clip> = entries
        .iter()
        .map(|e| load_mono(&e.path).map(Clip::new))
        .collect::<Result<_, _>>()?;
    let mut rng = Rng::new(7);
    let mut queries: Vec<usize> = (0..entries.len()).collect();
    for i in (1..queries.len()).rev() {
        queries.swap(i, rng.below(i + 1));
    }
    queries.truncate(max_queries.max(1));

    // Degraded queries are built once and shared, so methods see identical audio.
    let degraded: Vec<Vec<Clip>> = parallel(queries.len(), |q| {
        let source = queries[q];
        transforms::ALL
            .iter()
            .enumerate()
            .map(|(t, transform)| {
                let mut rng = Rng::new((source * 1000 + t) as u64);
                let other = (source + 1 + rng.below(clips.len() - 1)) % clips.len();
                Clip::new((transform.apply)(
                    &clips[source].raw,
                    &clips[other].raw,
                    &mut rng,
                ))
            })
            .collect()
    });

    let mut methods = methods::all();
    let wanted = |name: &str| only.is_none_or(|o| o.contains(&name));
    let mut reports = Vec::new();
    for m in &mut methods {
        if wanted(m.name()) {
            eprintln!("running {}", m.name());
            let scored = score(m.as_mut(), &clips, &queries, &degraded);
            reports.push(summarize(m.name(), entries, &queries, scored));
        }
    }
    // The same detailed comparisons, but only over a cheap shortlist.
    let rerankers: [(&str, Box<dyn Method>); 2] = [
        ("hybrid", Box::new(Pampalk::floor50())),
        ("hybrid-blend", Box::new(Blend::all_three())),
    ];
    for (name, mut fine) in rerankers {
        if wanted(name) {
            eprintln!("running {name}");
            let scored = score_hybrid(
                &mut Grid::floor40(),
                fine.as_mut(),
                &clips,
                &queries,
                &degraded,
            );
            reports.push(summarize(name, entries, &queries, scored));
        }
    }
    if reports.is_empty() {
        return Err("no method matched --methods".into());
    }

    let mut classes = BTreeMap::new();
    for e in entries {
        *classes
            .entry(e.class.clone().unwrap_or_else(|| "(unlabelled)".into()))
            .or_default() += 1;
    }
    let mut chance: BTreeMap<&str, Vec<f32>> = BTreeMap::new();
    for &q in &queries {
        if let Some(class) = &entries[q].class {
            if let Some(p) = class_chance(entries, &entries[q]) {
                chance.entry(class).or_default().push(p);
            }
        }
    }
    let mut packs: Vec<&str> = entries.iter().map(|e| e.pack.as_str()).collect();
    packs.sort_unstable();
    packs.dedup();
    Ok(Report {
        samples: entries.len(),
        queries: queries.len(),
        packs: packs.len(),
        classes,
        class_p5_chance: (!chance.is_empty()).then(|| mean(chance.into_values().map(mean))),
        methods: reports,
    })
}

pub fn parallel<T: Send>(n: usize, f: impl Fn(usize) -> T + Sync) -> Vec<T> {
    let workers = std::thread::available_parallelism().map_or(4, |p| p.get());
    let mut out: Vec<Option<T>> = (0..n).map(|_| None).collect();
    std::thread::scope(|s| {
        for (w, chunk) in out.chunks_mut(n.div_ceil(workers).max(1)).enumerate() {
            let (f, start) = (&f, w * n.div_ceil(workers).max(1));
            s.spawn(move || {
                for (i, slot) in chunk.iter_mut().enumerate() {
                    *slot = Some(f(start + i));
                }
            });
        }
    });
    out.into_iter()
        .map(|v| v.expect("every slot is filled"))
        .collect()
}

/// 1-based rank of `target`; ties count against it, so a method that cannot
/// tell samples apart gets no credit.
fn rank(distances: &[f32], target: usize) -> usize {
    let d = distances[target];
    distances
        .iter()
        .enumerate()
        .filter(|&(i, v)| i == target || v.total_cmp(&d).is_le())
        .count()
}

pub fn order(distances: &[f32]) -> Vec<usize> {
    let mut idx: Vec<usize> = (0..distances.len()).collect();
    idx.sort_by(|&a, &b| distances[a].total_cmp(&distances[b]).then(a.cmp(&b)));
    idx
}

pub fn index(m: &mut dyn Method, clips: &[Clip]) -> (Vec<Vec<f32>>, f32) {
    let start = Instant::now();
    let library: Vec<Vec<f32>> = clips.iter().map(|c| m.extract(c)).collect();
    let ms = start.elapsed().as_secs_f32() * 1000.0 / clips.len() as f32;
    m.fit(&library);
    (library, ms)
}

fn mean_bytes(library: &[Vec<f32>]) -> usize {
    library.iter().map(|v| v.len() * 4).sum::<usize>() / library.len()
}

fn score(m: &mut dyn Method, clips: &[Clip], queries: &[usize], degraded: &[Vec<Clip>]) -> Scored {
    let (library, extract_ms) = index(m, clips);
    let m: &dyn Method = m;
    let scan = |f: &[f32]| -> Vec<f32> { library.iter().map(|l| m.distance(f, l)).collect() };
    let ranks = parallel(queries.len(), |q| {
        degraded[q]
            .iter()
            .map(|c| rank(&scan(&m.extract(c)), queries[q]))
            .collect()
    });
    // Clean library queries, single-threaded, double as the latency measurement.
    let start = Instant::now();
    let distances: Vec<Vec<f32>> = queries.iter().map(|&q| scan(&library[q])).collect();
    let query_ms = start.elapsed().as_secs_f32() * 1000.0 / queries.len() as f32;
    Scored {
        ranks,
        neighbours: distances.iter().map(|d| order(d)).collect(),
        extract_ms,
        query_ms,
        bytes: mean_bytes(&library),
    }
}

/// A `coarse` scan's shortlist, re-ranked by `fine`.
fn score_hybrid(
    grid: &mut dyn Method,
    image: &mut dyn Method,
    clips: &[Clip],
    queries: &[usize],
    degraded: &[Vec<Clip>],
) -> Scored {
    let (coarse, ms_a) = index(grid, clips);
    let (fine, ms_b) = index(image, clips);
    let (grid, image): (&dyn Method, &dyn Method) = (grid, image);
    let search = |g: &[f32], p: &[f32]| -> Vec<usize> {
        let distances: Vec<f32> = coarse.iter().map(|l| grid.distance(g, l)).collect();
        let mut idx = order(&distances);
        let cut = SHORTLIST.min(idx.len());
        let mut head: Vec<(f32, usize)> = idx[..cut]
            .iter()
            .map(|&i| (image.distance(p, &fine[i]), i))
            .collect();
        head.sort_by(|a, b| a.0.total_cmp(&b.0).then(a.1.cmp(&b.1)));
        for (slot, (_, i)) in idx.iter_mut().zip(head) {
            *slot = i;
        }
        idx
    };
    let ranks = parallel(queries.len(), |q| {
        degraded[q]
            .iter()
            .map(|c| {
                let found = search(&grid.extract(c), &image.extract(c));
                1 + found
                    .iter()
                    .position(|&i| i == queries[q])
                    .expect("search returns a permutation")
            })
            .collect()
    });
    let start = Instant::now();
    let neighbours = queries
        .iter()
        .map(|&q| search(&coarse[q], &fine[q]))
        .collect();
    Scored {
        ranks,
        neighbours,
        extract_ms: ms_a + ms_b,
        query_ms: start.elapsed().as_secs_f32() * 1000.0 / queries.len() as f32,
        bytes: mean_bytes(&coarse) + mean_bytes(&fine),
    }
}

pub fn mean(v: impl IntoIterator<Item = f32>) -> f32 {
    let (mut sum, mut n) = (0.0, 0.0);
    for x in v {
        sum += x;
        n += 1.0;
    }
    if n == 0.0 {
        0.0
    } else {
        sum / n
    }
}

/// Pampalk's pack filter: a labelled sample that is not a same-class sibling
/// from the query's own pack.
fn comparable(query: &Entry, other: &Entry) -> bool {
    other.class.is_some() && !(other.pack == query.pack && other.class == query.class)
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

fn summarize(name: &str, entries: &[Entry], queries: &[usize], s: Scored) -> MethodReport {
    let hits = |k: usize| -> Vec<(String, f32)> {
        transforms::ALL
            .iter()
            .enumerate()
            .map(|(t, tr)| {
                let share = mean(s.ranks.iter().map(|r| f32::from(r[t] <= k)));
                (tr.name.to_owned(), share)
            })
            .collect()
    };
    let (hit1, hit10) = (hits(1), hits(10));
    let per_query: Vec<f32> = s
        .ranks
        .iter()
        .map(|r| mean(r.iter().map(|&k| f32::from(k == 1))))
        .collect();
    let mut rng = Rng::new(11);
    let mut boot: Vec<f32> = (0..1000)
        .map(|_| mean((0..per_query.len()).map(|_| per_query[rng.below(per_query.len())])))
        .collect();
    boot.sort_by(f32::total_cmp);

    let mut by_class: BTreeMap<String, Vec<f32>> = BTreeMap::new();
    let mut precision: BTreeMap<String, Vec<f32>> = BTreeMap::new();
    for (q, &source) in queries.iter().enumerate() {
        let e = &entries[source];
        let Some(class) = &e.class else { continue };
        by_class
            .entry(class.clone())
            .or_default()
            .push(per_query[q]);
        if class_chance(entries, e).is_none() {
            continue;
        }
        let right = s.neighbours[q]
            .iter()
            .map(|&i| &entries[i])
            .filter(|o| comparable(e, o))
            .take(CLASS_K)
            .filter(|o| o.class == e.class)
            .count();
        precision
            .entry(class.clone())
            .or_default()
            .push(right as f32 / CLASS_K as f32);
    }
    let average = |m: BTreeMap<String, Vec<f32>>| -> BTreeMap<String, f32> {
        m.into_iter().map(|(k, v)| (k, mean(v))).collect()
    };
    let class_p5_by_class = average(precision);
    MethodReport {
        name: name.to_owned(),
        mean_hit1: mean(per_query.iter().copied()),
        mean_hit1_ci: (boot[25], boot[974]),
        mean_hit10: mean(hit10.iter().map(|h| h.1)),
        hit1,
        hit10,
        hit1_by_class: average(by_class),
        class_p5: (!class_p5_by_class.is_empty())
            .then(|| mean(class_p5_by_class.values().copied())),
        class_p5_by_class,
        extract_ms: s.extract_ms,
        query_ms: s.query_ms,
        bytes_per_sample: s.bytes,
    }
}

impl Report {
    pub fn markdown(&self) -> String {
        let mut out = String::new();
        let pct = |v: f32| format!("{:.0}", v * 100.0);
        let w = &mut out;
        let _ = writeln!(
            w,
            "{} samples, {} packs, {} queries x {} transforms. Chance: hit@1 {:.1}%, class P@5 {}%.\n\nClasses: {}\n",
            self.samples,
            self.packs,
            self.queries,
            transforms::ALL.len(),
            100.0 / self.samples as f32,
            self.class_p5_chance.map_or("-".into(), pct),
            self.classes
                .iter()
                .map(|(k, v)| format!("{k} {v}"))
                .collect::<Vec<_>>()
                .join(", ")
        );
        let _ = writeln!(
            w,
            "| method | hit@1 % (95% CI) | hit@10 % | class P@5 % | extract ms | query ms | bytes/sample |\n|---|---|---|---|---|---|---|"
        );
        for m in &self.methods {
            let _ = writeln!(
                w,
                "| {} | {:.1} ({:.1}-{:.1}) | {:.1} | {} | {:.2} | {:.3} | {} |",
                m.name,
                m.mean_hit1 * 100.0,
                m.mean_hit1_ci.0 * 100.0,
                m.mean_hit1_ci.1 * 100.0,
                m.mean_hit10 * 100.0,
                m.class_p5.map_or("-".into(), pct),
                m.extract_ms,
                m.query_ms,
                m.bytes_per_sample
            );
        }
        let mut table = |title: &str, rows: &dyn Fn(&MethodReport) -> Vec<(String, f32)>| {
            let _ = write!(w, "\n{title}\n\n| |");
            for m in &self.methods {
                let _ = write!(w, " {} |", m.name);
            }
            let _ = write!(w, "\n|---|{}\n", "---|".repeat(self.methods.len()));
            let columns: Vec<_> = self.methods.iter().map(rows).collect();
            for (i, (label, _)) in columns[0].iter().enumerate() {
                let _ = write!(w, "| {label} |");
                for c in &columns {
                    let _ = write!(w, " {} |", pct(c[i].1));
                }
                let _ = writeln!(w);
            }
        };
        let flat = |m: &BTreeMap<String, f32>| m.iter().map(|(k, v)| (k.clone(), *v)).collect();
        table("hit@1 % by transform", &|m| m.hit1.clone());
        table("hit@1 % by class", &|m| flat(&m.hit1_by_class));
        table("class P@5 % by class", &|m| flat(&m.class_p5_by_class));
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ties_rank_against_the_target() {
        assert_eq!(rank(&[0.5, 0.5, 0.5], 0), 3);
        assert_eq!(rank(&[0.5, 0.1, 0.9], 1), 1);
        assert_eq!(rank(&[0.5, f32::NAN, 0.9], 1), 3);
    }

    #[test]
    fn parallel_keeps_order_for_any_size() {
        for n in [0, 1, 7, 8, 9, 100] {
            assert_eq!(
                parallel(n, |i| i * 2),
                (0..n).map(|i| i * 2).collect::<Vec<_>>()
            );
        }
    }
}
