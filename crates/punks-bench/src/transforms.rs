//! Degradations applied to a library sample to make a query whose right answer
//! is known. They model how a producer's reference actually differs from the
//! file they are looking for.

use crate::dsp::{peak, resample, Rng, SR};

pub struct Transform {
    pub name: &'static str,
    pub apply: fn(&[f32], &[f32], &mut Rng) -> Vec<f32>,
}

/// Each `apply` takes the sample, another random library sample (for layering)
/// and a seeded generator.
pub const ALL: &[Transform] = &[
    // Handling differences: a competent engine should score ~100%.
    Transform {
        name: "gain-12dB",
        apply: |x, _, _| x.iter().map(|v| v * 0.25).collect(),
    },
    Transform {
        name: "pad",
        apply: |x, _, _| {
            let mut y = vec![0.0; ms(80.0)];
            y.extend_from_slice(x);
            y.resize(y.len() + ms(300.0), 0.0);
            y
        },
    },
    Transform {
        name: "lofi-16k",
        apply: |x, _, _| resample(&resample(x, 44.1 / 16.0), 16.0 / 44.1),
    },
    // Editing.
    Transform {
        name: "late-10ms",
        apply: |x, _, _| x[ms(10.0).min(x.len() / 4)..].to_vec(),
    },
    Transform {
        name: "half-tail",
        apply: |x, _, _| {
            let keep = (x.len() / 2).max(1);
            let fade = ms(10.0).min(keep);
            let mut y = x[..keep].to_vec();
            for (i, v) in y[keep - fade..].iter_mut().enumerate() {
                *v *= 1.0 - i as f32 / fade as f32;
            }
            y
        },
    },
    Transform {
        name: "pitch+2",
        apply: |x, _, _| resample(x, 2f64.powf(2.0 / 12.0)),
    },
    Transform {
        name: "pitch-5",
        apply: |x, _, _| resample(x, 2f64.powf(-5.0 / 12.0)),
    },
    // Processing.
    Transform {
        name: "eq-tilt",
        apply: |x, _, _| {
            // +6 dB below ~200 Hz, -6 dB above ~4 kHz (one-pole shelves).
            let low = one_pole(x, 200.0);
            let top = one_pole(x, 4000.0);
            x.iter()
                .zip(low.iter().zip(&top))
                .map(|(v, (l, t))| v + l - 0.5 * (v - t))
                .collect()
        },
    },
    Transform {
        name: "compress",
        apply: |x, _, _| compress(x),
    },
    Transform {
        name: "clip+18dB",
        apply: |x, _, _| {
            let drive = 8.0 / peak(x).max(1e-9);
            x.iter().map(|v| (v * drive).tanh()).collect()
        },
    },
    Transform {
        name: "reverb",
        apply: |x, _, rng| reverb(x, rng),
    },
    // Imperfect isolation.
    Transform {
        name: "layer-9dB",
        apply: |x, other, _| mix(x, other, -9.0),
    },
    Transform {
        name: "bed+6dB",
        apply: |x, _, rng| mix(x, &bed(x.len(), rng), -6.0),
    },
    Transform {
        name: "bed+0dB",
        apply: |x, _, rng| mix(x, &bed(x.len(), rng), 0.0),
    },
];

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

/// 4:1 above -24 dB below peak, 1 ms attack, 80 ms release.
fn compress(x: &[f32]) -> Vec<f32> {
    let threshold = peak(x) * 0.063;
    let coef = |t: f32| 1.0 - (-1.0 / (t * SR / 1000.0)).exp();
    let (attack, release) = (coef(1.0), coef(80.0));
    let mut env = 0.0_f32;
    x.iter()
        .map(|v| {
            let level = v.abs();
            env += if level > env { attack } else { release } * (level - env);
            if env > threshold {
                v * (env / threshold).powf(-0.75)
            } else {
                *v
            }
        })
        .collect()
}

/// Dry plus a 0.6 s exponentially decaying noise tail, 10 dB down in energy.
fn reverb(x: &[f32], rng: &mut Rng) -> Vec<f32> {
    let len = ms(600.0);
    // Sparse taps keep direct convolution cheap while still diffuse.
    let taps: Vec<(usize, f32)> = (0..900)
        .map(|_| {
            let at = ms(8.0) + rng.below(len - ms(8.0));
            let decay = (-6.9 * at as f32 / len as f32).exp();
            (at, decay * rng.noise())
        })
        .collect();
    let mut wet = vec![0.0; x.len() + len];
    for &(at, g) in &taps {
        for (i, v) in x.iter().enumerate() {
            wet[i + at] += v * g;
        }
    }
    let dry: Vec<f32> = x.iter().copied().chain(vec![0.0; len]).collect();
    mix(&dry, &wet, -10.0)
}

/// A crude musical bed: detuned saw bass plus a noise layer.
fn bed(len: usize, rng: &mut Rng) -> Vec<f32> {
    let root = 41.2 * 2f32.powf(rng.below(12) as f32 / 12.0);
    let phase = rng.below(1000) as f32 / 1000.0;
    let mut low = 0.0;
    (0..len)
        .map(|i| {
            let t = i as f32 / SR;
            let saw = |hz: f32| 2.0 * ((t * hz + phase).fract() - 0.5);
            let raw = saw(root) + saw(root * 1.007) + saw(root * 3.0) * 0.4;
            low += 0.12 * (raw - low);
            low + 0.15 * rng.noise()
        })
        .collect()
}

/// Add `other` at `db` relative to the RMS energy of `x`.
fn mix(x: &[f32], other: &[f32], db: f32) -> Vec<f32> {
    let energy = |s: &[f32]| s.iter().map(|v| (v * v) as f64).sum::<f64>().max(1e-12);
    let used = &other[..other.len().min(x.len())];
    let gain = ((energy(x) / energy(used)).sqrt() as f32) * 10f32.powf(db / 20.0);
    x.iter()
        .enumerate()
        .map(|(i, v)| v + used.get(i).copied().unwrap_or(0.0) * gain)
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_transform_yields_finite_audible_output() {
        let x: Vec<f32> = (0..8820)
            .map(|i| (i as f32 * 0.02).sin() * (-(i as f32) / 2000.0).exp())
            .collect();
        for t in ALL {
            let y = (t.apply)(&x, &x[..3000], &mut Rng::new(1));
            assert!(y.iter().all(|v| v.is_finite()), "{}", t.name);
            assert!(peak(&y) > 0.01, "{}", t.name);
        }
    }

    #[test]
    fn mix_hits_the_requested_energy_ratio() {
        let x = vec![1.0; 1000];
        let y = mix(&x, &vec![0.1; 1000], -6.0);
        assert!((y[0] - 1.0 - 0.501).abs() < 0.01, "{}", y[0]);
    }
}
