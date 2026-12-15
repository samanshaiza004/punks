use std::sync::Arc;

use realfft::num_complex::Complex;
use realfft::{RealFftPlanner, RealToComplex};

use crate::{AudioView, Error, FrameRegion, Outcome, Reason};

/// Long, because band energies need fine frequency steps and no timing. Squared
/// Hann windows a quarter apart add up to a constant, so with windows hanging
/// over both ends of a stretch every sample counts exactly as much as any other.
/// Half-overlapping windows inside the stretch would underrate its edges, and
/// regions cut at bar lines have a kick there.
const WINDOW: usize = 16_384;
const HOP: usize = WINDOW / 4;

/// Level, dynamics, stereo and frequency balance of a stretch of audio, fed in
/// pieces of any size. Memory use does not depend on the length.
///
/// How the audio is cut into pieces changes nothing beyond the last digits of a
/// double, because sums are formed in another order.
pub struct LevelMeter {
    levels: Levels,
    window: Vec<f32>,
    plan: Arc<dyn RealToComplex<f32>>,
    /// Per channel: samples some window has yet to cover, after the silence that
    /// the first windows begin in.
    pending: Vec<Vec<f32>>,
    input: Vec<f32>,
    output: Vec<Complex<f32>>,
    scratch: Vec<Complex<f32>>,
    /// First and one-past-last spectrum bin of each band.
    bins: Vec<(usize, usize)>,
}

/// What a [`LevelMeter`] heard. Levels of separate stretches can be
/// [merged](Levels::merge), so a host may measure a song once in short regions
/// and then ask about any combination of them.
///
/// Every value follows from the samples by definition. Energy is averaged over
/// channels, so a sound that is out of phase between left and right counts in
/// full, unlike in a mono mix.
#[derive(Clone, Debug, PartialEq)]
pub struct Levels {
    sample_rate: u32,
    channels: usize,
    edges: Vec<f32>,
    frames: u64,
    peak: f32,
    /// Sum over frames of the channels' mean square.
    energy: f64,
    /// Sum over frames of ((left - right) / 2) squared.
    side: f64,
    /// The part of `energy` in each band.
    bands: Vec<f64>,
}

impl LevelMeter {
    /// A meter for audio of this rate and channel count. `band_edges` are in Hz
    /// and rising: each neighbouring pair is a band that includes its lower edge
    /// and excludes its upper one. Pass none to skip frequency analysis.
    pub fn new(sample_rate: u32, channels: u16, band_edges: &[f32]) -> Result<Self, Error> {
        // Checks the rate and channel count the same way audio is checked.
        AudioView::interleaved(&[], channels, sample_rate)?;
        let rising = band_edges.windows(2).all(|w| w[0] < w[1]);
        let in_range = band_edges
            .iter()
            .all(|e| (0.0..=sample_rate as f32 / 2.0).contains(e));
        if !rising || !in_range || band_edges.len() == 1 {
            return Err(Error::InvalidAudio(
                "band edges must rise and stay within half the sample rate",
            ));
        }
        let plan = RealFftPlanner::<f32>::new().plan_fft_forward(WINDOW);
        // The first bin at or above a frequency.
        let bin = |hz: f32| (hz as f64 * WINDOW as f64 / sample_rate as f64).ceil() as usize;
        Ok(LevelMeter {
            levels: Levels {
                sample_rate,
                channels: channels as usize,
                edges: band_edges.to_vec(),
                frames: 0,
                peak: 0.0,
                energy: 0.0,
                side: 0.0,
                bands: vec![0.0; band_edges.len().saturating_sub(1)],
            },
            window: crate::dsp::hann(WINDOW),
            pending: vec![vec![0.0; WINDOW - HOP]; channels as usize],
            input: plan.make_input_vec(),
            output: plan.make_output_vec(),
            scratch: plan.make_scratch_vec(),
            bins: band_edges
                .windows(2)
                .map(|w| (bin(w[0]), bin(w[1]).min(WINDOW / 2 + 1)))
                .collect(),
            plan,
        })
    }

    /// Add the next piece of audio.
    pub fn push(&mut self, audio: &AudioView) -> Result<(), Error> {
        let levels = &mut self.levels;
        if audio.sample_rate() != levels.sample_rate || audio.channels() != levels.channels {
            return Err(Error::LevelsMismatch);
        }
        levels.frames += audio.frames() as u64;
        levels.peak = levels.peak.max(audio.peak());
        let square = |v: f32| v as f64 * v as f64;
        for c in 0..levels.channels {
            let sum: f64 = audio.channel(c).map(square).sum();
            levels.energy += sum / levels.channels as f64;
        }
        if levels.channels == 2 {
            let both = audio.channel(0).zip(audio.channel(1));
            let sides = both.map(|(l, r)| ((l as f64 - r as f64) / 2.0).powi(2));
            levels.side += sides.sum::<f64>();
        }
        if !self.bins.is_empty() {
            for (c, pending) in self.pending.iter_mut().enumerate() {
                pending.extend(audio.channel(c));
            }
            let held = self.pending[0].len();
            if held >= WINDOW {
                self.analyze((held - WINDOW) / HOP + 1);
            }
        }
        Ok(())
    }

    /// Transform the next `count` windows and drop what they have finished with.
    fn analyze(&mut self, count: usize) {
        // Parseval: the squares of a transform's bins, of both signs, add up to
        // WINDOW times the windowed energy. Each sample is weighted by four
        // squared windows, which add up to the same wherever it lies.
        let weight: f64 = self.window.iter().map(|w| (*w as f64).powi(2)).sum();
        let weight = weight / HOP as f64;
        let scale = 1.0 / (WINDOW as f64 * weight * self.levels.channels as f64);
        for pending in &mut self.pending {
            for n in 0..count {
                let from = &pending[n * HOP..n * HOP + WINDOW];
                for (i, (x, w)) in from.iter().zip(&self.window).enumerate() {
                    self.input[i] = x * w;
                }
                self.plan
                    .process_with_scratch(&mut self.input, &mut self.output, &mut self.scratch)
                    .expect("buffers come from the plan");
                for (band, &(lo, hi)) in self.levels.bands.iter_mut().zip(&self.bins) {
                    let power: f64 = (lo..hi)
                        .map(|k| {
                            // Bins between 0 Hz and Nyquist stand for two.
                            let twins = if k == 0 || k == WINDOW / 2 { 1.0 } else { 2.0 };
                            twins * self.output[k].norm_sqr() as f64
                        })
                        .sum();
                    *band += power * scale;
                }
            }
            pending.drain(..count * HOP);
        }
    }

    /// What was heard since the start or the last call, after which the meter is
    /// empty again. Audio on either side of this point does not mix.
    pub fn take(&mut self) -> Levels {
        if !self.bins.is_empty() && self.levels.frames > 0 {
            // Silence for the last windows to end in.
            let held = self.pending[0].len();
            for pending in &mut self.pending {
                pending.resize(held + WINDOW, 0.0);
            }
            self.analyze(held.div_ceil(HOP));
            for pending in &mut self.pending {
                pending.clear();
                pending.resize(WINDOW - HOP, 0.0);
            }
        }
        let empty = Levels {
            edges: self.levels.edges.clone(),
            bands: vec![0.0; self.levels.bands.len()],
            frames: 0,
            peak: 0.0,
            energy: 0.0,
            side: 0.0,
            ..self.levels
        };
        std::mem::replace(&mut self.levels, empty)
    }
}

fn db(power: f64) -> f64 {
    10.0 * power.log10()
}

impl Levels {
    /// Add what another stretch held, as if both had been measured together.
    pub fn merge(&mut self, other: &Levels) -> Result<(), Error> {
        if self.sample_rate != other.sample_rate
            || self.channels != other.channels
            || self.edges != other.edges
        {
            return Err(Error::LevelsMismatch);
        }
        self.frames += other.frames;
        self.peak = self.peak.max(other.peak);
        self.energy += other.energy;
        self.side += other.side;
        for (a, b) in self.bands.iter_mut().zip(&other.bands) {
            *a += b;
        }
        Ok(())
    }

    /// Frames heard, per channel.
    pub fn frames(&self) -> u64 {
        self.frames
    }

    /// Frames per second.
    pub fn sample_rate(&self) -> u32 {
        self.sample_rate
    }

    /// The edges the meter was made with, in Hz.
    pub fn band_edges(&self) -> &[f32] {
        &self.edges
    }

    /// The same span as a region that starts at 0.
    pub fn coverage(&self) -> FrameRegion {
        FrameRegion {
            start: 0,
            end: self.frames,
        }
    }

    fn unless_silent(&self, value: impl FnOnce() -> f64) -> Outcome<f64> {
        if self.peak > 0.0 {
            Outcome::Measured(value())
        } else {
            Outcome::NotApplicable(Reason::Silent)
        }
    }

    /// Largest sample in any channel, in dBFS. Not a true peak.
    pub fn sample_peak_dbfs(&self) -> Outcome<f64> {
        self.unless_silent(|| db((self.peak as f64).powi(2)))
    }

    /// Root mean square over channels and time, in dBFS. A full-scale sine reads
    /// -3.01, as no 3 dB are added for sines. Not a loudness.
    pub fn rms_dbfs(&self) -> Outcome<f64> {
        self.unless_silent(|| db(self.energy / self.frames as f64))
    }

    /// Sample peak minus RMS, in dB.
    pub fn crest_db(&self) -> Outcome<f64> {
        self.unless_silent(|| db((self.peak as f64).powi(2) * self.frames as f64 / self.energy))
    }

    /// Share of the energy that differs between left and right: 0 for mono, 0.5
    /// for unrelated channels, 1 for exact opposites.
    pub fn side_energy_fraction(&self) -> Outcome<f64> {
        if self.channels != 2 {
            return Outcome::NotApplicable(Reason::NotStereo);
        }
        // Mid and side energy add up to the channels' mean.
        self.unless_silent(|| self.side / self.energy)
    }

    /// Mean square in each band, over channels and time. 1 is the mean square of a
    /// full-scale square wave. Bands from 0 Hz to half the sample rate add up to
    /// the square of the RMS, save for what lies at exactly half the rate.
    pub fn band_mean_squares(&self) -> Outcome<Vec<f64>> {
        if self.frames == 0 {
            return Outcome::NotApplicable(Reason::Silent);
        }
        let mean = |energy: &f64| energy / self.frames as f64;
        Outcome::Measured(self.bands.iter().map(mean).collect())
    }

    /// Each band's share of the energy in all bands. Energy outside the edges
    /// is not counted, so shares depend on which edges were chosen.
    pub fn band_shares(&self) -> Outcome<Vec<f64>> {
        let total: f64 = self.bands.iter().sum();
        if total > 0.0 {
            Outcome::Measured(self.bands.iter().map(|b| b / total).collect())
        } else {
            Outcome::NotApplicable(Reason::Silent)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const RATE: u32 = 48_000;

    fn sine(hz: f64, level: f64, n: usize) -> Vec<f32> {
        (0..n)
            .map(|i| (level * (std::f64::consts::TAU * hz * i as f64 / RATE as f64).sin()) as f32)
            .collect()
    }

    fn noise(seed: u32, n: usize) -> Vec<f32> {
        let mut s = seed;
        (0..n)
            .map(|_| {
                s = s.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
                (s >> 8) as f32 / 8_388_608.0 - 1.0
            })
            .collect()
    }

    fn levels(channels: &[&[f32]], edges: &[f32]) -> Levels {
        let mut meter = LevelMeter::new(RATE, channels.len() as u16, edges).unwrap();
        meter
            .push(&AudioView::planar(channels, RATE).unwrap())
            .unwrap();
        meter.take()
    }

    fn close(got: Outcome<f64>, want: f64, within: f64) {
        let got = got.value().unwrap();
        assert!((got - want).abs() < within, "{got} is not {want}");
    }

    #[test]
    fn sines_and_square_waves_have_their_textbook_levels() {
        let x = sine(1000.0, 0.5, RATE as usize);
        let l = levels(&[&x], &[]);
        close(l.sample_peak_dbfs(), -6.0206, 0.001);
        close(l.rms_dbfs(), -9.0309, 0.001);
        close(l.crest_db(), 3.0103, 0.001);
        let square: Vec<f32> = (0..1000)
            .map(|i| if i % 2 == 0 { 1.0 } else { -1.0 })
            .collect();
        let l = levels(&[&square], &[]);
        close(l.rms_dbfs(), 0.0, 1e-9);
        close(l.crest_db(), 0.0, 1e-9);
    }

    #[test]
    fn side_energy_places_known_stereo_pairs() {
        let (a, b) = (noise(1, 200_000), noise(2, 200_000));
        let flipped: Vec<f32> = a.iter().map(|v| -v).collect();
        let quiet = vec![0.0; a.len()];
        close(levels(&[&a, &a], &[]).side_energy_fraction(), 0.0, 1e-12);
        close(
            levels(&[&a, &flipped], &[]).side_energy_fraction(),
            1.0,
            1e-12,
        );
        close(
            levels(&[&a, &quiet], &[]).side_energy_fraction(),
            0.5,
            1e-12,
        );
        close(levels(&[&a, &b], &[]).side_energy_fraction(), 0.5, 0.01);
        assert_eq!(
            levels(&[&a], &[]).side_energy_fraction(),
            Outcome::NotApplicable(Reason::NotStereo)
        );
        // Out of phase is silence in a mono mix, and not here.
        let in_phase = levels(&[&a, &a], &[]).rms_dbfs();
        assert_eq!(levels(&[&a, &flipped], &[]).rms_dbfs(), in_phase);
    }

    #[test]
    fn bands_hold_the_energy_that_is_in_them() {
        let edges = [0.0, 100.0, 1000.0, 24_000.0];
        let x: Vec<f32> = sine(400.0, 0.5, RATE as usize)
            .iter()
            .zip(sine(5000.0, 0.25, RATE as usize))
            .map(|(a, b)| a + b)
            .collect();
        let l = levels(&[&x, &x], &edges);
        let bands = l.band_mean_squares().value().unwrap();
        assert!(bands[0] < 1e-4, "{bands:?}");
        assert!((bands[1] - 0.125).abs() < 1e-4, "{bands:?}");
        assert!((bands[2] - 0.03125).abs() < 1e-4, "{bands:?}");
        let shares = l.band_shares().value().unwrap();
        assert!((shares[1] - 0.8).abs() < 1e-3, "{shares:?}");
        // Bands that cover everything add up to the RMS.
        let x = noise(3, 500_000);
        let l = levels(&[&x], &[0.0, 3000.0, 24_000.0]);
        let sum: f64 = l.band_mean_squares().value().unwrap().iter().sum();
        close(l.rms_dbfs(), db(sum), 0.001);
        let shares = l.band_shares().value().unwrap();
        assert!((shares[0] - 0.125).abs() < 0.005, "{shares:?}");
    }

    /// A hit on the first sample of a region counts as much as one in the middle,
    /// and so does a region far shorter than a window.
    #[test]
    fn where_a_sound_lies_does_not_change_its_bands() {
        let edges = [0.0, 1000.0, 23_999.0];
        let hit: Vec<f32> = noise(7, 600).iter().map(|v| v * 0.5).collect();
        let bands = |before: usize, after: usize| {
            let x = [&vec![0.0; before][..], &hit, &vec![0.0; after]].concat();
            let l = levels(&[&x], &edges);
            let energy = l.band_mean_squares().value().unwrap();
            energy
                .iter()
                .map(|b| b * x.len() as f64)
                .collect::<Vec<_>>()
        };
        let middle = bands(50_000, 50_000);
        let all: f64 = hit.iter().map(|v| (*v as f64).powi(2)).sum();
        assert!((middle.iter().sum::<f64>() / all - 1.0).abs() < 2e-3);
        for (before, after) in [(0, 100_000), (100_000, 0), (0, 0), (12_345, 1)] {
            for (a, b) in bands(before, after).iter().zip(&middle) {
                assert!((a / b - 1.0).abs() < 0.01, "{before} {after}: {a} {b}");
            }
        }
    }

    #[test]
    fn pieces_of_any_size_give_the_same_result() {
        let (a, b) = (noise(4, 30_000), noise(5, 30_000));
        let edges = [20.0, 500.0, 9000.0];
        let whole = levels(&[&a, &b], &edges);
        let mut meter = LevelMeter::new(RATE, 2, &edges).unwrap();
        let (mut at, mut size) = (0, 1);
        while at < a.len() {
            let end = (at + size).min(a.len());
            let piece: [&[f32]; 2] = [&a[at..end], &b[at..end]];
            let view = AudioView::planar(&piece, RATE).unwrap();
            meter.push(&view).unwrap();
            (at, size) = (end, size * 3 % 7919 + 1);
        }
        let pieces = meter.take();
        assert_eq!(pieces.frames, whole.frames);
        assert_eq!(pieces.peak, whole.peak);
        for (a, b) in pieces.bands.iter().zip(&whole.bands) {
            assert!((a / b - 1.0).abs() < 1e-12);
        }
        assert!((pieces.energy / whole.energy - 1.0).abs() < 1e-12);
        assert!((pieces.side / whole.side - 1.0).abs() < 1e-12);
        assert_eq!(meter.take().frames(), 0, "taking empties the meter");
    }

    #[test]
    fn merged_regions_add_up_and_different_meters_do_not() {
        let (a, b) = (noise(6, 20_000), sine(200.0, 0.1, 10_000));
        let edges = [0.0, 1000.0, 24_000.0];
        let mut both = levels(&[&a], &edges);
        both.merge(&levels(&[&b], &edges)).unwrap();
        let joined = levels(&[&[&a[..], &b[..]].concat()], &[]);
        assert_eq!(both.sample_peak_dbfs(), joined.sample_peak_dbfs());
        close(both.rms_dbfs(), joined.rms_dbfs().value().unwrap(), 1e-9);
        assert_eq!(both.frames(), 30_000);
        assert_eq!(both.merge(&joined), Err(Error::LevelsMismatch));
    }

    #[test]
    fn missing_answers_say_why_and_bad_input_is_refused() {
        let silent = levels(&[&[0.0; 5000], &[0.0; 5000]], &[20.0, 200.0]);
        let none = Outcome::NotApplicable(Reason::Silent);
        for v in [
            silent.sample_peak_dbfs(),
            silent.rms_dbfs(),
            silent.crest_db(),
            silent.side_energy_fraction(),
        ] {
            assert_eq!(v, none);
        }
        assert_eq!(silent.band_shares(), Outcome::NotApplicable(Reason::Silent));
        let mut empty = LevelMeter::new(RATE, 1, &[20.0, 200.0]).unwrap();
        let none = Outcome::NotApplicable(Reason::Silent);
        assert_eq!(empty.take().band_shares(), none);
        for edges in [
            &[200.0, 20.0][..],
            &[20.0],
            &[0.0, 24_001.0],
            &[f32::NAN, 1.0],
        ] {
            assert!(LevelMeter::new(RATE, 1, edges).is_err(), "{edges:?}");
        }
        let mut meter = LevelMeter::new(RATE, 1, &[]).unwrap();
        let other_rate = AudioView::interleaved(&[0.1], 1, 44_100).unwrap();
        assert_eq!(meter.push(&other_rate), Err(Error::LevelsMismatch));
    }
}
