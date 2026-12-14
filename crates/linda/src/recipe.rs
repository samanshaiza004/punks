//! The spectral pictures that profiles store. Public so that research can vary
//! their parameters; a [`Profile`](crate::Profile) fixes them for good.

use crate::dsp::{bark, mel, power_frames, terhardt_db, Filterbank, SR};

/// The auditory image of Pampalk et al. 2008: 93 ms windows, Bark bands,
/// Terhardt ear weighting, in dB above a silence floor.
pub struct Image {
    bank: Filterbank,
    ear: Vec<f32>,
    /// Values per frame.
    pub bands: usize,
    /// Samples between frames.
    pub hop: usize,
    /// Levels this far below full scale are silence, which is 0.
    pub range_db: f32,
}

impl Image {
    /// Longest stretch examined, in seconds.
    pub const SECONDS: f32 = 2.0;

    /// An image with these parameters.
    pub fn new(bands: usize, hop: usize, range_db: f32) -> Self {
        Image {
            bands,
            hop,
            range_db,
            bank: Filterbank::new(bark, bands, 10.0, 13_500.0, 4096),
            ear: (0..=2048)
                .map(|k| 10f32.powf(terhardt_db(k as f32 * SR / 4096.0) / 10.0))
                .collect(),
        }
    }

    /// Levels from 0 to a little over `range_db`, frame after frame. `x` is mono
    /// at [`SR`], starts at the onset and peaks at 1.
    pub fn levels(&self, x: &[f32]) -> Vec<f32> {
        let x = &x[..x.len().min((Self::SECONDS * SR) as usize)];
        power_frames(x, 4096, self.hop, 4096)
            .into_iter()
            .flat_map(|mut f| {
                for (p, e) in f.iter_mut().zip(&self.ear) {
                    *p *= e;
                }
                // Silence maps to 0, so zero frames are silence, as the paper's
                // padding requires.
                self.bank
                    .apply(&f)
                    .into_iter()
                    .map(|p| (10.0 * p.max(1e-12).log10() + self.range_db).max(0.0))
            })
            .collect()
    }

    /// Frames that cover the paper's 100 ms of alignment.
    pub fn max_shift(&self) -> usize {
        (0.1 * SR) as usize / self.hop
    }
}

/// An onset-anchored mel image in eight time slices that roughly double, so the
/// attack gets as many numbers as a tail a hundred times longer. Every sound has
/// the same 256 cells, and each keeps its meaning.
pub struct Grid {
    bank: Filterbank,
    /// Levels this far below the loudest cell are silence, which is 0.
    pub floor_db: f32,
}

impl Grid {
    /// Values per slice.
    pub const BANDS: usize = 32;
    /// Slice edges in ms from the onset.
    pub const EDGES: [f32; 9] = [0.0, 10.0, 25.0, 50.0, 100.0, 200.0, 400.0, 800.0, 1600.0];
    /// Cells in total.
    pub const CELLS: usize = 8 * Self::BANDS;
    /// Cells before this one cover the first 50 ms: the attack.
    pub const TAIL: usize = 3 * Self::BANDS;

    /// A grid with this silence floor.
    pub fn new(floor_db: f32) -> Self {
        Grid {
            bank: Filterbank::new(mel, Self::BANDS, 40.0, 16_000.0, 4096),
            floor_db,
        }
    }

    /// Levels from 0 to 1, slice after slice. `x` is mono at [`SR`] and starts
    /// at the onset.
    pub fn levels(&self, x: &[f32]) -> Vec<f32> {
        const HOP: usize = 128;
        let x = &x[..x.len().min((Self::EDGES[8] / 1000.0 * SR) as usize)];
        let mut power = vec![0.0_f32; Self::CELLS];
        let frames = power_frames(x, 1024, HOP, 4096);
        for (slice, edge) in Self::EDGES.windows(2).enumerate() {
            let at = |ms: f32| (ms * SR / 1000.0 / HOP as f32).round() as usize;
            let (from, to) = (at(edge[0]), at(edge[1]));
            for f in frames.iter().take(to).skip(from) {
                for (b, p) in self.bank.apply(f).into_iter().enumerate() {
                    power[slice * Self::BANDS + b] += p / (to - from) as f32;
                }
            }
        }
        let max = power.iter().fold(1e-12_f32, |m, v| m.max(*v));
        power
            .iter()
            .map(|p| (10.0 * (p / max).max(1e-12).log10() / self.floor_db + 1.0).max(0.0))
            .collect()
    }
}

/// Round levels from 0 to `top` to bytes.
pub fn to_bytes(levels: &[f32], top: f32) -> Vec<u8> {
    levels
        .iter()
        .map(|v| (v * 255.0 / top).round().clamp(0.0, 255.0) as u8)
        .collect()
}
