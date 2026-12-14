//! Blind listening tests. Pages never learn which system chose what; that stays
//! in `key.json`.
//!
//! - `listen`: a reference and two sounds, which is closer? Pairs are drawn where
//!   the leading systems pick different nearest neighbours, so every answer
//!   favours one over another.
//! - `rate` (in `rate.rs`): how good a substitute is each search result?
//!
//! The reference and its near copies are never offered as results.

use std::collections::BTreeMap;
use std::fmt::Write;
use std::path::Path;

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::corpus::{Category, Entry, Pcm};
use crate::dsp::{peak, Rng, SR};
use crate::engine::{Bank, System};
use crate::methods::Clip;
use crate::run::pick_queries;
use crate::stats::mean;
use punks_core::similarity::parallel;

pub const CONTENDERS: [&str; 3] = ["grid+image-lite", "image-floor50", "grid-floor40"];

#[derive(Serialize, Deserialize)]
pub struct Key {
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
pub struct Ratings {
    test: String,
    rater: String,
    /// 0 or 1 for the closer option, `None` for "can't tell" or unanswered.
    answers: Vec<Option<usize>>,
}

/// The sounds a page plays, stored once each under positions that hint at
/// neither file nor system.
pub fn page(
    template: &str,
    clips: &dyn Fn(usize) -> Result<Vec<f32>, String>,
    sounds: &[Vec<usize>],
) -> Result<(String, String), String> {
    let mut used: Vec<usize> = sounds.iter().flatten().copied().collect();
    used.sort_unstable();
    used.dedup();
    let audio: Vec<String> = used
        .iter()
        .map(|&i| Ok(base64(&wav16(&playable(&Clip::new(clips(i)?).norm)))))
        .collect::<Result<_, String>>()?;
    let slot = |i: &usize| used.binary_search(i).expect("every sound is listed");
    let trials: Vec<Vec<usize>> = sounds
        .iter()
        .map(|t| t.iter().map(slot).collect())
        .collect();
    // Any change to the trials is a different test, so old answers are refused.
    let mut hash = Sha256::new();
    for t in sounds {
        for i in t {
            hash.update((*i as u64).to_le_bytes());
        }
        hash.update([0xff]);
    }
    for a in &audio {
        hash.update(a);
    }
    let test = format!("{:x}", hash.finalize())[..16].to_owned();
    let data = serde_json::json!({ "test": test, "trials": trials, "audio": audio });
    Ok((test, template.replace("/*DATA*/null", &data.to_string())))
}

pub fn save(out: &Path, name: &str, html: String, key: &impl Serialize) -> Result<(), String> {
    std::fs::create_dir_all(out).map_err(|e| e.to_string())?;
    let write = |file: &str, text: String| {
        std::fs::write(out.join(file), text).map_err(|e| format!("{file}: {e}"))
    };
    write(name, html)?;
    let key = serde_json::to_string_pretty(key).map_err(|e| e.to_string())?;
    write("key.json", key)?;
    eprintln!(
        "Open {}; keep key.json unread until you are done.",
        out.join(name).display()
    );
    Ok(())
}

/// Samples in `system`'s order with the reference and its near copies removed.
pub fn alternatives(
    bank: &Bank,
    system: &System,
    entries: &[Entry],
    reference: usize,
) -> Vec<usize> {
    let mut found = bank.search(system, &bank.features(reference));
    found.retain(|&i| entries[i].group != entries[reference].group);
    found
}

/// Sounds an instrument needs before it supplies references.
const COMMON: usize = 100;

/// Labelled one-shots, instruments in turn and packs in turn within each.
pub fn references(entries: &[Entry]) -> Vec<usize> {
    let mut by_class: BTreeMap<&str, Vec<usize>> = BTreeMap::new();
    let fit = |e: &Entry| e.category == Category::OneShot;
    for i in pick_queries(entries, usize::MAX, |e| fit(e) && e.class.is_some()) {
        let class = entries[i].class.as_deref().unwrap_or_default();
        by_class.entry(class).or_default().push(i);
    }
    if by_class.is_empty() {
        return pick_queries(entries, usize::MAX, fit);
    }
    // Instruments a library holds only a handful of cannot offer substitutes.
    let mut sizes: BTreeMap<&str, usize> = BTreeMap::new();
    for class in entries.iter().filter_map(|e| e.class.as_deref()) {
        *sizes.entry(class).or_default() += 1;
    }
    if by_class.keys().any(|c| sizes[c] >= COMMON) {
        by_class.retain(|c, _| sizes[c] >= COMMON);
    }
    let deepest = by_class.values().map(Vec::len).max().unwrap_or(0);
    (0..deepest)
        .flat_map(|d| by_class.values().filter_map(move |v| v.get(d).copied()))
        .collect()
}

/// A/B test: which of two sounds is closer to the reference?
pub fn build(
    entries: &[Entry],
    pcm: &Pcm,
    contenders: &[&'static System],
    wanted: usize,
    out: &Path,
) -> Result<(), String> {
    let load = |i: usize| pcm.load(entries[i].audio);
    let bank = Bank::build(contenders, entries.len(), |i| load(i).map(Clip::new))?;
    let pairs: Vec<(usize, usize)> = (0..contenders.len())
        .flat_map(|a| (a + 1..contenders.len()).map(move |b| (a, b)))
        .collect();
    let mut rng = Rng::new(21);
    let (mut trials, mut sounds) = (Vec::new(), Vec::new());
    // Enough references that some may be dropped where everyone agrees.
    let pool: Vec<usize> = references(entries).into_iter().take(wanted * 4).collect();
    let picks: Vec<Vec<usize>> = parallel(pool.len(), |r| {
        contenders
            .iter()
            .filter_map(|s| alternatives(&bank, s, entries, pool[r]).first().copied())
            .collect()
    });
    let name = |i: usize| entries[i].path.display().to_string();
    for (turn, (&r, picks)) in pool.iter().zip(&picks).enumerate() {
        // The next pair of contenders that disagrees here.
        let found = (0..pairs.len()).find_map(|k| {
            let (a, b) = pairs[(turn + k) % pairs.len()];
            let (x, y) = (*picks.get(a)?, *picks.get(b)?);
            (x != y).then_some((x, y))
        });
        let Some((x, y)) = found else { continue };
        let (x, y) = if rng.below(2) == 0 { (x, y) } else { (y, x) };
        let features = bank.features(r);
        trials.push(Trial {
            reference: name(r),
            class: entries[r].class.clone(),
            options: [name(x), name(y)],
            repeat_of: None,
            predictions: contenders
                .iter()
                .filter_map(|s| {
                    let d = bank.pair(s, &features, [x, y]);
                    (d[0] != d[1]).then(|| (s.name.to_owned(), usize::from(d[1] < d[0])))
                })
                .collect(),
        });
        sounds.push(vec![r, x, y]);
        if trials.len() == wanted {
            break;
        }
    }
    if trials.is_empty() {
        return Err("the contenders agree on every reference; nothing to compare".into());
    }
    let mut order: Vec<usize> = (0..trials.len()).collect();
    rng.shuffle(&mut order);
    trials = order.iter().map(|&i| trials[i].clone()).collect();
    sounds = order.iter().map(|&i| sounds[i].clone()).collect();
    // One in ten comes back swapped, to measure how consistent a rater is.
    for i in 0..trials.len().div_ceil(10) {
        let mut again = trials[i].clone();
        again.options.swap(0, 1);
        again.repeat_of = Some(i);
        again.predictions.values_mut().for_each(|p| *p = 1 - *p);
        trials.push(again);
        sounds.push(vec![sounds[i][0], sounds[i][2], sounds[i][1]]);
    }
    let (test, html) = page(include_str!("listen.html"), &load, &sounds)?;
    eprintln!("{} trials", trials.len());
    save(out, "listen.html", html, &Key { test, trials })
}

/// A clip as a listener hears it: at most 2 s, matched on its loudest 100 ms so
/// that level does not decide the answer.
fn playable(x: &[f32]) -> Vec<f32> {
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
    let gain = (0.12 / rms.max(1e-9)).min(0.9 / peak(x).max(1e-9));
    x.iter().map(|v| v * gain).collect()
}

/// 16-bit mono WAV at [`SR`].
pub fn wav16(x: &[f32]) -> Vec<u8> {
    let data: Vec<u8> = x
        .iter()
        .flat_map(|v| ((v * 32767.0) as i16).to_le_bytes())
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

pub fn score(key: &Key, raters: &[Ratings]) -> Result<String, String> {
    for r in raters {
        if r.test != key.test || r.answers.len() != key.trials.len() {
            return Err(format!(
                "{} answered a different test than this key",
                r.rater
            ));
        }
    }
    Ok(report(key, raters))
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
