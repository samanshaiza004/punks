//! The same audio has to mean the same thing everywhere: a library indexed on
//! one computer is searched on another, and a browser must agree with both.
//!
//! The signals are made with additions and multiplications only, which IEEE 754
//! defines exactly, so every platform starts from identical samples. Results may
//! then differ slightly, because the FFT picks different instructions on
//! different processors and system maths libraries round differently. The limits
//! below are the promise.
//!
//! A failure here means that a profile changed. Do not update the references to
//! make it pass: give the new recipe a new profile id. Only then, run with
//! `LINDA_WRITE_REFERENCES=1` and review what changed.

use linda::{Analyzer, AudioView, Focus, Profile, Representation};

/// Most a stored byte may differ, out of 255.
const BYTE: u8 = 1;
/// Share of bytes that may differ at all.
const CHANGED: f64 = 0.01;
/// Most a distance may differ. Typical distances are near 1.
const DISTANCE: f32 = 0.002;

struct Signal {
    name: &'static str,
    samples: Vec<f32>,
    channels: u16,
    rate: u32,
    references: [&'static [u8]; 2],
}

macro_rules! references {
    ($name:literal) => {
        [
            include_bytes!(concat!("reference/", $name, ".1.bin")),
            include_bytes!(concat!("reference/", $name, ".2.bin")),
        ]
    };
}

/// Uniform in [-1, 1), from a 32-bit generator.
fn noise(n: usize) -> impl Iterator<Item = f32> {
    let mut state = 12_345u32;
    (0..n).map(move |_| {
        state = state.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
        // The top 24 bits, which an f32 holds exactly.
        (state >> 8) as f32 / 8_388_608.0 - 1.0
    })
}

/// A decaying sine from a two-term recurrence, with `c` near 2 for low notes.
fn ring(n: usize, c: f32, decay: f32) -> Vec<f32> {
    let (mut a, mut b) = (0.0_f32, 0.05_f32);
    (0..n)
        .map(|_| {
            (a, b) = (b, decay * (c * b - decay * a));
            a
        })
        .collect()
}

fn fade(x: impl Iterator<Item = f32>, decay: f32) -> Vec<f32> {
    let mut level = 0.8_f32;
    x.map(|v| {
        level *= decay;
        v * level
    })
    .collect()
}

fn signals() -> Vec<Signal> {
    let drum: Vec<f32> = ring(22_050, 1.999_94, 0.999_7)
        .iter()
        .zip(fade(noise(22_050), 0.996))
        .map(|(a, b)| 0.1 * a + 0.5 * b)
        .collect();
    // Two channels that differ, behind some silence.
    let stereo = [0.0; 2000]
        .into_iter()
        .chain(
            ring(40_000, 1.99, 0.999_9)
                .iter()
                .zip(ring(40_000, 1.97, 0.999_8))
                .flat_map(|(l, r)| [*l, r]),
        )
        .collect();
    vec![
        Signal {
            name: "drum-44100",
            samples: drum,
            channels: 1,
            rate: 44_100,
            references: references!("drum-44100"),
        },
        Signal {
            name: "hat-48000",
            samples: fade(noise(9600), 0.999),
            channels: 1,
            rate: 48_000,
            references: references!("hat-48000"),
        },
        Signal {
            name: "chord-stereo-96000",
            samples: stereo,
            channels: 2,
            rate: 96_000,
            references: references!("chord-stereo-96000"),
        },
        Signal {
            name: "click-44100",
            samples: fade(noise(200), 0.97),
            channels: 1,
            rate: 44_100,
            references: references!("click-44100"),
        },
        Signal {
            name: "tone-long-22050",
            samples: ring(66_150, 1.98, 0.999_95),
            channels: 1,
            rate: 22_050,
            references: references!("tone-long-22050"),
        },
    ]
}

fn represent(s: &Signal, profile: Profile) -> Representation {
    let audio = AudioView::interleaved(&s.samples, s.channels, s.rate).unwrap();
    Analyzer::new().represent(&audio, profile).unwrap()
}

#[test]
fn representations_match_the_references() {
    for signal in signals() {
        for (profile, reference) in Profile::ALL.into_iter().zip(signal.references) {
            let name = format!("{} under profile {}", signal.name, profile.id());
            let got = represent(&signal, profile);
            if std::env::var_os("LINDA_WRITE_REFERENCES").is_some() {
                let file = format!(
                    "{}/tests/reference/{}.{}.bin",
                    env!("CARGO_MANIFEST_DIR"),
                    signal.name,
                    profile.id()
                );
                std::fs::write(file, got.as_bytes()).unwrap();
                continue;
            }
            assert_eq!(got.as_bytes().len(), reference.len(), "{name}");
            let apart = got
                .as_bytes()
                .iter()
                .zip(reference)
                .map(|(a, b)| a.abs_diff(*b));
            let worst = apart.clone().max().unwrap();
            let changed = apart.filter(|d| *d > 0).count();
            println!(
                "{name}: {changed} of {} bytes differ, by at most {worst}",
                reference.len()
            );
            assert!(worst <= BYTE, "{name}: a byte differs by {worst}");
            let limit = (reference.len() as f64 * CHANGED).ceil() as usize;
            assert!(changed <= limit, "{name}: {changed} bytes differ");
        }
    }
}

/// Distances between sounds analyzed here and sounds analyzed elsewhere are what
/// people see, so they get a limit of their own.
#[test]
fn distances_match_across_platforms() {
    let signals = signals();
    for (p, profile) in Profile::ALL.into_iter().enumerate() {
        let here: Vec<_> = signals.iter().map(|s| represent(s, profile)).collect();
        let there: Vec<_> = signals
            .iter()
            .map(|s| Representation::from_bytes(profile, s.references[p].to_vec()))
            .collect::<Result<_, _>>()
            .unwrap();
        let mut worst = 0.0_f32;
        for focus in [Focus::Whole, Focus::Attack, Focus::Tail] {
            if !profile.supports(focus) {
                continue;
            }
            for a in 0..signals.len() {
                for b in 0..signals.len() {
                    let d = |x: &Representation, y: &Representation| {
                        x.compare(y, focus).unwrap().distance
                    };
                    let reference = d(&there[a], &there[b]);
                    // Once with both analyzed here, and once with one from each
                    // side. A sound and its own reference may be a rounding step
                    // apart, so that pair is left to the test above.
                    let same = d(&here[a], &here[b]);
                    let mixed = if a == b { same } else { d(&here[a], &there[b]) };
                    for got in [same, mixed] {
                        worst = worst.max((got - reference).abs());
                    }
                }
            }
        }
        println!(
            "profile {}: distances differ by at most {worst}",
            profile.id()
        );
        assert!(worst <= DISTANCE, "profile {}: {worst}", profile.id());
    }
}
