//! What a one-shot measures like, for placing it among others: how it starts and
//! fades, and where its power lies across frequency. Each has a definition that
//! can be checked against a made sound, and no other property is offered.

use punks_audio::DecodedAudio;
use punks_library::Shape;
use realfft::RealFftPlanner;

/// Levels in [`Shape::levels`]: enough to recognize a drum by, at icon size.
pub const LEVELS: usize = 8;

/// `None` for silence. The envelope is the largest sample in each quarter of a
/// millisecond, and both durations are measured between levels relative to its
/// top, so they do not depend on how loud the sound is.
pub fn measure(audio: &DecodedAudio) -> Option<Shape> {
    let channels = audio.channels.max(1) as usize;
    let block = (audio.sample_rate as usize / 4000).max(1);
    let block_ms = block as f64 * 1000.0 / audio.sample_rate.max(1) as f64;
    let envelope: Vec<f32> = audio
        .interleaved
        .chunks(block * channels)
        .map(|b| b.iter().fold(0.0, |top, v| v.abs().max(top)))
        .collect();
    let top = envelope.iter().copied().fold(0.0, f32::max);
    if top <= 1e-4 {
        return None;
    }
    // 20 dB below the top is about where a sound stops being heard as itself.
    let start = envelope.iter().position(|v| *v >= 0.1 * top)?;
    let full = envelope.iter().position(|v| *v >= 0.9 * top)?;
    let end = envelope.iter().rposition(|v| *v >= 0.1 * top)?;
    let sounding = &envelope[start..=end];
    let levels = (0..LEVELS).map(|i| {
        let from = i * sounding.len() / LEVELS;
        let to = ((i + 1) * sounding.len() / LEVELS).max(from + 1);
        let part = &sounding[from..to.min(sounding.len())];
        (part.iter().copied().fold(0.0, f32::max) / top * 255.0) as u8
    });
    let frames = start * block..((end + 1) * block).min(audio.interleaved.len() / channels);
    let part = &audio.interleaved[frames.start * channels..frames.end * channels];
    let power = part.iter().map(|v| (*v as f64).powi(2)).sum::<f64>() / part.len() as f64;
    let Spectrum {
        brightness_hz,
        low,
        noise,
    } = spectrum(audio, channels, frames);
    Some(Shape {
        brightness_hz,
        low,
        attack_ms: ((full - start).max(1)) as f64 * block_ms,
        tail_ms: ((end - full).max(1)) as f64 * block_ms,
        peak_db: 20.0 * (top as f64).log10(),
        level_db: 10.0 * power.log10(),
        noise,
        hits: hits(sounding, (HIT_MS / block_ms).round() as usize, top),
        levels: levels.collect(),
    })
}

/// Power below this counts as low: a kick's body and a bass's fundamental.
const LOW_HZ: f64 = 200.0;
/// Below hearing, and where an offset would show.
const LOWEST_HZ: f64 = 20.0;

/// Longer than half a wave of the lowest tones, so that no wave counts as a hit.
const HIT_MS: f64 = 25.0;

/// How many times a sound starts: that its level, over [`HIT_MS`], is within 14 dB of
/// its top and has risen by 10 dB from the least since the last start.
fn hits(envelope: &[f32], block: usize, top: f32) -> u32 {
    let (mut hits, mut least) = (0, 0.0f32);
    for part in envelope.chunks(block.max(1)) {
        let level = part.iter().copied().fold(0.0, f32::max);
        if level >= 0.2 * top && level >= 3.16 * least {
            hits += 1;
            least = level;
        }
        least = least.min(level);
    }
    hits.max(1)
}

#[derive(Default)]
struct Spectrum {
    brightness_hz: f64,
    low: f64,
    noise: f64,
}

/// What the flatness of white noise comes to in one look at it: e to the minus
/// Euler's constant.
const FLAT: f64 = 0.561;

/// The power-weighted mean frequency of those frames, the share of their power below
/// [`LOW_HZ`], and how flat it is: the geometric mean of the power over the plain one,
/// in each octave by itself, so that dull noise is noise too. Octaves and frames
/// count by their power. The channels' powers are added, so that opposite
/// channels do not cancel.
fn spectrum(audio: &DecodedAudio, channels: usize, frames: std::ops::Range<usize>) -> Spectrum {
    let rate = audio.sample_rate as f64;
    // About 45 ms, whatever the rate.
    let size = ((rate / 22.0) as usize).next_power_of_two();
    let fft = RealFftPlanner::<f32>::new().plan_fft_forward(size);
    let (mut input, mut bins) = (fft.make_input_vec(), fft.make_output_vec());
    let (mut sum, mut weighted, mut low, mut flat) = (0.0, 0.0, 0.0, 0.0);
    // Bins of an octave: up to 8, 16, 32 and so on.
    let octaves = (3..usize::BITS).map(|n| (if n == 3 { 1 } else { 1 << (n - 1) }, 1 << n));
    let octaves: Vec<(usize, usize)> = octaves.take_while(|o| o.1 <= size / 2).collect();
    // Starting half a window early gives an attack at the start its full weight.
    let mut at = frames.start as isize - size as isize / 2;
    while at < frames.end as isize {
        for channel in 0..channels {
            for (i, v) in input.iter_mut().enumerate() {
                let frame = at + i as isize;
                let turn = std::f32::consts::TAU * i as f32 / size as f32;
                *v = if frame >= frames.start as isize && frame < frames.end as isize {
                    let sample = audio.interleaved[frame as usize * channels + channel];
                    sample * (0.5 - 0.5 * turn.cos())
                } else {
                    0.0
                };
            }
            if fft.process(&mut input, &mut bins).is_err() {
                return Spectrum::default();
            }
            for (k, bin) in bins.iter().enumerate() {
                let hz = k as f64 * rate / size as f64;
                if hz >= LOWEST_HZ {
                    let power = bin.norm_sqr() as f64;
                    sum += power;
                    weighted += power * hz;
                    low += if hz < LOW_HZ { power } else { 0.0 };
                }
            }
            for &(from, to) in &octaves {
                let powers = bins[from..to].iter().map(|bin| bin.norm_sqr() as f64);
                let count = (to - from) as f64;
                let total: f64 = powers.clone().sum();
                if total > 0.0 {
                    let logs: f64 = powers.map(|p| (p / total).max(1e-12).ln()).sum();
                    flat += total * ((logs / count).exp() * count).min(1.0);
                }
            }
        }
        at += size as isize / 2;
    }
    if sum <= 0.0 {
        return Spectrum::default();
    }
    Spectrum {
        brightness_hz: weighted / sum,
        low: low / sum,
        noise: (flat / sum / FLAT).clamp(0.0, 1.0),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tones(rate: u32, channels: u16, tones: &[(f64, f32)]) -> Shape {
        let samples = (0..rate / 2).flat_map(|i| {
            let t = i as f64 / rate as f64;
            let v: f32 = tones
                .iter()
                .map(|(hz, gain)| (std::f64::consts::TAU * hz * t).sin() as f32 * gain)
                .sum();
            // Opposite channels.
            (0..channels).map(move |c| if c == 0 { v } else { -v })
        });
        measure(&DecodedAudio {
            interleaved: samples.collect(),
            channels,
            sample_rate: rate,
            metadata: Default::default(),
            source_duration: std::time::Duration::from_millis(500),
            truncated: false,
            window_start: Default::default(),
        })
        .unwrap()
    }

    #[test]
    fn brightness_is_where_the_power_is() {
        for (rate, channels) in [(44_100, 1), (48_000, 2), (96_000, 1)] {
            for gain in [0.9, 0.01] {
                let one = tones(rate, channels, &[(1_000.0, gain)]);
                assert!((one.brightness_hz - 1_000.0).abs() < 25.0, "{one:?}");
                assert!(one.low < 0.01, "{one:?}");
                // Two equal powers balance halfway, one of them low.
                let two = tones(
                    rate,
                    channels,
                    &[(100.0, gain / 2.0), (4_000.0, gain / 2.0)],
                );
                assert!((two.brightness_hz - 2_050.0).abs() < 60.0, "{two:?}");
                assert!((two.low - 0.5).abs() < 0.02, "{two:?}");
            }
        }
        // Twice the amplitude is four times the power.
        let mostly_low = tones(44_100, 1, &[(60.0, 0.4), (5_000.0, 0.2)]);
        assert!((mostly_low.low - 0.8).abs() < 0.02, "{mostly_low:?}");
    }

    #[test]
    fn white_noise_is_centred_in_the_band() {
        let mut state = 1_u32;
        let interleaved = (0..44_100)
            .map(|_| {
                state = state.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
                state as f32 / u32::MAX as f32 - 0.5
            })
            .collect();
        let noise = measure(&DecodedAudio {
            interleaved,
            ..sound(1.0, 1.0, 1.0)
        });
        let noise = noise.unwrap();
        let hz = noise.brightness_hz;
        assert!((hz - 11_025.0).abs() < 300.0, "{hz}");
        assert!(noise.noise > 0.9, "{noise:?}");
        // Evenly spread from -0.5 to 0.5.
        assert!((noise.level_db + 10.8).abs() < 0.2, "{noise:?}");
        assert!((noise.peak_db + 6.02).abs() < 0.1, "{noise:?}");
        assert_eq!(noise.hits, 1);
    }

    #[test]
    fn a_tone_is_no_noise_however_low_it_is() {
        for tones_in in [
            &[(55.0, 0.5)][..],
            &[(1_000.0, 0.5)],
            &[(110.0, 0.3), (330.0, 0.2), (2_500.0, 0.1)],
        ] {
            let tone = tones(44_100, 1, tones_in);
            assert!(tone.noise < 0.15, "{tone:?}");
            assert_eq!(tone.hits, 1, "{tone:?}");
        }
        // A sine of half of full scale: 6 dB down, and 3 more for its mean power. What
        // is over full scale says so.
        let half = tones(48_000, 2, &[(1_000.0, 0.5)]);
        assert!((half.peak_db + 6.02).abs() < 0.05, "{half:?}");
        assert!((half.level_db + 9.03).abs() < 0.1, "{half:?}");
        assert!((tones(48_000, 1, &[(1_000.0, 2.0)]).peak_db - 6.02).abs() < 0.05);
    }

    #[test]
    fn a_loop_has_as_many_hits_as_it_starts() {
        for (count, gap) in [(1, 400.0), (4, 125.0), (8, 100.0)] {
            let one = sound(1.0, 40.0, 0.8);
            let frames = (gap * 44.1) as usize;
            let mut interleaved = Vec::new();
            for hit in 0..count {
                let gain = if hit % 2 == 0 { 1.0 } else { 0.5 };
                interleaved.extend(one.interleaved[..frames].iter().map(|v| v * gain));
            }
            let s = measure(&DecodedAudio { interleaved, ..one }).unwrap();
            assert_eq!(s.hits, count, "{s:?}");
        }
    }

    fn sound(attack: f64, tail: f64, gain: f32) -> DecodedAudio {
        // Rises in a line, then falls by 20 dB over `tail` ms.
        let rate = 44_100;
        let samples = (0..rate).map(|i| {
            let ms = i as f64 * 1000.0 / rate as f64;
            let level = match ms < attack {
                true => ms / attack,
                false => 10f64.powf(-(ms - attack) / tail),
            };
            let sign = if i % 2 == 0 { 1.0 } else { -1.0 };
            level as f32 * gain * sign
        });
        DecodedAudio {
            interleaved: samples.collect(),
            channels: 1,
            sample_rate: rate,
            metadata: Default::default(),
            source_duration: std::time::Duration::from_secs(1),
            truncated: false,
            window_start: Default::default(),
        }
    }

    #[test]
    fn measures_the_rise_and_the_fall_at_any_level() {
        for gain in [1.0, 0.02] {
            let s = measure(&sound(50.0, 200.0, gain)).unwrap();
            // From 10% to 90% of the rise, and from 90% down to 10%.
            assert!((s.attack_ms - 40.0).abs() < 1.0, "{s:?}");
            assert!((s.tail_ms - 205.0).abs() < 2.0, "{s:?}");
            assert_eq!(s.levels.len(), LEVELS);
            assert!(s.levels[1] > s.levels[7], "{s:?}");
        }
        let click = measure(&sound(0.1, 20.0, 1.0)).unwrap();
        assert!(click.attack_ms < 1.0, "{click:?}");
        assert!(measure(&sound(1.0, 1.0, 0.0)).is_none());
    }
}
