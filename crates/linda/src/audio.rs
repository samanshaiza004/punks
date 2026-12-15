use crate::{dsp, Error};

/// Borrowed PCM, with every sample known to be finite.
#[derive(Clone, Copy, Debug)]
pub struct AudioView<'a> {
    samples: Samples<'a>,
    channels: usize,
    sample_rate: u32,
}

#[derive(Clone, Copy, Debug)]
enum Samples<'a> {
    Interleaved(&'a [f32]),
    Planar(&'a [&'a [f32]]),
}

impl<'a> AudioView<'a> {
    /// `samples` holds whole frames: one value per channel, then the next frame.
    pub fn interleaved(samples: &'a [f32], channels: u16, sample_rate: u32) -> Result<Self, Error> {
        let channels = channels as usize;
        if channels > 0 && !samples.len().is_multiple_of(channels) {
            return Err(Error::InvalidAudio("the last frame is incomplete"));
        }
        Self::checked(Samples::Interleaved(samples), channels, sample_rate)
    }

    /// One slice per channel, all equally long.
    pub fn planar(channels: &'a [&'a [f32]], sample_rate: u32) -> Result<Self, Error> {
        if channels.windows(2).any(|w| w[0].len() != w[1].len()) {
            return Err(Error::InvalidAudio("channels differ in length"));
        }
        Self::checked(Samples::Planar(channels), channels.len(), sample_rate)
    }

    fn checked(samples: Samples<'a>, channels: usize, sample_rate: u32) -> Result<Self, Error> {
        if channels == 0 {
            return Err(Error::InvalidAudio("no channels"));
        }
        if !(1_000..=1_000_000).contains(&sample_rate) {
            return Err(Error::InvalidAudio("sample rate out of range"));
        }
        let finite = |x: &[f32]| x.iter().all(|v| v.is_finite());
        let valid = match samples {
            Samples::Interleaved(x) => finite(x),
            Samples::Planar(all) => all.iter().all(|x| finite(x)),
        };
        if !valid {
            return Err(Error::InvalidAudio("a sample is not a finite number"));
        }
        Ok(AudioView {
            samples,
            channels,
            sample_rate,
        })
    }

    /// Samples per channel.
    pub fn frames(&self) -> usize {
        match self.samples {
            Samples::Interleaved(x) => x.len() / self.channels,
            Samples::Planar(all) => all[0].len(),
        }
    }

    /// Number of channels.
    pub fn channels(&self) -> usize {
        self.channels
    }

    /// Frames per second.
    pub fn sample_rate(&self) -> u32 {
        self.sample_rate
    }

    /// One channel's samples, in order.
    pub(crate) fn channel(&self, c: usize) -> impl Iterator<Item = f32> + 'a {
        let (x, first, step) = match self.samples {
            Samples::Interleaved(x) => (x, c, self.channels),
            Samples::Planar(all) => (all[c], 0, 1),
        };
        x.iter().skip(first).step_by(step).copied()
    }

    /// Largest sample in any channel.
    pub(crate) fn peak(&self) -> f32 {
        match self.samples {
            Samples::Interleaved(x) => dsp::peak(x),
            Samples::Planar(all) => all.iter().map(|x| dsp::peak(x)).fold(0.0, f32::max),
        }
    }

    /// The channels' average, at the source rate.
    pub(crate) fn mono(&self) -> Vec<f32> {
        let mut sum: Vec<f32> = self.channel(0).collect();
        for c in 1..self.channels {
            for (s, v) in sum.iter_mut().zip(self.channel(c)) {
                *s += v;
            }
        }
        sum.iter_mut().for_each(|v| *v /= self.channels as f32);
        sum
    }
}

/// Frames `start` up to but not including `end`, counted from the start of the
/// audio that was passed in.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct FrameRegion {
    /// First frame.
    pub start: u64,
    /// One past the last frame.
    pub end: u64,
}

impl FrameRegion {
    /// Length in milliseconds.
    pub fn milliseconds(&self, sample_rate: u32) -> f64 {
        (self.end - self.start) as f64 * 1000.0 / sample_rate as f64
    }
}

/// A measurement, or the reason there is none. Never a stand-in zero.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Outcome<T> {
    /// Follows from the samples by definition.
    Measured(T),
    /// The question makes no sense for this sound.
    NotApplicable(Reason),
}

impl<T> Outcome<T> {
    /// The value, if there is one.
    pub fn value(self) -> Option<T> {
        match self {
            Outcome::Measured(v) => Some(v),
            Outcome::NotApplicable(_) => None,
        }
    }
}

/// Why a question has no answer for a sound.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[non_exhaustive]
pub enum Reason {
    /// Nothing louder than -80 dBFS after mixing to mono.
    Silent,
    /// The sounding part is longer than the profile was made for.
    TooLong,
    /// The question is about two channels, and there are not two.
    NotStereo,
}

impl std::fmt::Display for Reason {
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        f.write_str(match self {
            Reason::Silent => "silent",
            Reason::TooLong => "too_long",
            Reason::NotStereo => "not_stereo",
        })
    }
}

/// What [`measure`] found. All of it follows from the samples by definition;
/// descriptors that need a detector are not here until they have evidence.
#[derive(Clone, Copy, Debug, PartialEq)]
#[non_exhaustive]
pub struct Measurements {
    /// Frames examined: all that were passed in.
    pub coverage: FrameRegion,
    /// Rate that the frame numbers refer to.
    pub sample_rate: u32,
    /// Largest sample in any channel, in dBFS. Not a true peak.
    pub sample_peak_dbfs: Outcome<f64>,
    /// From the first frame within 40 dB of the peak to the last within 60 dB,
    /// in the mono mix.
    pub active: Outcome<FrameRegion>,
}

/// Measure a sound.
pub fn measure(audio: &AudioView) -> Measurements {
    let mono = audio.mono();
    let peak = audio.peak() as f64;
    let silent = Outcome::NotApplicable(Reason::Silent);
    Measurements {
        coverage: FrameRegion {
            start: 0,
            end: audio.frames() as u64,
        },
        sample_rate: audio.sample_rate,
        sample_peak_dbfs: if peak > 0.0 {
            Outcome::Measured(20.0 * peak.log10())
        } else {
            silent
        },
        active: match active(&mono) {
            Some(r) => Outcome::Measured(FrameRegion {
                start: r.start as u64,
                end: r.end as u64,
            }),
            None => Outcome::NotApplicable(Reason::Silent),
        },
    }
}

/// Peaks at or below this count as silence.
const SILENCE: f32 = 1e-4;

pub(crate) fn active(mono: &[f32]) -> Option<std::ops::Range<usize>> {
    (dsp::peak(mono) > SILENCE).then(|| dsp::sounding(mono))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn malformed_audio_is_refused() {
        let bad = |s: &[f32], ch, rate| AudioView::interleaved(s, ch, rate).is_err();
        assert!(bad(&[0.0; 4], 0, 48_000));
        assert!(bad(&[0.0; 5], 2, 48_000));
        assert!(bad(&[0.0; 4], 2, 0));
        assert!(bad(&[f32::NAN; 4], 2, 48_000));
        assert!(AudioView::interleaved(&[], 1, 48_000).is_ok());
    }

    #[test]
    fn planar_and_interleaved_audio_are_the_same_audio() {
        let (l, r) = ([0.1, -0.9, 0.3], [0.2, 0.4, -0.5]);
        let channels: [&[f32]; 2] = [&l, &r];
        let planar = AudioView::planar(&channels, 48_000).unwrap();
        let mixed = [0.1, 0.2, -0.9, 0.4, 0.3, -0.5];
        let interleaved = AudioView::interleaved(&mixed, 2, 48_000).unwrap();
        assert_eq!(measure(&planar), measure(&interleaved));
        assert_eq!(planar.mono(), interleaved.mono());
        assert_eq!((planar.frames(), planar.channels()), (3, 2));
        assert!(AudioView::planar(&[&l, &r[..2]], 48_000).is_err());
        assert!(AudioView::planar(&[], 48_000).is_err());
    }

    #[test]
    fn the_active_region_is_half_open_and_in_source_frames() {
        // Stereo: 100 silent frames, 50 loud ones, 25 silent ones.
        let mut x = vec![0.0; 2 * 175];
        x[200..300].fill(0.5);
        let m = measure(&AudioView::interleaved(&x, 2, 48_000).unwrap());
        let active = m.active.value().unwrap();
        assert_eq!((active.start, active.end), (100, 150));
        assert_eq!(m.coverage.end, 175);
        assert!((m.sample_peak_dbfs.value().unwrap() + 6.02).abs() < 0.01);
        assert!((active.milliseconds(48_000) - 50.0 / 48.0).abs() < 1e-9);
    }

    #[test]
    fn silence_is_not_zero() {
        for x in [vec![], vec![0.0; 64]] {
            let m = measure(&AudioView::interleaved(&x, 1, 48_000).unwrap());
            assert_eq!(m.active, Outcome::NotApplicable(Reason::Silent));
            assert_eq!(m.sample_peak_dbfs, Outcome::NotApplicable(Reason::Silent));
        }
    }
}
