//! Linda measures and compares audio for other applications.
//!
//! It takes decoded PCM and returns numbers. It never sees a file, database,
//! sound card, thread pool or user, and leaves every decision to its host. Why
//! it is shaped this way is recorded in `docs/research/linda/`.
//!
//! Three things are kept apart:
//!
//! - A measurement ([`measure`], [`LevelMeter`]) says something about a sound, in
//!   a unit, that a person or program may act on.
//! - A [`Representation`] is a compact encoding made to be compared. Its single
//!   numbers mean nothing outside its [`Profile`].
//! - A [`Comparison`] says how far apart two representations are, for a stated
//!   [`Focus`].
//!
//! ```
//! use linda::{Analyzer, AudioView, Focus, Profile};
//!
//! let kick: Vec<f32> = (0..9600)
//!     .map(|i| (i as f32 * 0.01).sin() * (-(i as f32) / 2000.0).exp())
//!     .collect();
//! let audio = AudioView::interleaved(&kick, 1, 48_000)?;
//!
//! let linda = Analyzer::new();
//! let a = linda.represent(&audio, Profile::ONE_SHOT_COMPACT)?;
//! assert_eq!(a.compare(&a, Focus::Whole)?.distance, 0.0);
//! # Ok::<(), linda::Error>(())
//! ```
//!
//! **Every profile is experimental.** None has passed the listening and holdout
//! evidence that the research plan asks for.

mod audio;
mod levels;
mod profile;

pub mod dsp;
pub mod recipe;

pub use audio::{measure, AudioView, FrameRegion, Measurements, Outcome, Reason};
pub use levels::{LevelMeter, Levels};
pub use profile::{Analyzer, Comparison, Focus, Profile, Representation, MAX_SECONDS};

/// Why a call could not be answered.
#[derive(Clone, Debug, PartialEq)]
#[non_exhaustive]
pub enum Error {
    /// The samples, channel count and rate do not describe valid audio.
    InvalidAudio(&'static str),
    /// The audio is valid, but this profile has nothing to say about it.
    NotApplicable(Reason),
    /// Measurements of different kinds of audio cannot be combined.
    LevelsMismatch,
    /// The representations were made by different profiles.
    ProfileMismatch(Profile, Profile),
    /// The profile cannot compare only this part of a sound.
    UnsupportedFocus(Profile, Focus),
    /// The bytes are not a representation of this profile.
    Corrupt(Profile),
}

impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        match self {
            Error::InvalidAudio(why) => write!(f, "invalid audio: {why}"),
            Error::NotApplicable(why) => write!(f, "not applicable: {why}"),
            Error::LevelsMismatch => f.write_str("levels differ in sample rate, channels or bands"),
            Error::ProfileMismatch(a, b) => {
                write!(f, "cannot compare {} with {}", a.name(), b.name())
            }
            Error::UnsupportedFocus(p, focus) => {
                write!(f, "{} cannot compare only the {focus}", p.name())
            }
            Error::Corrupt(p) => write!(f, "not a {} representation", p.name()),
        }
    }
}

impl std::error::Error for Error {}
