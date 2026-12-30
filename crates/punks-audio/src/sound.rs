//! Where in a recording the sound is, and where only silence is left.

/// How far below the loudest sample something still counts as sound.
const FLOOR: f32 = 0.001; // -60 dB
/// A recording that never gets louder than this is silence throughout.
const SILENCE: f32 = 1e-4;

/// The start and end in seconds of what is within 60 dB of the loudest sample in
/// any channel. `None` for silence.
///
/// It is meant to be safe to cut at rather than tight: a gap in the middle, a
/// quiet attack and a decaying tail are all inside, and steady noise louder than
/// the floor keeps the whole recording.
pub fn sounding(interleaved: &[f32], channels: usize, sample_rate: u32) -> Option<(f64, f64)> {
    let top = interleaved.iter().fold(0.0_f32, |top, v| top.max(v.abs()));
    if top <= SILENCE || channels == 0 || sample_rate == 0 {
        return None;
    }
    let heard = |v: &f32| v.abs() > top * FLOOR;
    let first = interleaved.iter().position(heard)? / channels;
    let last = interleaved.iter().rposition(heard)? / channels;
    let seconds = |frame: usize| frame as f64 / sample_rate as f64;
    Some((seconds(first), seconds(last + 1)))
}

#[cfg(test)]
mod tests {
    use super::*;

    const RATE: u32 = 8_000;

    fn made(seconds: f64, level: impl Fn(f64) -> f64) -> Vec<f32> {
        (0..(seconds * RATE as f64) as usize)
            .map(|i| {
                let sign = if i % 2 == 0 { 1.0 } else { -1.0 };
                (level(i as f64 / RATE as f64) * sign) as f32
            })
            .collect()
    }

    fn near(found: Option<(f64, f64)>, start: f64, end: f64) {
        let (a, b) = found.unwrap();
        assert!(
            (a - start).abs() < 0.01 && (b - end).abs() < 0.01,
            "{a} to {b}"
        );
    }

    #[test]
    fn a_hit_ends_where_it_has_fallen_by_sixty_decibels() {
        // 60 dB in 300 ms, then nothing, at any level.
        for gain in [1.0, 0.01] {
            let hit = made(2.0, |t| {
                if t < 0.5 {
                    gain * 10f64.powf(-t / 0.1)
                } else {
                    0.0
                }
            });
            near(sounding(&hit, 1, RATE), 0.0, 0.3);
        }
    }

    #[test]
    fn a_long_reverb_and_a_quiet_tail_are_kept() {
        let reverb = made(4.0, |t| 10f64.powf(-t));
        near(sounding(&reverb, 1, RATE), 0.0, 3.0);
        // A cymbal's wash, 50 dB below its stick.
        let cymbal = made(3.0, |t| {
            if t < 0.01 {
                1.0
            } else if t < 2.5 {
                0.003
            } else {
                0.0
            }
        });
        near(sounding(&cymbal, 1, RATE), 0.0, 2.5);
    }

    #[test]
    fn a_delayed_attack_and_a_gap_are_inside() {
        let late = made(3.0, |t| if t > 1.0 && t < 1.5 { 0.5 } else { 0.0 });
        near(sounding(&late, 1, RATE), 1.0, 1.5);
        let swell = made(2.0, |t| if t < 1.0 { 0.002 + t * t } else { 0.0 });
        near(sounding(&swell, 1, RATE), 0.0, 1.0);
        let twice = made(3.0, |t| {
            if t < 0.1 || (t > 2.0 && t < 2.1) {
                0.5
            } else {
                0.0
            }
        });
        near(sounding(&twice, 1, RATE), 0.0, 2.1);
    }

    #[test]
    fn an_ambience_is_all_sound_and_silence_is_none() {
        // A hit in a room whose noise is 55 dB below it.
        let room = made(2.0, |t| if t < 0.1 { 1.0 } else { 0.0018 });
        near(sounding(&room, 1, RATE), 0.0, 2.0);
        assert_eq!(sounding(&made(1.0, |_| 0.0), 1, RATE), None);
        assert_eq!(sounding(&[], 2, RATE), None);
    }

    #[test]
    fn either_channel_counts_even_when_they_cancel() {
        let mut stereo = vec![0.0; 2 * RATE as usize];
        for frame in stereo.chunks_mut(2).skip(800).take(800) {
            (frame[0], frame[1]) = (0.5, -0.5);
        }
        near(sounding(&stereo, 2, RATE), 0.1, 0.2);
    }
}
