//! Blind listening test. A listener hears a reference and two library sounds
//! and says which is closer. Pairs are chosen where the leading methods pick
//! different nearest neighbours, so every answer favours one over another.
//!
//! The page never learns which method chose what; that stays in `key.json`.

use std::collections::{BTreeMap, HashSet};
use std::fmt::Write;
use std::path::Path;

use serde::{Deserialize, Serialize};

use crate::corpus::{load_mono, Entry};
use crate::dsp::{Rng, SR};
use crate::methods::{self, Clip};
use crate::run::{index, mean, order, parallel};

pub const CONTENDERS: [&str; 4] = ["mfcc-stats", "pampalk-floor50", "grid-floor40", "blend-3"];
const PAGE: &str = include_str!("listen.html");

#[derive(Serialize, Deserialize)]
struct Key {
    test: String,
    trials: Vec<Trial>,
}

#[derive(Clone, Serialize, Deserialize)]
struct Trial {
    reference: String,
    class: Option<String>,
    /// The two sounds, in the order presented.
    options: [String; 2],
    /// Index of the earlier trial this repeats with the options swapped.
    repeat_of: Option<usize>,
    /// Which option (0 or 1) each method considers closer.
    predictions: BTreeMap<String, usize>,
}

#[derive(Deserialize)]
struct Ratings {
    test: String,
    rater: String,
    /// 0 or 1 for the closer option, `None` for "can't tell" or unanswered.
    answers: Vec<Option<usize>>,
}

pub fn build(
    entries: &[Entry],
    contenders: &[&str],
    wanted: usize,
    out: &Path,
) -> Result<(), String> {
    let clips: Vec<Clip> = entries
        .iter()
        .map(|e| load_mono(&e.path).map(Clip::new))
        .collect::<Result<_, _>>()?;
    // Distances between all library sounds, per method.
    let mut tables: Vec<(&str, Vec<Vec<f32>>)> = Vec::new();
    for mut m in methods::all() {
        eprintln!("ranking with {}", m.name());
        let (library, _) = index(m.as_mut(), &clips);
        let m: &dyn methods::Method = m.as_ref();
        let table = parallel(library.len(), |a| {
            library.iter().map(|b| m.distance(&library[a], b)).collect()
        });
        tables.push((m.name(), table));
    }
    let picks: Vec<Vec<usize>> = contenders
        .iter()
        .map(|c| {
            let (_, table) = tables
                .iter()
                .find(|(name, _)| name == c)
                .ok_or_else(|| format!("{c} cannot be a contender"))?;
            Ok((0..entries.len())
                .map(|q| order(&table[q]).into_iter().find(|&i| i != q).unwrap_or(q))
                .collect())
        })
        .collect::<Result<_, String>>()?;

    let mut rng = Rng::new(21);
    let chosen = choose(entries, &picks, wanted, &mut rng);
    if chosen.is_empty() {
        return Err("the contenders agree on every reference; nothing to compare".into());
    }
    let name = |i: usize| entries[i].path.display().to_string();
    let mut trials: Vec<Trial> = chosen
        .iter()
        .map(|&[r, x, y]| Trial {
            reference: name(r),
            class: entries[r].class.clone(),
            options: [name(x), name(y)],
            repeat_of: None,
            predictions: tables
                .iter()
                .filter(|(_, t)| t[r][x] != t[r][y])
                .map(|(m, t)| ((*m).to_owned(), usize::from(t[r][y] < t[r][x])))
                .collect(),
        })
        .collect();
    let mut sounds = chosen;
    // One in ten comes back swapped, to measure how consistent a rater is.
    for i in 0..trials.len().div_ceil(10) {
        let mut again = trials[i].clone();
        again.options.swap(0, 1);
        again.repeat_of = Some(i);
        again.predictions.values_mut().for_each(|p| *p = 1 - *p);
        trials.push(again);
        let [r, x, y] = sounds[i];
        sounds.push([r, y, x]);
    }

    let mut audio: BTreeMap<usize, String> = BTreeMap::new();
    for &i in sounds.iter().flatten() {
        audio
            .entry(i)
            .or_insert_with(|| base64(&wav(&clips[i].norm)));
    }
    // Opaque positions, so nothing in the page hints at a file or method.
    let slot: BTreeMap<usize, usize> = audio.keys().enumerate().map(|(n, &i)| (i, n)).collect();
    let page_trials: Vec<[usize; 3]> = sounds.iter().map(|t| t.map(|i| slot[&i])).collect();
    let test = format!("{:016x}", {
        let mut h = Rng::new(trials.len() as u64);
        sounds.iter().flatten().fold(0u64, |acc, &i| {
            acc.rotate_left(7) ^ Rng::new(h.next() ^ i as u64).next()
        })
    });
    let data = serde_json::json!({
        "test": test,
        "trials": page_trials,
        "audio": audio.values().collect::<Vec<_>>(),
    });

    std::fs::create_dir_all(out).map_err(|e| e.to_string())?;
    let save = |file: &str, text: String| {
        std::fs::write(out.join(file), text).map_err(|e| format!("{file}: {e}"))
    };
    save(
        "listen.html",
        PAGE.replace("/*DATA*/null", &data.to_string()),
    )?;
    let count = trials.len();
    let key = Key { test, trials };
    save(
        "key.json",
        serde_json::to_string_pretty(&key).map_err(|e| e.to_string())?,
    )?;
    eprintln!(
        "{count} trials. Open {}; keep key.json unread until you are done.",
        out.join("listen.html").display()
    );
    Ok(())
}

/// `[reference, option, option]` triplets where two contenders disagree,
/// spread evenly over instruments and contender pairs.
fn choose(
    entries: &[Entry],
    picks: &[Vec<usize>],
    wanted: usize,
    rng: &mut Rng,
) -> Vec<[usize; 3]> {
    let mut by_class: BTreeMap<&str, Vec<usize>> = BTreeMap::new();
    for (i, e) in entries.iter().enumerate() {
        if let Some(c) = &e.class {
            by_class.entry(c).or_default().push(i);
        }
    }
    if by_class.is_empty() {
        by_class.insert("", (0..entries.len()).collect());
    }
    for refs in by_class.values_mut() {
        for i in (1..refs.len()).rev() {
            refs.swap(i, rng.below(i + 1));
        }
    }
    let pairs: Vec<(usize, usize)> = (0..picks.len())
        .flat_map(|a| (a + 1..picks.len()).map(move |b| (a, b)))
        .collect();
    let mut seen = HashSet::new();
    let mut out = Vec::new();
    let mut turn = 0;
    while out.len() < wanted && by_class.values().any(|r| !r.is_empty()) {
        for refs in by_class.values_mut() {
            let Some(r) = refs.pop() else { continue };
            // One triplet per reference, from the next pair that disagrees.
            let found = (0..pairs.len()).find_map(|k| {
                let (a, b) = pairs[(turn + k) % pairs.len()];
                let (x, y) = (picks[a][r], picks[b][r]);
                (x != y && x != r && y != r).then_some((x, y))
            });
            turn += 1;
            if let Some((x, y)) = found {
                if out.len() < wanted && seen.insert((r, x.min(y), x.max(y))) {
                    out.push(if rng.below(2) == 0 {
                        [r, x, y]
                    } else {
                        [r, y, x]
                    });
                }
            }
        }
    }
    for i in (1..out.len()).rev() {
        out.swap(i, rng.below(i + 1));
    }
    out
}

/// 16-bit mono WAV, at most 2 s, matched on its loudest 100 ms so that level
/// does not decide the answer.
fn wav(x: &[f32]) -> Vec<u8> {
    let x = &x[..x.len().min(2 * SR as usize)];
    let win = (SR / 10.0) as usize;
    let loudest = x
        .chunks(win / 2)
        .map(|c| c.iter().map(|v| v * v).sum::<f32>())
        .collect::<Vec<_>>()
        .windows(2)
        .map(|w| w[0] + w[1])
        .fold(x.iter().take(win).map(|v| v * v).sum::<f32>(), f32::max);
    let rms = (loudest / win as f32).sqrt();
    let peak = crate::dsp::peak(x).max(1e-9);
    let gain = (0.12 / rms.max(1e-9)).min(0.9 / peak);
    let data: Vec<u8> = x
        .iter()
        .flat_map(|v| ((v * gain * 32767.0) as i16).to_le_bytes())
        .collect();
    let rate = SR as u32;
    let mut out = Vec::with_capacity(44 + data.len());
    out.extend(b"RIFF");
    out.extend((36 + data.len() as u32).to_le_bytes());
    out.extend(b"WAVEfmt ");
    out.extend(16u32.to_le_bytes());
    out.extend(1u16.to_le_bytes());
    out.extend(1u16.to_le_bytes());
    out.extend(rate.to_le_bytes());
    out.extend((rate * 2).to_le_bytes());
    out.extend(2u16.to_le_bytes());
    out.extend(16u16.to_le_bytes());
    out.extend(b"data");
    out.extend((data.len() as u32).to_le_bytes());
    out.extend(data);
    out
}

fn base64(bytes: &[u8]) -> String {
    const ABC: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let at = |i: usize| chunk.get(i).copied().unwrap_or(0) as u32;
        let word = at(0) << 16 | at(1) << 8 | at(2);
        for i in 0..4 {
            if i <= chunk.len() {
                out.push(ABC[(word >> (18 - 6 * i) & 63) as usize] as char);
            } else {
                out.push('=');
            }
        }
    }
    out
}

pub fn score(key: &str, ratings: &[&str]) -> Result<String, String> {
    let read = |p: &str| std::fs::read_to_string(p).map_err(|e| format!("{p}: {e}"));
    let key: Key = serde_json::from_str(&read(key)?).map_err(|e| format!("{key}: {e}"))?;
    let mut raters = Vec::new();
    for path in ratings {
        let r: Ratings = serde_json::from_str(&read(path)?).map_err(|e| format!("{path}: {e}"))?;
        if r.test != key.test || r.answers.len() != key.trials.len() {
            return Err(format!("{path} answers a different test than this key"));
        }
        raters.push(r);
    }
    if raters.is_empty() {
        return Err("score needs at least one --ratings".into());
    }
    Ok(report(&key, &raters))
}

fn report(key: &Key, raters: &[Ratings]) -> String {
    let mut out = String::new();
    let w = &mut out;
    let fresh: Vec<usize> = (0..key.trials.len())
        .filter(|&t| key.trials[t].repeat_of.is_none())
        .collect();
    let _ = writeln!(w, "{} triplets, {} rater(s)\n", fresh.len(), raters.len());
    for r in raters {
        let repeats: Vec<f32> = key
            .trials
            .iter()
            .enumerate()
            .filter_map(|(t, trial)| {
                let (now, before) = (r.answers[t]?, r.answers[trial.repeat_of?]?);
                Some(f32::from(now != before))
            })
            .collect();
        let decided = fresh.iter().filter(|&&t| r.answers[t].is_some()).count();
        let _ = writeln!(
            w,
            "{}: decided {decided}/{}, gave the same answer on {:.0}% of {} repeats",
            r.rater,
            fresh.len(),
            100.0 * mean(repeats.iter().copied()),
            repeats.len()
        );
    }
    let between: Vec<f32> = raters
        .iter()
        .enumerate()
        .flat_map(|(i, a)| raters[i + 1..].iter().map(move |b| (a, b)))
        .flat_map(|(a, b)| {
            fresh
                .iter()
                .filter_map(|&t| Some(f32::from(a.answers[t]? == b.answers[t]?)))
                .collect::<Vec<_>>()
        })
        .collect();
    if !between.is_empty() {
        let agreement = 100.0 * mean(between.iter().copied());
        let _ = writeln!(
            w,
            "Raters agree with each other {agreement:.0}% of the time."
        );
    }

    let mut methods: Vec<&String> = key
        .trials
        .iter()
        .flat_map(|t| t.predictions.keys())
        .collect();
    methods.sort();
    methods.dedup();
    let mut rows: Vec<(f32, String)> = methods
        .into_iter()
        .filter_map(|m| {
            // Average raters within a triplet first: triplets are the sample.
            let per: Vec<f32> = fresh
                .iter()
                .filter_map(|&t| {
                    let p = key.trials[t].predictions.get(m)?;
                    let votes: Vec<f32> = raters
                        .iter()
                        .filter_map(|r| r.answers[t].map(|a| f32::from(a == *p)))
                        .collect();
                    (!votes.is_empty()).then(|| mean(votes))
                })
                .collect();
            if per.is_empty() {
                return None;
            }
            let mut rng = Rng::new(5);
            let mut boot: Vec<f32> = (0..1000)
                .map(|_| mean((0..per.len()).map(|_| per[rng.below(per.len())])))
                .collect();
            boot.sort_by(f32::total_cmp);
            let share = mean(per.iter().copied());
            let row = format!(
                "| {m} | {:.0} ({:.0}-{:.0}) | {} |",
                share * 100.0,
                boot[25] * 100.0,
                boot[974] * 100.0,
                per.len()
            );
            Some((share, row))
        })
        .collect();
    rows.sort_by(|a, b| b.0.total_cmp(&a.0));
    let _ = writeln!(
        w,
        "\n| method | agrees with listeners % (95% CI) | triplets |\n|---|---|---|"
    );
    for (_, row) in rows {
        let _ = writeln!(w, "{row}");
    }
    let _ = writeln!(
        w,
        "\n50% is a coin flip. Triplets are ones the contenders disagree on, so\nthese are harder than typical searches and only comparable to each other."
    );
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn base64_pads_like_the_rfc() {
        for (raw, want) in [("", ""), ("f", "Zg=="), ("fo", "Zm8="), ("foo", "Zm9v")] {
            assert_eq!(base64(raw.as_bytes()), want);
        }
    }

    fn trial(repeat_of: Option<usize>, a: usize, b: usize) -> Trial {
        Trial {
            reference: "r".into(),
            class: None,
            options: ["x".into(), "y".into()],
            repeat_of,
            predictions: [("good".to_owned(), a), ("bad".to_owned(), b)].into(),
        }
    }

    #[test]
    fn scoring_credits_agreement_and_excludes_repeats() {
        let key = Key {
            test: "t".into(),
            trials: vec![trial(None, 0, 1), trial(None, 1, 0), trial(Some(0), 1, 0)],
        };
        let rater = Ratings {
            test: "t".into(),
            rater: "me".into(),
            answers: vec![Some(0), Some(1), Some(1)],
        };
        let text = report(&key, &[rater]);
        assert!(text.contains("| good | 100 (100-100) | 2 |"), "{text}");
        assert!(text.contains("| bad | 0 (0-0) | 2 |"), "{text}");
        assert!(text.contains("same answer on 100% of 1 repeats"), "{text}");
    }

    #[test]
    fn undecided_triplets_count_for_nobody() {
        let key = Key {
            test: "t".into(),
            trials: vec![trial(None, 0, 1), trial(None, 0, 1)],
        };
        let rater = Ratings {
            test: "t".into(),
            rater: "me".into(),
            answers: vec![Some(0), None],
        };
        let text = report(&key, &[rater]);
        assert!(text.contains("| good | 100 (100-100) | 1 |"), "{text}");
        assert!(text.contains("decided 1/2"), "{text}");
    }
}
