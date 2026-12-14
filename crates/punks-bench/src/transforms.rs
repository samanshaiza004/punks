//! Degradations applied to a library sample to make a query whose right answer
//! is known. They model how a producer's reference differs from the file they
//! are looking for.
//!
//! Each family draws its amounts at random from a mild, moderate or severe
//! range, seeded by the sample's content hash. A query is therefore the same in
//! every run, whatever else is in the corpus.

use crate::dsp::{mask_power, peak, remask, resample, Rng, MASK_WIN, SR};

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Task {
    /// The sample itself, edited or processed.
    KnownItem,
    /// The sample with real music around it.
    Isolation,
}

#[derive(Clone, Copy)]
pub struct Condition {
    pub family: &'static str,
    pub task: Task,
    /// 0 mild, 1 moderate, 2 severe. `None` for families that should cost a
    /// competent engine nothing.
    pub level: Option<usize>,
    apply: fn(&Material, usize, &mut Rng) -> Vec<f32>,
}

/// What a degradation may draw on.
pub struct Material<'a> {
    pub x: &'a [f32],
    /// An unrelated sample, for layering.
    pub other: &'a [f32],
    /// Several seconds of unrelated music.
    pub bed: &'a [f32],
}

pub const LEVELS: [&str; 3] = ["mild", "moderate", "severe"];

impl Condition {
    pub fn name(&self) -> String {
        match self.level {
            Some(l) => format!("{} {}", self.family, LEVELS[l]),
            None => self.family.into(),
        }
    }

    /// `seed` identifies the sample.
    pub fn query(&self, material: &Material, seed: u64) -> Vec<f32> {
        let mut rng = Rng::new(
            self.name()
                .bytes()
                .fold(seed, |h, b| h.rotate_left(9) ^ Rng::new(b as u64).next()),
        );
        (self.apply)(material, self.level.unwrap_or(0), &mut rng)
    }
}

pub fn all() -> Vec<Condition> {
    use Task::{Isolation, KnownItem};
    type Apply = fn(&Material, usize, &mut Rng) -> Vec<f32>;
    let sanity: [(&str, Apply); 2] = [("gain", gain), ("pad", pad)];
    let graded: [(&str, Task, Apply); 13] = [
        ("lofi", KnownItem, lofi),
        ("late start", KnownItem, late),
        ("cut tail", KnownItem, cut_tail),
        ("pitch", KnownItem, pitch),
        ("eq", KnownItem, eq),
        ("filter", KnownItem, filter),
        ("compress", KnownItem, compress),
        ("clip", KnownItem, clip),
        ("reverb", KnownItem, reverb),
        ("layer", KnownItem, layer),
        ("in music", Isolation, in_music),
        ("in music, loose cut", Isolation, loose_cut),
        ("separated", Isolation, separated),
    ];
    let sanity = sanity.into_iter().map(|(family, apply)| Condition {
        family,
        task: KnownItem,
        level: None,
        apply,
    });
    let graded = graded.into_iter().flat_map(|(family, task, apply)| {
        (0..3).map(move |l| Condition {
            family,
            task,
            level: Some(l),
            apply,
        })
    });
    sanity.chain(graded).collect()
}

/// A uniform draw from this level's range.
fn amount(ranges: [(f32, f32); 3], level: usize, rng: &mut Rng) -> f32 {
    rng.range(ranges[level].0, ranges[level].1)
}

fn either(v: f32, rng: &mut Rng) -> f32 {
    if rng.below(2) == 0 {
        v
    } else {
        -v
    }
}

fn db(v: f32) -> f32 {
    10f32.powf(v / 20.0)
}

fn gain(m: &Material, _: usize, rng: &mut Rng) -> Vec<f32> {
    let g = db(rng.range(-24.0, -6.0));
    m.x.iter().map(|v| v * g).collect()
}

fn pad(m: &Material, _: usize, rng: &mut Rng) -> Vec<f32> {
    let mut y = vec![0.0; ms(rng.range(5.0, 300.0))];
    y.extend_from_slice(m.x);
    y.resize(y.len() + ms(rng.range(0.0, 500.0)), 0.0);
    y
}

fn lofi(m: &Material, level: usize, rng: &mut Rng) -> Vec<f32> {
    let rate = amount([(28e3, 36e3), (14e3, 24e3), (6e3, 12e3)], level, rng);
    let ratio = (SR / rate) as f64;
    resample(&resample(m.x, ratio), 1.0 / ratio)
}

fn late(m: &Material, level: usize, rng: &mut Rng) -> Vec<f32> {
    let cut = ms(amount([(1.0, 5.0), (5.0, 15.0), (15.0, 40.0)], level, rng));
    m.x[cut.min(m.x.len() / 4)..].to_vec()
}

fn cut_tail(m: &Material, level: usize, rng: &mut Rng) -> Vec<f32> {
    let share = amount([(0.6, 0.85), (0.35, 0.6), (0.15, 0.35)], level, rng);
    let keep = ((m.x.len() as f32 * share) as usize).max(1);
    let mut y = m.x[..keep].to_vec();
    let fade = ms(10.0).min(keep);
    for (i, v) in y[keep - fade..].iter_mut().enumerate() {
        *v *= 1.0 - i as f32 / fade as f32;
    }
    y
}

fn pitch(m: &Material, level: usize, rng: &mut Rng) -> Vec<f32> {
    let semitones = amount([(0.3, 1.5), (1.5, 4.0), (4.0, 9.0)], level, rng);
    let semitones = either(semitones, rng);
    resample(m.x, 2f64.powf(semitones as f64 / 12.0))
}

/// Low shelf, wide mid band and high shelf, each boosted or cut.
fn eq(m: &Material, level: usize, rng: &mut Rng) -> Vec<f32> {
    let mut band = || {
        let g = amount([(1.0, 3.0), (3.0, 6.0), (6.0, 12.0)], level, rng);
        db(either(g, rng)) - 1.0
    };
    let (low, mid, high) = (band(), band(), band());
    let (bass, body, top) = (
        one_pole(m.x, 180.0),
        one_pole(m.x, 900.0),
        one_pole(m.x, 4500.0),
    );
    (0..m.x.len())
        .map(|i| m.x[i] + low * bass[i] + mid * (top[i] - body[i]) + high * (m.x[i] - top[i]))
        .collect()
}

/// A 12 dB/octave low- or high-pass.
fn filter(m: &Material, level: usize, rng: &mut Rng) -> Vec<f32> {
    if rng.below(2) == 0 {
        let hz = amount([(7e3, 12e3), (3e3, 7e3), (800.0, 3e3)], level, rng);
        one_pole(&one_pole(m.x, hz), hz)
    } else {
        let hz = amount([(40.0, 100.0), (100.0, 300.0), (300.0, 1200.0)], level, rng);
        let high =
            |x: &[f32]| -> Vec<f32> { x.iter().zip(one_pole(x, hz)).map(|(v, l)| v - l).collect() };
        high(&high(m.x))
    }
}

/// Fast attack, 80 ms release, threshold relative to the peak.
fn compress(m: &Material, level: usize, rng: &mut Rng) -> Vec<f32> {
    let ratio = amount([(1.5, 2.5), (3.0, 5.0), (6.0, 20.0)], level, rng);
    let threshold = amount([(-18.0, -12.0), (-26.0, -18.0), (-36.0, -26.0)], level, rng);
    let threshold = peak(m.x) * db(threshold);
    let coef = |t: f32| 1.0 - (-1.0 / (t * SR / 1000.0)).exp();
    let (attack, release) = (coef(rng.range(0.3, 8.0)), coef(80.0));
    let mut env = 0.0_f32;
    m.x.iter()
        .map(|v| {
            let level = v.abs();
            env += if level > env { attack } else { release } * (level - env);
            if env > threshold {
                v * (env / threshold).powf(1.0 / ratio - 1.0)
            } else {
                *v
            }
        })
        .collect()
}

fn clip(m: &Material, level: usize, rng: &mut Rng) -> Vec<f32> {
    let drive = amount([(3.0, 8.0), (8.0, 16.0), (16.0, 30.0)], level, rng);
    let drive = db(drive) / peak(m.x).max(1e-9);
    m.x.iter().map(|v| (v * drive).tanh()).collect()
}

/// The sound plus an exponentially decaying diffuse tail.
fn reverb(m: &Material, level: usize, rng: &mut Rng) -> Vec<f32> {
    let wet_db = amount([(-22.0, -16.0), (-16.0, -9.0), (-9.0, -2.0)], level, rng);
    let len = ms(amount(
        [(200.0, 500.0), (400.0, 1000.0), (800.0, 2000.0)],
        level,
        rng,
    ));
    let start = ms(rng.range(2.0, 25.0));
    // Sparse taps keep direct convolution cheap while still diffuse.
    let taps: Vec<(usize, f32)> = (0..900)
        .map(|_| {
            let at = start + rng.below(len - start);
            let decay = (-6.9 * at as f32 / len as f32).exp();
            (at, decay * rng.noise())
        })
        .collect();
    let mut wet = vec![0.0; m.x.len() + len];
    for &(at, g) in &taps {
        for (w, v) in wet[at..].iter_mut().zip(m.x) {
            *w += v * g;
        }
    }
    let mut dry = m.x.to_vec();
    dry.resize(wet.len(), 0.0);
    mix(&dry, &wet, wet_db)
}

fn layer(m: &Material, level: usize, rng: &mut Rng) -> Vec<f32> {
    let at = amount([(-20.0, -14.0), (-14.0, -7.0), (-7.0, 0.0)], level, rng);
    mix(m.x, m.other, at)
}

/// Level of the music relative to the sample, in dB of energy.
fn music_db(level: usize, rng: &mut Rng) -> f32 {
    amount([(-18.0, -10.0), (-10.0, -4.0), (-4.0, 3.0)], level, rng)
}

/// `len` samples of the bed from a random place that is not a rest.
fn excerpt(bed: &[f32], len: usize, rng: &mut Rng) -> Vec<f32> {
    let loud = energy(bed) / bed.len().max(1) as f64;
    let room = bed.len().saturating_sub(len) + 1;
    let mut at = rng.below(room);
    for _ in 0..20 {
        let cut = &bed[at..(at + len).min(bed.len())];
        if energy(cut) / cut.len().max(1) as f64 > 0.1 * loud {
            break;
        }
        at = rng.below(room);
    }
    let mut cut = bed[at..(at + len).min(bed.len())].to_vec();
    cut.resize(len, 0.0);
    cut
}

fn in_music(m: &Material, level: usize, rng: &mut Rng) -> Vec<f32> {
    let bed = excerpt(m.bed, m.x.len(), rng);
    mix(m.x, &bed, music_db(level, rng))
}

/// Music underneath, and a selection that starts early and ends early or late.
fn loose_cut(m: &Material, level: usize, rng: &mut Rng) -> Vec<f32> {
    let early = ms(amount(
        [(0.0, 10.0), (10.0, 40.0), (40.0, 120.0)],
        level,
        rng,
    ));
    let mut x = vec![0.0; early];
    x.extend_from_slice(m.x);
    let slack = amount([(0.0, 0.1), (0.1, 0.3), (0.3, 0.6)], level, rng);
    let share = 1.0 + either(slack, rng);
    x.resize(early + ((m.x.len() as f32 * share) as usize).max(64), 0.0);
    let bed = excerpt(m.bed, x.len(), rng);
    mix(&x, &bed, music_db(level, rng))
}

/// A mix pulled apart by an imperfect separator: the right soft mask, spoiled
/// by patches of random error and a floor of leaked music.
fn separated(m: &Material, level: usize, rng: &mut Rng) -> Vec<f32> {
    let bed = excerpt(m.bed, m.x.len(), rng);
    let mixed = mix(m.x, &bed, music_db(level, rng) + 6.0);
    let music: Vec<f32> = mixed.iter().zip(m.x).map(|(y, x)| y - x).collect();
    let (want, other) = (mask_power(m.x), mask_power(&music));
    let error = amount([(0.1, 0.3), (0.3, 0.6), (0.6, 1.0)], level, rng);
    let leak = db(amount(
        [(-30.0, -24.0), (-24.0, -16.0), (-16.0, -10.0)],
        level,
        rng,
    ));
    // One error per patch of 4 frames by 8 bins, so it is audible as warbling.
    let across = MASK_WIN / 2 / 8 + 1;
    let patches: Vec<f32> = (0..(want.len() / 4 + 1) * across)
        .map(|_| 1.0 - error * rng.range(0.0, 1.0))
        .collect();
    remask(&mixed, |t, k| {
        let share = want[t][k] / (want[t][k] + other[t][k]).max(1e-20);
        (share * patches[t / 4 * across + k / 8]).max(leak)
    })
}

/// The attack of one sound joined to the body of another, with a short fade
/// between them at `split_ms`. A query for "this attack" or "this tail" has two
/// different right answers.
pub fn graft(attack: &[f32], body: &[f32], split_ms: f32) -> Vec<f32> {
    let (at, fade) = (ms(split_ms), ms(5.0));
    let level = peak(attack) / peak(body).max(1e-9);
    (0..body.len().max(at))
        .map(|i| {
            let t = (i as f32 - (at as f32 - fade as f32)) / fade as f32;
            let t = t.clamp(0.0, 1.0);
            let v = |x: &[f32]| x.get(i).copied().unwrap_or(0.0);
            v(attack) * (1.0 - t) + v(body) * level * t
        })
        .collect()
}

fn ms(t: f32) -> usize {
    (t * SR / 1000.0) as usize
}

fn one_pole(x: &[f32], hz: f32) -> Vec<f32> {
    let a = 1.0 - (-std::f32::consts::TAU * hz / SR).exp();
    let mut s = 0.0;
    x.iter()
        .map(|v| {
            s += a * (v - s);
            s
        })
        .collect()
}

fn energy(x: &[f32]) -> f64 {
    x.iter().map(|v| (*v as f64).powi(2)).sum()
}

/// Add `other` at `db` relative to the RMS energy of `x`.
fn mix(x: &[f32], other: &[f32], db: f32) -> Vec<f32> {
    let used = &other[..other.len().min(x.len())];
    let gain = ((energy(x) / energy(used).max(1e-12)).sqrt() as f32) * 10f32.powf(db / 20.0);
    x.iter()
        .enumerate()
        .map(|(i, v)| v + used.get(i).copied().unwrap_or(0.0) * gain)
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tone(n: usize, rate: f32) -> Vec<f32> {
        (0..n)
            .map(|i| (i as f32 * rate).sin() * (-(i as f32) / 2000.0).exp())
            .collect()
    }

    #[test]
    fn every_condition_is_finite_audible_and_repeatable() {
        let (other, bed) = (tone(3000, 0.05), vec![0.3; 200_000]);
        // A one-shot, a click of 1 ms, and a single sample.
        for n in [8820, 44, 1] {
            let x: Vec<f32> = (0..n).map(|i| (1.0 + i as f32 * 0.02).sin()).collect();
            let m = Material {
                x: &x,
                other: &other,
                bed: &bed,
            };
            for c in all() {
                let y = c.query(&m, 9);
                assert!(y.iter().all(|v| v.is_finite()), "{} {n}", c.name());
                assert!(peak(&y) > 1e-6, "{} {n}", c.name());
                assert_eq!(y, c.query(&m, 9), "{} {n}", c.name());
            }
        }
    }

    #[test]
    fn severity_increases_the_damage() {
        let (x, other) = (tone(20_000, 0.03), tone(3000, 0.05));
        let mut rng = Rng::new(4);
        let bed: Vec<f32> = (0..200_000).map(|_| rng.noise()).collect();
        let m = Material {
            x: &x,
            other: &other,
            bed: &bed,
        };
        // Families that keep the sample aligned with the original.
        for family in ["eq", "compress", "clip", "layer", "in music", "separated"] {
            let damage: Vec<f32> = (0..3)
                .map(|l| {
                    let c = all()
                        .into_iter()
                        .find(|c| c.family == family && c.level == Some(l))
                        .unwrap();
                    (0..20)
                        .map(|s| {
                            let y = c.query(&m, s);
                            1.0 - crate::dsp::best_correlation(&x, &y[..x.len()], 0)
                        })
                        .sum()
                })
                .collect();
            assert!(damage[0] < damage[1], "{family} {damage:?}");
            assert!(damage[1] < damage[2], "{family} {damage:?}");
        }
    }

    #[test]
    fn a_graft_has_one_attack_and_the_other_body() {
        let (a, b) = (vec![0.5; 10_000], vec![-1.0; 20_000]);
        let y = graft(&a, &b, 50.0);
        assert_eq!(y.len(), 20_000);
        assert_eq!((y[0], y[ms(44.0)]), (0.5, 0.5));
        assert_eq!((y[ms(51.0)], y[19_999]), (-0.5, -0.5));
    }

    #[test]
    fn mix_hits_the_requested_energy_ratio() {
        let x = vec![1.0; 1000];
        let y = mix(&x, &vec![0.1; 1000], -6.0);
        assert!((y[0] - 1.0 - 0.501).abs() < 0.01, "{}", y[0]);
    }
}
