use crate::audio::active;
use crate::dsp::{peak, resample, sounding, SR};
use crate::recipe::{to_bytes, Grid, Image};
use crate::{AudioView, Error, Reason};

/// Sounds whose active part is longer than this are not one-shots, and no
/// evidence covers them.
pub const MAX_SECONDS: f32 = 4.0;

/// A fixed recipe for representing and comparing sounds.
///
/// The id is the recipe's identity. Store it beside every representation. It is
/// never reused: any change to what a recipe produces gets a new one, and old
/// representations are recomputed, not converted.
#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Debug)]
pub struct Profile(u32);

impl Profile {
    /// Experimental. A 256-cell grid and a coarse auditory image, about 1 KB.
    /// Can compare only the attack or only the tail.
    pub const ONE_SHOT_COMPACT: Profile = Profile(1);
    /// Experimental. A detailed auditory image, about 6 KB. The most robust when
    /// other sounds are present.
    pub const ONE_SHOT_AUDITORY: Profile = Profile(2);

    /// Every profile this version knows.
    pub const ALL: [Profile; 2] = [Self::ONE_SHOT_COMPACT, Self::ONE_SHOT_AUDITORY];

    /// The number to store.
    pub fn id(self) -> u32 {
        self.0
    }

    /// The profile with this id, if this version knows it.
    pub fn from_id(id: u32) -> Option<Profile> {
        Self::ALL.into_iter().find(|p| p.0 == id)
    }

    /// For people. Programs should use the id.
    pub fn name(self) -> &'static str {
        match self {
            Self::ONE_SHOT_COMPACT => "one-shot-compact-x1",
            _ => "one-shot-auditory-x1",
        }
    }

    /// Whether the profile can compare sounds this way.
    pub fn supports(self, focus: Focus) -> bool {
        focus == Focus::Whole || self == Self::ONE_SHOT_COMPACT
    }
}

/// What a comparison is about.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Focus {
    /// The whole sound.
    Whole,
    /// The first 50 ms.
    Attack,
    /// Everything after the first 50 ms.
    Tail,
}

impl std::fmt::Display for Focus {
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        f.write_str(match self {
            Focus::Whole => "whole sound",
            Focus::Attack => "attack",
            Focus::Tail => "tail",
        })
    }
}

/// A sound encoded for comparison under one profile.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Representation {
    profile: Profile,
    bytes: Vec<u8>,
}

/// How far apart two sounds are. 0 is the same representation, and about 1 is
/// usual for two sounds picked at random. Not a percentage or a probability, and
/// only comparable within one profile and focus.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Comparison {
    /// For the focus that was asked for.
    pub distance: f32,
    /// For the first 50 ms alone, if the profile can tell.
    pub attack: Option<f32>,
    /// For the rest alone, if the profile can tell.
    pub tail: Option<f32>,
}

/// Mean distance between random pairs from 12,407 development sounds, used to
/// put every part on the same scale. Part of the profiles' identity.
mod typical {
    pub const GRID: f32 = 6.265;
    pub const GRID_ATTACK: f32 = 4.103;
    pub const GRID_TAIL: f32 = 4.547;
    pub const COARSE_IMAGE: f32 = 333.5;
    pub const FULL_IMAGE: f32 = 786.2;
}

const IMAGE_RANGE_DB: f32 = 50.0;
const COARSE: (usize, usize) = (36, 2048);
const FULL: (usize, usize) = (72, 512);

impl Representation {
    /// Check and adopt stored bytes.
    pub fn from_bytes(profile: Profile, bytes: Vec<u8>) -> Result<Self, Error> {
        let image = match profile {
            Profile::ONE_SHOT_COMPACT => bytes.len().checked_sub(Grid::CELLS),
            _ => Some(bytes.len()),
        };
        let bands = match profile {
            Profile::ONE_SHOT_COMPACT => COARSE.0,
            _ => FULL.0,
        };
        match image {
            Some(n) if n > 0 && n.is_multiple_of(bands) => Ok(Representation { profile, bytes }),
            _ => Err(Error::Corrupt(profile)),
        }
    }

    /// The recipe that made it.
    pub fn profile(&self) -> Profile {
        self.profile
    }

    /// What to store.
    pub fn as_bytes(&self) -> &[u8] {
        &self.bytes
    }

    /// How far `other` is from this sound.
    pub fn compare(&self, other: &Representation, focus: Focus) -> Result<Comparison, Error> {
        if self.profile != other.profile {
            return Err(Error::ProfileMismatch(self.profile, other.profile));
        }
        if !self.profile.supports(focus) {
            return Err(Error::UnsupportedFocus(self.profile, focus));
        }
        if self.profile != Profile::ONE_SHOT_COMPACT {
            let d = image_distance(&self.bytes, &other.bytes, FULL) / typical::FULL_IMAGE;
            return Ok(Comparison {
                distance: d,
                attack: None,
                tail: None,
            });
        }
        let (grid, image) = self.bytes.split_at(Grid::CELLS);
        let (other_grid, other_image) = other.bytes.split_at(Grid::CELLS);
        let part = |r: std::ops::Range<usize>| squared(&grid[r.clone()], &other_grid[r]) as f32;
        let (attack, tail) = (part(0..Grid::TAIL), part(Grid::TAIL..Grid::CELLS));
        let level = |sum: f32| sum.sqrt() / 255.0;
        let (near, far) = (
            level(attack) / typical::GRID_ATTACK,
            level(tail) / typical::GRID_TAIL,
        );
        Ok(Comparison {
            distance: match focus {
                Focus::Attack => near,
                Focus::Tail => far,
                Focus::Whole => {
                    let image = image_distance(image, other_image, COARSE) / typical::COARSE_IMAGE;
                    (level(attack + tail) / typical::GRID + image) / 2.0
                }
            },
            attack: Some(near),
            tail: Some(far),
        })
    }
}

fn squared(a: &[u8], b: &[u8]) -> u32 {
    a.iter()
        .zip(b)
        .map(|(x, y)| (*x as i32 - *y as i32).pow(2) as u32)
        .sum()
}

/// Euclidean distance in dB between two images, the smallest over shifts of up
/// to 100 ms either way. Where only one has frames left, the other is silent.
fn image_distance(a: &[u8], b: &[u8], (bands, hop): (usize, usize)) -> f32 {
    let energy = |v: &[u8]| v.iter().map(|x| (*x as u64).pow(2)).sum::<u64>();
    let delayed = |a: &[u8], b: &[u8], shift: usize| {
        let (lead, a) = a.split_at((shift * bands).min(a.len()));
        let shared = a.len().min(b.len());
        // Frame by frame, so that a frame's sum always fits 32 bits.
        let overlap: u64 = a[..shared]
            .chunks_exact(bands)
            .zip(b[..shared].chunks_exact(bands))
            .map(|(x, y)| squared(x, y) as u64)
            .sum();
        energy(lead) + overlap + energy(&a[shared..]) + energy(&b[shared..])
    };
    let best = (0..=(0.1 * SR) as usize / hop)
        .flat_map(|s| [delayed(a, b, s), delayed(b, a, s)])
        .min()
        .unwrap_or(0);
    (best as f64).sqrt() as f32 * IMAGE_RANGE_DB / 255.0
}

/// Makes representations. Building one prepares filter banks, so keep it. It
/// holds no other state, and any number of threads may share it.
pub struct Analyzer {
    grid: Grid,
    coarse: Image,
    full: Image,
}

impl Default for Analyzer {
    fn default() -> Self {
        Self::new()
    }
}

impl Analyzer {
    /// Prepare every profile.
    pub fn new() -> Self {
        Analyzer {
            grid: Grid::new(40.0),
            coarse: Image::new(COARSE.0, COARSE.1, IMAGE_RANGE_DB),
            full: Image::new(FULL.0, FULL.1, IMAGE_RANGE_DB),
        }
    }

    /// Encode a sound for comparison under `profile`.
    pub fn represent(&self, audio: &AudioView, profile: Profile) -> Result<Representation, Error> {
        let mut all = self.represent_all(audio, &[profile])?;
        Ok(all.remove(0))
    }

    /// Encode a sound under several profiles, preparing the audio once.
    pub fn represent_all(
        &self,
        audio: &AudioView,
        profiles: &[Profile],
    ) -> Result<Vec<Representation>, Error> {
        let x = prepare(audio)?;
        Ok(profiles
            .iter()
            .map(|&profile| {
                let bytes = if profile == Profile::ONE_SHOT_COMPACT {
                    let mut bytes = to_bytes(&self.grid.levels(&x), 1.0);
                    bytes.extend(to_bytes(&self.coarse.levels(&x), IMAGE_RANGE_DB));
                    bytes
                } else {
                    to_bytes(&self.full.levels(&x), IMAGE_RANGE_DB)
                };
                Representation { profile, bytes }
            })
            .collect())
    }
}

/// Mono at [`SR`], from onset to the end of the active part, peaking at 1.
fn prepare(audio: &AudioView) -> Result<Vec<f32>, Error> {
    let mono = audio.mono();
    let active = active(&mono).ok_or(Error::NotApplicable(Reason::Silent))?;
    let rate = audio.sample_rate() as f32;
    if active.len() as f32 / rate > MAX_SECONDS {
        return Err(Error::NotApplicable(Reason::TooLong));
    }
    let x = resample(&mono[active], audio.sample_rate() as f64 / SR as f64);
    let top = peak(&x).max(1e-9);
    // Again, because filtering moves the edges slightly.
    Ok(x[sounding(&x)].iter().map(|v| v / top).collect())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn hit(hz: f32, decay: f32, rate: u32) -> Vec<f32> {
        (0..rate)
            .map(|i| {
                let t = i as f32 / rate as f32;
                let sweep = hz * (1.0 + 3.0 * (-t * 60.0).exp());
                (std::f32::consts::TAU * sweep * t).sin() * (-t * decay).exp()
            })
            .collect()
    }

    fn rep(x: &[f32], channels: u16, rate: u32, profile: Profile) -> Representation {
        let audio = AudioView::interleaved(x, channels, rate).unwrap();
        Analyzer::new().represent(&audio, profile).unwrap()
    }

    #[test]
    fn level_padding_channels_and_rate_do_not_matter() {
        let x = hit(55.0, 12.0, 44_100);
        let mut padded = vec![0.0; 3000];
        padded.extend(x.iter().flat_map(|v| [v * 0.1; 2]));
        for p in Profile::ALL {
            let a = rep(&x, 1, 44_100, p);
            let same = a
                .compare(&rep(&padded, 2, 44_100, p), Focus::Whole)
                .unwrap();
            let other_rate = rep(&hit(55.0, 12.0, 96_000), 1, 96_000, p);
            let other_rate = a.compare(&other_rate, Focus::Whole).unwrap();
            let different = a.compare(&rep(&hit(200.0, 40.0, 44_100), 1, 44_100, p), Focus::Whole);
            let different = different.unwrap().distance;
            assert!(same.distance < 0.02 * different, "{} {same:?}", p.name());
            assert!(
                other_rate.distance < 0.1 * different,
                "{} {other_rate:?}",
                p.name()
            );
        }
    }

    #[test]
    fn distance_is_symmetric_and_zero_to_itself() {
        for p in Profile::ALL {
            let (a, b) = (
                rep(&hit(50.0, 10.0, 44_100), 1, 44_100, p),
                rep(&hit(90.0, 25.0, 44_100), 1, 44_100, p),
            );
            assert_eq!(a.compare(&a, Focus::Whole).unwrap().distance, 0.0);
            let (ab, ba) = (a.compare(&b, Focus::Whole), b.compare(&a, Focus::Whole));
            assert_eq!(ab, ba);
            assert!(ab.unwrap().distance > 0.0);
        }
    }

    #[test]
    fn focus_hears_only_its_part() {
        let a = hit(50.0, 10.0, 44_100);
        let mut b = a.clone();
        // A different body from 80 ms on. Windows reach back a few ms.
        for (i, v) in b.iter_mut().enumerate().skip(3528) {
            *v = 0.4 * ((i * 7919) as f32).sin();
        }
        let p = Profile::ONE_SHOT_COMPACT;
        let (a, b) = (rep(&a, 1, 44_100, p), rep(&b, 1, 44_100, p));
        let attack = a.compare(&b, Focus::Attack).unwrap();
        let tail = a.compare(&b, Focus::Tail).unwrap();
        assert!(attack.distance < 0.1 * tail.distance, "{attack:?} {tail:?}");
        assert_eq!(attack.attack, Some(attack.distance));
        assert_eq!(attack.tail, Some(tail.distance));
    }

    #[test]
    fn unanswerable_questions_are_errors() {
        let (c, a) = (Profile::ONE_SHOT_COMPACT, Profile::ONE_SHOT_AUDITORY);
        let x = hit(50.0, 10.0, 44_100);
        let (rc, ra) = (rep(&x, 1, 44_100, c), rep(&x, 1, 44_100, a));
        assert_eq!(
            rc.compare(&ra, Focus::Whole),
            Err(Error::ProfileMismatch(c, a))
        );
        assert_eq!(
            ra.compare(&ra, Focus::Attack),
            Err(Error::UnsupportedFocus(a, Focus::Attack))
        );
        let linda = Analyzer::new();
        let ask = |x: &[f32]| linda.represent(&AudioView::interleaved(x, 1, 8000).unwrap(), c);
        assert_eq!(ask(&[0.0; 100]), Err(Error::NotApplicable(Reason::Silent)));
        assert_eq!(
            ask(&[0.5; 40_000]),
            Err(Error::NotApplicable(Reason::TooLong))
        );
        assert!(ask(&[0.5]).is_ok(), "a single sample is still a sound");
    }

    #[test]
    fn stored_bytes_are_checked() {
        for p in Profile::ALL {
            let r = rep(&hit(50.0, 10.0, 44_100), 1, 44_100, p);
            let bytes = r.as_bytes().to_vec();
            assert_eq!(Representation::from_bytes(p, bytes.clone()), Ok(r));
            let short = bytes[1..].to_vec();
            assert_eq!(Representation::from_bytes(p, short), Err(Error::Corrupt(p)));
            assert_eq!(
                Representation::from_bytes(p, vec![]),
                Err(Error::Corrupt(p))
            );
            assert_eq!(Profile::from_id(p.id()), Some(p));
        }
    }
}
