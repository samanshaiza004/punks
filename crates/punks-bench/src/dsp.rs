//! Signal processing only the benchmark needs. What candidates share with the
//! product comes from Linda.

use realfft::RealFftPlanner;

pub use linda::dsp::*;

/// Orthonormal DCT-II, coefficients `1..=n` (the 0th is just level).
pub fn dct(x: &[f32], n: usize) -> Vec<f32> {
    let len = x.len() as f32;
    (1..=n)
        .map(|k| {
            let sum: f32 = x
                .iter()
                .enumerate()
                .map(|(i, v)| v * (std::f32::consts::PI * k as f32 * (i as f32 + 0.5) / len).cos())
                .sum();
            sum * (2.0 / len).sqrt()
        })
        .collect()
}

/// Largest normalized cross-correlation of two signals over all lags up to
/// `max_lag` samples either way. 1 means the same waveform, whatever its level.
pub fn best_correlation(a: &[f32], b: &[f32], max_lag: usize) -> f32 {
    let energy = |x: &[f32]| x.iter().map(|v| (*v as f64).powi(2)).sum::<f64>();
    let scale = (energy(a) * energy(b)).sqrt();
    if scale <= 0.0 {
        return 0.0;
    }
    let n = (a.len().max(b.len()) + max_lag).next_power_of_two() * 2;
    let mut planner = RealFftPlanner::<f32>::new();
    let (fwd, inv) = (planner.plan_fft_forward(n), planner.plan_fft_inverse(n));
    let spectrum = |x: &[f32]| {
        let mut input = fwd.make_input_vec();
        input[..x.len()].copy_from_slice(x);
        let mut out = fwd.make_output_vec();
        fwd.process(&mut input, &mut out).expect("sizes match");
        out
    };
    let mut cross = spectrum(a);
    for (x, y) in cross.iter_mut().zip(spectrum(b)) {
        *x *= y.conj();
    }
    // Rounding can leave a residue here, and the inverse insists on none.
    cross[0].im = 0.0;
    cross[n / 2].im = 0.0;
    let mut lags = inv.make_output_vec();
    inv.process(&mut cross, &mut lags).expect("sizes match");
    let best = lags[..=max_lag]
        .iter()
        .chain(&lags[n - max_lag..])
        .fold(0.0_f32, |m, v| m.max(*v));
    (best as f64 / n as f64 / scale) as f32
}

/// Multiply a signal's spectrogram by `mask(frame, bin, power)`. Hann analysis
/// and synthesis windows at 75% overlap, so a mask of 1 returns the input.
pub fn remask(x: &[f32], mut mask: impl FnMut(usize, usize) -> f32) -> Vec<f32> {
    let (win, hop) = (MASK_WIN, MASK_HOP);
    let mut planner = RealFftPlanner::<f32>::new();
    let (fwd, inv) = (planner.plan_fft_forward(win), planner.plan_fft_inverse(win));
    let window: Vec<f32> = (0..win)
        .map(|i| 0.5 - 0.5 * (std::f32::consts::TAU * i as f32 / win as f32).cos())
        .collect();
    let mut out = vec![0.0; x.len() + 2 * win];
    let (mut time, mut freq) = (fwd.make_input_vec(), fwd.make_output_vec());
    for t in 0..mask_frames(x.len()) {
        // Frame 0 starts a window early, so every sample is covered four times.
        let at = t * hop;
        for (i, v) in time.iter_mut().enumerate() {
            let source = (at + i).checked_sub(win).and_then(|s| x.get(s));
            *v = source.copied().unwrap_or(0.0) * window[i];
        }
        fwd.process(&mut time, &mut freq).expect("sizes match");
        for (k, c) in freq.iter_mut().enumerate() {
            *c *= mask(t, k);
        }
        freq[0].im = 0.0;
        freq[win / 2].im = 0.0;
        inv.process(&mut freq, &mut time).expect("sizes match");
        for (i, v) in time.iter().enumerate() {
            if let Some(o) = out.get_mut(at + i) {
                // Squared Hann windows at 75% overlap sum to 1.5.
                *o += v * window[i] / (1.5 * win as f32);
            }
        }
    }
    out[win..win + x.len()].to_vec()
}

pub const MASK_WIN: usize = 2048;
pub const MASK_HOP: usize = 512;

pub fn mask_frames(len: usize) -> usize {
    (len + MASK_WIN).div_ceil(MASK_HOP)
}

/// Power spectrogram on the same frames [`remask`] visits, which are centered
/// half a window before `t * MASK_HOP`.
pub fn mask_power(x: &[f32]) -> Vec<Vec<f32>> {
    let mut shifted = vec![0.0; MASK_WIN / 2];
    shifted.extend_from_slice(x);
    let mut frames = power_frames(&shifted, MASK_WIN, MASK_HOP, MASK_WIN);
    frames.resize(mask_frames(x.len()), vec![0.0; MASK_WIN / 2 + 1]);
    frames
}

/// Small deterministic generator so every run is reproducible.
pub struct Rng(u64);

impl Rng {
    pub fn new(seed: u64) -> Self {
        Rng(seed ^ 0x9e37_79b9_7f4a_7c15)
    }
    pub fn next(&mut self) -> u64 {
        // SplitMix64.
        self.0 = self.0.wrapping_add(0x9e37_79b9_7f4a_7c15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        z ^ (z >> 31)
    }
    pub fn below(&mut self, n: usize) -> usize {
        (self.next() % n as u64) as usize
    }
    /// Uniform in `[lo, hi)`.
    pub fn range(&mut self, lo: f32, hi: f32) -> f32 {
        lo + (hi - lo) * (0.5 + 0.5 * self.noise())
    }
    pub fn shuffle<T>(&mut self, v: &mut [T]) {
        for i in (1..v.len()).rev() {
            v.swap(i, self.below(i + 1));
        }
    }
    /// Uniform in `[-1, 1)`.
    pub fn noise(&mut self) -> f32 {
        ((self.next() >> 40) as f32 / (1u64 << 23) as f32) - 1.0
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sine(hz: f32, n: usize) -> Vec<f32> {
        (0..n)
            .map(|i| (std::f32::consts::TAU * hz * i as f32 / SR).sin())
            .collect()
    }

    #[test]
    fn correlation_finds_a_shifted_quieter_copy_and_rejects_a_stranger() {
        let noise = |seed: u64| -> Vec<f32> {
            let mut rng = Rng::new(seed);
            (0..5000).map(|_| rng.noise()).collect()
        };
        let a = noise(1);
        let mut late = vec![0.0; 70];
        late.extend(a.iter().map(|v| v * 0.1));
        assert!(best_correlation(&a, &late, 100) > 0.999);
        assert!(best_correlation(&late, &a, 100) > 0.999);
        assert!(best_correlation(&a, &late, 50) < 0.2);
        assert!(best_correlation(&a, &noise(2), 100) < 0.2);
    }

    #[test]
    fn an_open_mask_returns_the_signal_and_frames_line_up() {
        let x = sine(440.0, 10_000);
        let y = remask(&x, |_, _| 1.0);
        assert_eq!(y.len(), x.len());
        assert!(squared(&x, &y) < 1e-6 * x.len() as f32);

        // An impulse's energy must appear in the frames that cover it.
        let mut impulse = vec![0.0; 10_000];
        impulse[5000] = 1.0;
        let power = mask_power(&impulse);
        assert_eq!(power.len(), mask_frames(impulse.len()));
        let gone = remask(&impulse, |t, k| f32::from(power[t][k] < 1e-9));
        assert!(peak(&gone) < 1e-3, "{}", peak(&gone));
    }
}
