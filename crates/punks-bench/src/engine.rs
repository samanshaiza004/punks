//! Complete search systems built from the representations in `methods.rs`, and
//! the bank that holds every sample's features once however many systems use
//! them.

use std::time::Instant;

use crate::dsp::Rng;
use crate::methods::{self, Clip, Focus, Method};
use punks_core::similarity::parallel;

/// A ranking recipe. Distances of several representations are added after
/// scaling each to a typical library distance of 1. Weights are deliberately
/// equal: nothing here is tuned.
pub struct System {
    pub name: &'static str,
    parts: &'static [&'static str],
    /// Rank only this many candidates, chosen by a cheaper sum.
    shortlist: Option<(&'static [&'static str], usize)>,
    /// Left out unless asked for: studies of one parameter.
    ablation: bool,
}

const fn scan(name: &'static str, parts: &'static [&'static str]) -> System {
    System {
        name,
        parts,
        shortlist: None,
        ablation: false,
    }
}

const fn ablation(name: &'static str, parts: &'static [&'static str]) -> System {
    System {
        ablation: true,
        ..scan(name, parts)
    }
}

pub const SYSTEMS: &[System] = &[
    scan("punks-today", &["punks-today"]),
    scan("mpeg7", &["mpeg7"]),
    scan("mfcc-stats", &["mfcc-stats"]),
    ablation("image-floor96", &["image-floor96"]),
    scan("image-floor50", &["image-floor50"]),
    ablation("image-u8", &["image-u8"]),
    scan("image-lite", &["image-lite"]),
    ablation("grid-floor60", &["grid-floor60"]),
    scan("grid-floor40", &["grid-floor40"]),
    ablation("grid-u8", &["grid-u8"]),
    ablation("grid-centered", &["grid-centered"]),
    scan("blend-2", &["grid-floor40", "mfcc-stats"]),
    scan("blend-3", &["grid-floor40", "mfcc-stats", "image-floor50"]),
    scan("grid+image-lite", &["grid-u8", "image-lite"]),
    scan("blend-lite", &["grid-u8", "mfcc-stats", "image-lite"]),
    System {
        shortlist: Some((&["grid-floor40"], 50)),
        ..scan(
            "hybrid-50",
            &["grid-floor40", "mfcc-stats", "image-floor50"],
        )
    },
    System {
        shortlist: Some((&["grid-floor40", "mfcc-stats"], 200)),
        ..scan(
            "hybrid-200",
            &["grid-floor40", "mfcc-stats", "image-floor50"],
        )
    },
];

/// Systems named in `only` (`all` includes ablations), or the default set.
pub fn systems(only: Option<&[&str]>) -> Result<Vec<&'static System>, String> {
    let Some(only) = only else {
        return Ok(SYSTEMS.iter().filter(|s| !s.ablation).collect());
    };
    if only == ["all"] {
        return Ok(SYSTEMS.iter().collect());
    }
    only.iter()
        .map(|name| {
            SYSTEMS
                .iter()
                .find(|s| s.name == *name)
                .ok_or_else(|| format!("no system called {name}"))
        })
        .collect()
}

/// Features of every library sample, indexed `[representation][sample]`.
pub struct Bank {
    reps: Vec<Box<dyn Method + Send>>,
    library: Vec<Vec<Vec<f32>>>,
    /// Multiplier that makes a typical distance 1.
    scale: Vec<f32>,
}

/// One sound under every representation in a bank.
pub type Features = Vec<Vec<f32>>;

impl Bank {
    pub fn build(
        systems: &[&System],
        samples: usize,
        load: impl Fn(usize) -> Result<Clip, String> + Sync,
    ) -> Result<Bank, String> {
        let needed = |name: &str| {
            systems.iter().any(|s| {
                let coarse = s.shortlist.map_or(&[][..], |c| c.0);
                s.parts.iter().chain(coarse).any(|p| *p == name)
            })
        };
        let mut reps = methods::all();
        reps.retain(|r| needed(r.name()));
        let features: Vec<Features> = parallel(samples, |i| {
            let clip = load(i)?;
            Ok(reps.iter().map(|r| r.extract(&clip)).collect())
        })
        .into_iter()
        .collect::<Result<_, String>>()?;
        let mut library: Vec<Vec<Vec<f32>>> =
            reps.iter().map(|_| Vec::with_capacity(samples)).collect();
        for sample in features {
            for (column, f) in library.iter_mut().zip(sample) {
                column.push(f);
            }
        }
        let mut scale = Vec::new();
        for (rep, own) in reps.iter_mut().zip(&library) {
            rep.fit(own);
            // Mean distance over a fixed, reproducible set of distinct pairs.
            let mut rng = Rng::new(3);
            let (mut sum, mut pairs) = (0.0, 0.0);
            for _ in 0..1000 {
                let (a, b) = (rng.below(own.len()), rng.below(own.len()));
                if a != b {
                    sum += rep.distance(&own[a], &own[b]);
                    pairs += 1.0;
                }
            }
            scale.push(if sum > 0.0 { pairs / sum } else { 1.0 });
        }
        Ok(Bank {
            reps,
            library,
            scale,
        })
    }

    pub fn len(&self) -> usize {
        self.library.first().map_or(0, Vec::len)
    }

    pub fn extract(&self, clip: &Clip) -> Features {
        self.reps.iter().map(|r| r.extract(clip)).collect()
    }

    pub fn features(&self, sample: usize) -> Features {
        self.library.iter().map(|r| r[sample].clone()).collect()
    }

    fn slots(&self, parts: &[&str]) -> Vec<usize> {
        parts
            .iter()
            .map(|p| {
                let found = self.reps.iter().position(|r| r.name() == *p);
                found.expect("the bank was built for this system")
            })
            .collect()
    }

    /// Summed distance from `q` to a sample, or something above `limit`.
    fn distance(&self, slots: &[usize], q: &Features, sample: usize, limit: f32) -> f32 {
        let mut sum = 0.0;
        // Slack, so rounding along the way cannot abandon an exact tie.
        let limit = limit * (1.0 + 1e-5);
        // Systems list their expensive part last, when the least is left.
        for &r in slots {
            let left = (limit - sum) / self.scale[r];
            if left < 0.0 {
                return f32::INFINITY;
            }
            let d = self.reps[r].distance_within(&q[r], &self.library[r][sample], left);
            sum += d * self.scale[r];
        }
        sum
    }

    pub fn distances(&self, parts: &[&str], q: &Features) -> Vec<f32> {
        let slots = self.slots(parts);
        (0..self.len())
            .map(|i| self.distance(&slots, q, i, f32::INFINITY))
            .collect()
    }

    /// 1-based rank of the best of `targets`, any of which is a right answer.
    /// Ties count against them, so a system that cannot tell samples apart gets
    /// no credit.
    pub fn rank(&self, system: &System, q: &Features, targets: &[usize]) -> usize {
        let wrong_at_least_as_close = |parts: &[&str], pool: &mut dyn Iterator<Item = usize>| {
            let slots = self.slots(parts);
            let best = targets
                .iter()
                .map(|&t| self.distance(&slots, q, t, f32::INFINITY))
                .fold(f32::INFINITY, f32::min);
            pool.filter(|i| !targets.contains(i))
                .filter(|&i| self.distance(&slots, q, i, best).total_cmp(&best).is_le())
                .count()
        };
        let Some((coarse, size)) = system.shortlist else {
            return 1 + wrong_at_least_as_close(system.parts, &mut (0..self.len()));
        };
        let near = self.nearest(coarse, q, size);
        if near.iter().any(|i| targets.contains(i)) {
            1 + wrong_at_least_as_close(system.parts, &mut near.into_iter())
        } else {
            (1 + wrong_at_least_as_close(coarse, &mut (0..self.len()))).max(size + 1)
        }
    }

    /// Indices of the `n` closest samples, closest first.
    pub fn nearest(&self, parts: &[&str], q: &Features, n: usize) -> Vec<usize> {
        let mut found = order(&self.distances(parts, q));
        found.truncate(n);
        found
    }

    /// What a user would see: samples in `system`'s order. A shortlist system
    /// returns only its shortlist.
    pub fn search(&self, system: &System, q: &Features) -> Vec<usize> {
        let Some((coarse, size)) = system.shortlist else {
            return order(&self.distances(system.parts, q));
        };
        let slots = self.slots(system.parts);
        let mut near: Vec<(f32, usize)> = self
            .nearest(coarse, q, size)
            .into_iter()
            .map(|i| (self.distance(&slots, q, i, f32::INFINITY), i))
            .collect();
        near.sort_by(|a, b| a.0.total_cmp(&b.0).then(a.1.cmp(&b.1)));
        near.into_iter().map(|(_, i)| i).collect()
    }

    /// Distances from `q` to two samples.
    pub fn pair(&self, system: &System, q: &Features, samples: [usize; 2]) -> [f32; 2] {
        let slots = self.slots(system.parts);
        samples.map(|i| self.distance(&slots, q, i, f32::INFINITY))
    }

    /// Distances looking only at one part of the sound, for systems of a single
    /// representation that supports it.
    pub fn focused(&self, system: &System, q: &Features, focus: Focus) -> Option<Vec<f32>> {
        let [slot] = self.slots(system.parts)[..] else {
            return None;
        };
        self.library[slot]
            .iter()
            .map(|f| self.reps[slot].focused(&q[slot], f, focus))
            .collect()
    }

    /// Mean stored size of one sample for `system`.
    pub fn bytes(&self, system: &System) -> usize {
        self.slots(system.parts)
            .iter()
            .map(|&r| {
                let values: usize = self.library[r].iter().map(Vec::len).sum();
                values * self.reps[r].value_bytes() / self.len()
            })
            .sum()
    }

    /// Single-threaded `(extraction, query)` milliseconds.
    pub fn cost(&self, system: &System, clips: &[Clip]) -> (f32, f32) {
        let ms = |start: Instant, n: usize| start.elapsed().as_secs_f32() * 1000.0 / n as f32;
        let start = Instant::now();
        for clip in clips {
            for &r in &self.slots(system.parts) {
                std::hint::black_box(self.reps[r].extract(clip));
            }
        }
        let extract = ms(start, clips.len());
        let queries = [0, 1, 2, 3, 4].map(|k| self.features(k * self.len() / 5));
        let start = Instant::now();
        for q in &queries {
            std::hint::black_box(self.search(system, q));
        }
        (extract, ms(start, queries.len()))
    }
}

pub fn order(distances: &[f32]) -> Vec<usize> {
    let mut idx: Vec<usize> = (0..distances.len()).collect();
    idx.sort_by(|&a, &b| distances[a].total_cmp(&distances[b]).then(a.cmp(&b)));
    idx
}

#[cfg(test)]
mod tests {
    use super::*;

    fn bank(names: &[&str], n: usize) -> (Vec<&'static System>, Bank) {
        let systems = systems(Some(names)).unwrap();
        let bank = Bank::build(&systems, n, |i| Ok(tone(i))).unwrap();
        (systems, bank)
    }

    /// Decaying tones; the last two are the same sound.
    fn tone(i: usize) -> Clip {
        let i = i.min(58) as f32;
        let x = (0..8000).map(|t| {
            let t = t as f32 / 44_100.0;
            (t * (300.0 + 90.0 * i)).sin() * (-t * (8.0 + i)).exp()
        });
        Clip::new(x.collect())
    }

    #[test]
    fn ties_rank_against_the_target_unless_they_are_the_target() {
        let (s, bank) = bank(&["grid-floor40", "hybrid-50", "blend-3"], 60);
        for s in s {
            let q = bank.features(58);
            assert_eq!(bank.rank(s, &q, &[58]), 2, "{}", s.name);
            assert_eq!(bank.rank(s, &q, &[58, 59]), 1, "{}", s.name);
        }
    }

    #[test]
    fn rank_agrees_with_the_visible_order() {
        let (systems, bank) = bank(&["image-floor50", "blend-3", "hybrid-50"], 58);
        for s in systems {
            let q = bank.features(10);
            for (at, i) in bank.search(s, &q).into_iter().enumerate() {
                assert_eq!(bank.rank(s, &q, &[i]), at + 1, "{}", s.name);
            }
        }
    }

    /// What ships must be what was measured: Linda's profiles order sounds
    /// exactly as the systems the results are reported for.
    #[test]
    fn linda_profiles_rank_like_the_systems_they_came_from() {
        use linda::{Analyzer, AudioView, Focus, Profile};
        let (systems, bank) = bank(&["grid+image-lite", "image-u8"], 58);
        let linda = Analyzer::new();
        for (system, profile) in systems
            .into_iter()
            .zip([Profile::ONE_SHOT_COMPACT, Profile::ONE_SHOT_AUDITORY])
        {
            let reps: Vec<_> = (0..58)
                .map(|i| {
                    let clip = tone(i);
                    let audio = AudioView::interleaved(&clip.raw, 1, 44_100).unwrap();
                    linda.represent(&audio, profile).unwrap()
                })
                .collect();
            // Straight from the representation, before the bank rescales it.
            let distances = |name: &str| -> Vec<f32> {
                let slot = bank.slots(&[name])[0];
                let all = &bank.library[slot];
                let to = |f: &Vec<f32>| bank.reps[slot].distance(&all[10], f);
                all.iter().map(to).collect()
            };
            let mine: Vec<f32> = reps
                .iter()
                .map(|r| reps[10].compare(r, Focus::Whole).unwrap().distance)
                .collect();
            if profile == Profile::ONE_SHOT_AUDITORY {
                assert_eq!(order(&mine), order(&distances("image-u8")));
            } else {
                let parts = distances("grid-u8")
                    .into_iter()
                    .zip(distances("image-lite"));
                for (d, (grid, image)) in mine.iter().zip(parts) {
                    let want = (grid / 6.265 + image / 333.5) / 2.0;
                    assert!((d - want).abs() < 1e-3, "{}: {d} {want}", system.name);
                }
            }
        }
    }

    #[test]
    fn a_target_outside_the_shortlist_ranks_below_it() {
        let (s, bank) = bank(&["hybrid-50"], 58);
        let q = bank.features(0);
        let shown = bank.search(s[0], &q);
        assert_eq!(shown.len(), 50);
        for i in (0..58).filter(|i| !shown.contains(i)) {
            assert!(bank.rank(s[0], &q, &[i]) > 50);
        }
    }
}
