//! Spectral building blocks. Public so that research can try other recipes; not
//! part of any profile's contract.
//!
//! Equation numbers refer to Pampalk, Herrera & Goto, "Computational Models of
//! Similarity for Drum Samples", IEEE TASLP 16(2), 2008.

use realfft::RealFftPlanner;

/// Profiles see audio at this rate, whatever the source.
pub const SR: f32 = 44_100.0;

/// A periodic Hann window, which sums to a constant when it overlaps by half.
pub fn hann(n: usize) -> Vec<f32> {
    (0..n)
        .map(|i| 0.5 - 0.5 * (std::f32::consts::TAU * i as f32 / n as f32).cos())
        .collect()
}

/// Centered Hann power spectrogram. Frame `t` is centered on sample `t * hop`.
/// `fft >= win` zero-pads, which interpolates the spectrum for narrow low bands.
pub fn power_frames(x: &[f32], win: usize, hop: usize, fft: usize) -> Vec<Vec<f32>> {
    let plan = RealFftPlanner::<f32>::new().plan_fft_forward(fft);
    let window = hann(win);
    // Scale so a full-scale sine at a bin center has power 1 (0 dBFS).
    let scale = (2.0 / window.iter().sum::<f32>()).powi(2);
    let mut input = plan.make_input_vec();
    let mut output = plan.make_output_vec();
    let half = (win / 2) as isize;
    (0..x.len().div_ceil(hop).max(1))
        .map(|t| {
            let start = (t * hop) as isize - half;
            input.fill(0.0);
            for (i, w) in window.iter().enumerate() {
                let at = start + i as isize;
                if at >= 0 && (at as usize) < x.len() {
                    input[i] = x[at as usize] * w;
                }
            }
            plan.process(&mut input, &mut output)
                .expect("buffer sizes come from the plan");
            output.iter().map(|c| c.norm_sqr() * scale).collect()
        })
        .collect()
}

/// Mel scale (Eq. 6).
pub fn mel(hz: f32) -> f32 {
    (1.0 + hz / 700.0).ln() * 1127.0105
}

/// Bark scale (Eq. 7).
pub fn bark(hz: f32) -> f32 {
    let k = hz / 1000.0;
    13.0 * (0.76 * k).atan() + 3.5 * (k / 7.5).powi(2).atan()
}

/// Terhardt outer/middle-ear response in dB (Eq. 5).
pub fn terhardt_db(hz: f32) -> f32 {
    let k = hz.max(10.0) / 1000.0;
    -3.64 * k.powf(-0.8) + 6.5 * (-0.6 * (k - 3.3).powi(2)).exp() - 1e-3 * k.powi(4)
}

/// Triangular filters with centers spaced evenly on `scale`, first at `lo` and
/// last at `hi`, each spanning its neighbours' centers.
pub struct Filterbank {
    bands: Vec<Vec<(usize, f32)>>,
}

impl Filterbank {
    /// `n` filters for the bins of an `fft`-point power spectrum at [`SR`].
    pub fn new(scale: fn(f32) -> f32, n: usize, lo: f32, hi: f32, fft: usize) -> Self {
        let step = (scale(hi) - scale(lo)) / (n - 1) as f32;
        let bands = (0..n)
            .map(|b| {
                let center = scale(lo) + b as f32 * step;
                let weights: Vec<(usize, f32)> = (1..=fft / 2)
                    .filter_map(|k| {
                        let z = scale(k as f32 * SR / fft as f32);
                        let w = 1.0 - ((z - center) / step).abs();
                        (w > 0.0).then_some((k, w))
                    })
                    .collect();
                if !weights.is_empty() {
                    return weights;
                }
                // Narrower than a bin: take the nearest one.
                let nearest = (1..=fft / 2)
                    .min_by(|&a, &b| {
                        let d = |k: usize| (scale(k as f32 * SR / fft as f32) - center).abs();
                        d(a).total_cmp(&d(b))
                    })
                    .expect("fft has bins");
                vec![(nearest, 1.0)]
            })
            .collect();
        Filterbank { bands }
    }

    /// Energy in each band.
    pub fn apply(&self, power: &[f32]) -> Vec<f32> {
        self.bands
            .iter()
            .map(|b| b.iter().map(|&(k, w)| power[k] * w).sum())
            .collect()
    }
}

/// Largest absolute value, 0 for nothing.
pub fn peak(x: &[f32]) -> f32 {
    x.iter().fold(0.0, |m, v| m.max(v.abs()))
}

/// Read `x` at `ratio` input samples per output sample with a windowed sinc.
/// `ratio > 1` shortens and raises pitch; it is band-limited, so it also does
/// plain sample-rate conversion.
pub fn resample(x: &[f32], ratio: f64) -> Vec<f32> {
    if (ratio - 1.0).abs() < 1e-9 {
        return x.to_vec();
    }
    const ZEROS: f64 = 16.0;
    let cutoff = (1.0 / ratio).min(1.0);
    let reach = ZEROS / cutoff;
    (0..(x.len() as f64 / ratio).ceil() as usize)
        .map(|i| {
            let pos = i as f64 * ratio;
            let from = (pos - reach).ceil().max(0.0) as usize;
            let to = ((pos + reach).floor() as usize).min(x.len().saturating_sub(1));
            let mut acc = 0.0;
            for (j, v) in x.iter().enumerate().take(to + 1).skip(from) {
                let d = j as f64 - pos;
                let t = d * cutoff * std::f64::consts::PI;
                let sinc = if t.abs() < 1e-9 { 1.0 } else { t.sin() / t };
                let w = 0.5 + 0.5 * (std::f64::consts::PI * d / reach).cos();
                acc += *v as f64 * sinc * w;
            }
            (acc * cutoff) as f32
        })
        .collect()
}

/// Squared Euclidean distance. Eight independent sums let the compiler vectorize
/// it, which a single running sum forbids.
pub fn squared(a: &[f32], b: &[f32]) -> f32 {
    let mut lanes = [0.0_f32; 8];
    let n = a.len().min(b.len());
    let ((xs, x_rest), (ys, y_rest)) = (a[..n].as_chunks::<8>(), b[..n].as_chunks::<8>());
    let rest = x_rest.iter().zip(y_rest);
    let tail: f32 = rest.map(|(x, y)| (x - y) * (x - y)).sum();
    for (x, y) in xs.iter().zip(ys) {
        for i in 0..8 {
            lanes[i] += (x[i] - y[i]) * (x[i] - y[i]);
        }
    }
    lanes.iter().sum::<f32>() + tail
}

/// From the first sample within 40 dB of the peak to the last within 60 dB.
pub fn sounding(x: &[f32]) -> std::ops::Range<usize> {
    let p = peak(x);
    let start = x.iter().position(|v| v.abs() > p * 0.01).unwrap_or(0);
    let end = x.iter().rposition(|v| v.abs() > p * 0.001);
    start..end.map_or(x.len(), |i| i + 1)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sine(hz: f32, n: usize) -> Vec<f32> {
        (0..n)
            .map(|i| (std::f32::consts::TAU * hz * i as f32 / SR).sin())
            .collect()
    }

    fn peak_hz(x: &[f32]) -> f32 {
        let frame = &power_frames(x, 4096, 4096, 4096)[2];
        let k = (0..frame.len())
            .max_by(|&a, &b| frame[a].total_cmp(&frame[b]))
            .unwrap();
        k as f32 * SR / 4096.0
    }

    #[test]
    fn full_scale_sine_reads_zero_dbfs() {
        let x = sine(93.0 * SR / 4096.0, 16384);
        let max = power_frames(&x, 4096, 4096, 4096)[2]
            .iter()
            .fold(0.0_f32, |m, v| m.max(*v));
        assert!((10.0 * max.log10()).abs() < 0.1, "{max}");
    }

    #[test]
    fn resample_ratio_shifts_pitch_and_keeps_level() {
        let up = resample(&sine(1000.0, 44_100), 1.5);
        assert!((peak_hz(&up) - 1500.0).abs() < 12.0, "{}", peak_hz(&up));
        assert!((peak(&up[2000..20_000]) - 1.0).abs() < 0.01);
    }

    #[test]
    fn downsampling_rejects_content_above_the_new_nyquist() {
        let y = resample(&sine(15_000.0, 44_100), 44_100.0 / 16_000.0);
        assert!(peak(&y[500..y.len() - 500]) < 0.01);
    }

    #[test]
    fn perceptual_scales_match_published_anchor_points() {
        assert!((mel(1000.0) - 1000.0).abs() < 1.0);
        assert!((bark(1000.0) - 8.5).abs() < 0.1);
    }
}
