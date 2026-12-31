//! When a sound is heard, by a clock the interface can read too.
//!
//! The device takes sound in buffers, some time before it is heard. The callback
//! notes what each buffer starts with and when that is heard. From one such note
//! the place of the playhead can be worked out for any later moment, so nothing
//! has to be told again while the sound plays on.

use std::sync::atomic::{AtomicI64, AtomicU64, AtomicUsize, Ordering};
use std::sync::OnceLock;
use std::time::Instant;

static STARTED: OnceLock<Instant> = OnceLock::new();

/// Nanoseconds on the clock of [`PlayClock::heard_at`]. It never goes back.
pub fn clock_ns() -> i64 {
    STARTED.get_or_init(Instant::now).elapsed().as_nanos() as i64
}

/// A place in the source, in seconds, and when it is heard.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct PlayClock {
    pub position: f64,
    pub heard_at: i64,
    /// Where playback ends, and where it goes on from there if it repeats.
    pub first: f64,
    pub last: f64,
    pub loops: bool,
}

impl PlayClock {
    /// What is heard at `at` if nothing changes.
    pub fn at(&self, at: i64) -> f64 {
        let position = self.position + (at - self.heard_at) as f64 / 1e9;
        if position < self.last {
            position
        } else if self.loops && self.last > self.first {
            self.first + (position - self.first).rem_euclid(self.last - self.first)
        } else {
            self.last
        }
    }

    /// Whether `other`, noted later, is what this one said it would be, but for
    /// `within` seconds.
    pub fn foresaw(&self, other: &PlayClock, within: f64) -> bool {
        let mut off = (self.at(other.heard_at) - other.position).abs();
        if self.loops {
            off = off.min((self.last - self.first - off).abs());
        }
        (self.first, self.last, self.loops) == (other.first, other.last, other.loops)
            && off <= within
    }
}

/// Written by the callback alone and read without waiting: a reader that meets
/// a write under way tries again.
#[derive(Default)]
pub(crate) struct Stamp {
    turn: AtomicU64,
    from: AtomicUsize,
    to: AtomicUsize,
    heard_at: AtomicI64,
}

impl Stamp {
    /// The samples from `from`, after which the cursor is at `to`.
    pub(crate) fn write(&self, from: usize, to: usize, heard_at: i64) {
        let turn = self.turn.load(Ordering::Relaxed);
        self.turn.store(turn.wrapping_add(1), Ordering::SeqCst);
        self.from.store(from, Ordering::SeqCst);
        self.to.store(to, Ordering::SeqCst);
        self.heard_at.store(heard_at, Ordering::SeqCst);
        self.turn.store(turn.wrapping_add(2), Ordering::SeqCst);
    }

    /// What the last buffer started with and when that is heard, if the cursor
    /// is still where that buffer left it: a seek makes the note worthless.
    pub(crate) fn read(&self, cursor: usize) -> Option<(usize, i64)> {
        for _ in 0..8 {
            let turn = self.turn.load(Ordering::SeqCst);
            let note = (
                self.from.load(Ordering::SeqCst),
                self.to.load(Ordering::SeqCst),
                self.heard_at.load(Ordering::SeqCst),
            );
            if turn.is_multiple_of(2) && turn == self.turn.load(Ordering::SeqCst) {
                return (turn > 0 && note.1 == cursor).then_some((note.0, note.2));
            }
        }
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const MS: i64 = 1_000_000;

    fn clock(position: f64, heard_at: i64, loops: bool) -> PlayClock {
        PlayClock {
            position,
            heard_at,
            first: 0.5,
            last: 1.0,
            loops,
        }
    }

    #[test]
    fn a_note_foretells_what_is_heard_later() {
        let noted = clock(0.6, 0, false);
        assert!((noted.at(100 * MS) - 0.7).abs() < 1e-9);
        assert_eq!(noted.at(900 * MS), 1.0);
        assert!(noted.foresaw(&clock(0.71, 100 * MS, false), 0.02));
        assert!(!noted.foresaw(&clock(0.8, 100 * MS, false), 0.02));
        assert!(!noted.foresaw(&clock(0.7, 100 * MS, true), 0.02));
    }

    #[test]
    fn a_loop_goes_round_and_its_ends_are_one_place() {
        let noted = clock(0.6, 0, true);
        assert!((noted.at(500 * MS) - 0.6).abs() < 1e-9);
        assert!(noted.foresaw(&clock(0.995, 402 * MS, true), 0.02));
        // From before the loop it comes in once.
        assert!((clock(0.1, 0, true).at(100 * MS) - 0.2).abs() < 1e-9);
    }

    #[test]
    fn a_note_is_for_the_cursor_it_left() {
        let stamp = Stamp::default();
        assert_eq!(stamp.read(0), None);
        stamp.write(10, 20, 7);
        assert_eq!(stamp.read(20), Some((10, 7)));
        assert_eq!(stamp.read(400), None);
    }
}
