//! How a one-shot starts and fades, for placing it among others. Two durations
//! a person can check by listening or by looking at the waveform.

use punks_audio::DecodedAudio;
use punks_library::Shape;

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
    Some(Shape {
        attack_ms: ((full - start).max(1)) as f64 * block_ms,
        tail_ms: ((end - full).max(1)) as f64 * block_ms,
        levels: levels.collect(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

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
