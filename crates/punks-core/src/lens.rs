//! A lens is what a person would rather have of the sounds found: brighter, with a
//! shorter tail, and by how much. It puts them in another order and leaves out none,
//! except by the one limit there is, their length.
//!
//! Each sound has a standing in each quality: the share of the others that have less
//! of it. So a lens needs no units, and one lens suits kicks as well as pads. The same
//! sounds and the same lens always give the same order.

use serde::{Deserialize, Serialize};

use crate::sounds::SimilarSound;

/// The qualities, in the order of [`Lens::leans`] and of a standing.
pub const QUALITIES: usize = 6;

/// Each lean goes from -1, as little of it as there is, to 1, as much. At 0 the
/// quality does not matter.
#[derive(Clone, Copy, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Lens {
    pub brightness: f32,
    pub attack: f32,
    pub tail: f32,
    /// The length of the sounding part.
    pub length: f32,
    pub noise: f32,
    /// How many times it starts.
    pub hits: f32,
    /// Longer ones are not listed, unless this is 0.
    pub longest_ms: f64,
}

impl Lens {
    pub fn leans(&self) -> [f32; QUALITIES] {
        [
            self.brightness,
            self.attack,
            self.tail,
            self.length,
            self.noise,
            self.hits,
        ]
    }

    /// With everything in its range, whatever was asked for.
    pub fn sane(self) -> Lens {
        let lean = |v: f32| {
            if v.is_finite() {
                v.clamp(-1.0, 1.0)
            } else {
                0.0
            }
        };
        Lens {
            brightness: lean(self.brightness),
            attack: lean(self.attack),
            tail: lean(self.tail),
            length: lean(self.length),
            noise: lean(self.noise),
            hits: lean(self.hits),
            longest_ms: match self.longest_ms.is_finite() {
                true => self.longest_ms.max(0.0),
                false => 0.0,
            },
        }
    }

    /// Whether two put sounds in the same direction, by however much.
    pub fn same_direction(&self, other: &Lens) -> bool {
        let way = |lens: &Lens| lens.leans().map(|v| (v > 0.0) as i8 - (v < 0.0) as i8);
        way(self) == way(other) && self.longest_ms == other.longest_ms
    }

    /// Whether it changes the order at all.
    pub fn leaning(&self) -> bool {
        self.leans().iter().any(|v| *v != 0.0)
    }

    pub(crate) fn admits(&self, sound: &SimilarSound) -> bool {
        self.longest_ms == 0.0 || sound.active_ms <= self.longest_ms
    }

    /// The order of `found`, which comes closest first. The strongest lean says how
    /// much of the order is the lens's; the rest stays with closeness. Those not
    /// measured come last, closest first, as nothing is known of how they fit.
    pub(crate) fn order(&self, found: &[SimilarSound]) -> Vec<usize> {
        let mut order: Vec<usize> = (0..found.len()).collect();
        if !self.leaning() {
            return order;
        }
        let leans = self.leans();
        let sum: f32 = leans.iter().map(|v| v.abs()).sum();
        let share = leans.iter().fold(0.0f32, |top, v| top.max(v.abs()));
        let last = found.len().saturating_sub(1).max(1) as f32;
        let scores: Vec<Option<f32>> = found
            .iter()
            .enumerate()
            .map(|(rank, sound)| {
                let standing = sound.standing?;
                let fits = leans.iter().zip(standing).map(|(lean, s)| {
                    let fit = if *lean > 0.0 { s } else { 1.0 - s };
                    lean.abs() * fit
                });
                let close = 1.0 - rank as f32 / last;
                let score = (1.0 - share) * close + share * fits.sum::<f32>() / sum;
                // Coarser than its rounding errors, so that closeness decides a tie.
                Some((score * 1e4).round())
            })
            .collect();
        order.sort_by(|&a, &b| match (scores[a], scores[b]) {
            (Some(x), Some(y)) => y.total_cmp(&x).then(a.cmp(&b)),
            (x, y) => y.is_some().cmp(&x.is_some()).then(a.cmp(&b)),
        });
        order
    }
}

/// Give each sound its standings among the others. One not measured has none.
pub(crate) fn stand(found: &mut [SimilarSound]) {
    let measured: Vec<Option<[f64; QUALITIES]>> = found
        .iter()
        .map(|sound| {
            let s = sound.shape.as_ref()?;
            Some([
                s.brightness_hz,
                s.attack_ms,
                s.tail_ms,
                sound.active_ms,
                s.noise,
                s.hits as f64,
            ])
        })
        .collect();
    let columns: [Vec<f64>; QUALITIES] = std::array::from_fn(|q| {
        let mut column: Vec<f64> = measured.iter().flatten().map(|m| m[q]).collect();
        column.sort_by(f64::total_cmp);
        column
    });
    for (sound, measured) in found.iter_mut().zip(measured) {
        sound.standing = measured.map(|values| {
            std::array::from_fn(|q| {
                let column = &columns[q];
                let less = column.partition_point(|v| *v < values[q]);
                let same = column.partition_point(|v| *v <= values[q]) - less;
                match column.len() {
                    1 => 0.5,
                    // Those that are the same share the middle of their places.
                    n => (less as f32 + (same - 1) as f32 / 2.0) / (n - 1) as f32,
                }
            })
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{FileEntry, Shape};

    fn sound(brightness_hz: f64, tail_ms: f64, active_ms: f64) -> SimilarSound {
        SimilarSound {
            entry: FileEntry {
                name: String::new(),
                extension: String::new(),
                size_bytes: 0,
                is_directory: false,
                path: Default::default(),
            },
            folder: String::new(),
            active_ms,
            standing: None,
            shape: Some(Shape {
                attack_ms: 1.0,
                tail_ms,
                brightness_hz,
                low: 0.0,
                peak_db: -1.0,
                level_db: -12.0,
                noise: 0.2,
                hits: 1,
                levels: vec![255],
            }),
        }
    }

    #[test]
    fn a_lens_orders_by_what_is_wanted_and_as_much_as_it_is() {
        let mut found = [
            sound(200.0, 300.0, 400.0),
            sound(4_000.0, 200.0, 300.0),
            sound(900.0, 20.0, 30.0),
            sound(9_000.0, 900.0, 950.0),
        ];
        stand(&mut found);
        let order = |lens: Lens| lens.order(&found);
        assert_eq!(
            order(Lens::default()),
            [0, 1, 2, 3],
            "at rest nothing moves"
        );
        let bright = |by| Lens {
            brightness: by,
            ..Lens::default()
        };
        assert_eq!(order(bright(1.0)), [3, 1, 2, 0]);
        assert_eq!(order(bright(-1.0)), [0, 2, 1, 3]);
        // A little goes a little way: the closest few stay in front.
        assert_eq!(order(bright(0.1)), [0, 1, 2, 3]);
        assert_eq!(order(bright(0.5)), [1, 0, 3, 2]);
        // Short and bright: none is best in both.
        let short = Lens {
            brightness: 1.0,
            tail: -1.0,
            ..Lens::default()
        };
        assert_eq!(order(short), [1, 2, 3, 0]);
        // What all have alike decides nothing.
        let same = Lens {
            noise: 1.0,
            hits: -1.0,
            ..Lens::default()
        };
        assert_eq!(order(same), [0, 1, 2, 3]);
        assert_eq!(found[0].standing.unwrap()[4], 0.5);
    }

    #[test]
    fn what_is_not_measured_comes_last_and_has_no_standing() {
        let mut found = [
            sound(1.0, 1.0, 1.0),
            sound(100.0, 1.0, 1.0),
            sound(50.0, 1.0, 1.0),
            sound(200.0, 1.0, 1.0),
        ];
        found[0].shape = None;
        found[2].shape = None;
        stand(&mut found);
        assert_eq!(found[2].standing, None);
        let lens = Lens {
            brightness: -1.0,
            ..Lens::default()
        };
        assert_eq!(lens.order(&found), [1, 3, 0, 2]);
        assert_eq!(Lens::default().order(&found), [0, 1, 2, 3]);
    }

    #[test]
    fn nonsense_is_made_sense_of() {
        let lens = Lens {
            brightness: f32::NAN,
            tail: -9.0,
            longest_ms: f64::INFINITY,
            ..Lens::default()
        };
        let sane = Lens {
            tail: -1.0,
            ..Lens::default()
        };
        assert_eq!(lens.sane(), sane);
        assert!(sane.same_direction(&Lens { tail: -0.2, ..sane }));
        assert!(!sane.same_direction(&Lens { tail: 0.2, ..sane }));
    }
}
