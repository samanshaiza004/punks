//! The similarity candidates under comparison. All are private to this crate:
//! M0 exists to choose one, and only the winner becomes product API.

use crate::dsp::{bark, dct, mel, peak, power_frames, terhardt_db, Filterbank, Rng, SR};

/// Audio as handed to a candidate.
pub struct Clip {
    /// Mono, 44.1 kHz, otherwise untouched.
    pub raw: Vec<f32>,
    /// `raw` trimmed to the sounding region and peak-normalized.
    pub norm: Vec<f32>,
}

impl Clip {
    pub fn new(raw: Vec<f32>) -> Self {
        let p = peak(&raw);
        if p <= 0.0 {
            let norm = raw.clone();
            return Clip { raw, norm };
        }
        let start = raw.iter().position(|v| v.abs() > p * 0.01).unwrap_or(0);
        let end = raw
            .iter()
            .rposition(|v| v.abs() > p * 0.001)
            .map_or(raw.len(), |i| i + 1);
        let norm = raw[start..end].iter().map(|v| v / p).collect();
        Clip { raw, norm }
    }
}

pub trait Method: Sync {
    fn name(&self) -> &'static str;
    fn extract(&self, clip: &Clip) -> Vec<f32>;
    /// Learn per-dimension scaling from the indexed library, if any is needed.
    fn fit(&mut self, _library: &[Vec<f32>]) {}
    fn distance(&self, a: &[f32], b: &[f32]) -> f32;
}

fn euclid(a: &[f32], b: &[f32]) -> f32 {
    a.iter()
        .zip(b)
        .map(|(x, y)| (x - y) * (x - y))
        .sum::<f32>()
        .sqrt()
}

/// Per-dimension standardization, for features with unrelated units.
#[derive(Default)]
struct Scaler(Vec<f32>);

impl Scaler {
    fn fit(library: &[Vec<f32>]) -> Self {
        let n = library.len().max(1) as f32;
        let dims = library.first().map_or(0, Vec::len);
        Scaler(
            (0..dims)
                .map(|d| {
                    let mean = library.iter().map(|v| v[d]).sum::<f32>() / n;
                    let var = library.iter().map(|v| (v[d] - mean).powi(2)).sum::<f32>() / n;
                    1.0 / var.sqrt().max(1e-6)
                })
                .collect(),
        )
    }
    fn distance(&self, a: &[f32], b: &[f32]) -> f32 {
        a.iter()
            .zip(b)
            .zip(&self.0)
            .map(|((x, y), s)| ((x - y) * s).powi(2))
            .sum::<f32>()
            .sqrt()
    }
}

/// What Punks stores today: level, peak, zero crossings, duration.
#[derive(Default)]
pub struct Today(Scaler);

impl Method for Today {
    fn name(&self) -> &'static str {
        "punks-today"
    }
    fn extract(&self, clip: &Clip) -> Vec<f32> {
        let x = &clip.raw;
        let report = punks_audio::run_all(&punks_audio::AnalysisContext {
            audio: punks_audio::AudioBuffer::new(x, SR as u32, 1),
            source_duration: std::time::Duration::from_secs_f32(x.len() as f32 / SR),
            file_stem: "",
        });
        vec![
            report.rms_dbfs,
            report.peak,
            report.zcr,
            report.duration.as_secs_f32(),
        ]
    }
    fn fit(&mut self, library: &[Vec<f32>]) {
        self.0 = Scaler::fit(library);
    }
    fn distance(&self, a: &[f32], b: &[f32]) -> f32 {
        self.0.distance(a, b)
    }
}

/// MPEG-7 percussive timbre space with the standard's example weights
/// (Pampalk Eqs. 1-4): log attack time, temporal centroid, spectral centroid.
pub struct Mpeg7;

impl Method for Mpeg7 {
    fn name(&self) -> &'static str {
        "mpeg7"
    }
    fn extract(&self, clip: &Clip) -> Vec<f32> {
        let x = &clip.norm;
        let win = (0.025 * SR) as usize;
        // Running 25 ms mean square, evaluated every 1 ms.
        let power: Vec<f32> = (0..x.len().max(1))
            .step_by((SR / 1000.0) as usize)
            .map(|i| {
                let w = &x[(i + 1).saturating_sub(win).min(x.len())..(i + 1).min(x.len())];
                w.iter().map(|v| v * v).sum::<f32>() / win as f32
            })
            .collect();
        let max = power.iter().fold(0.0_f32, |m, v| m.max(*v));
        let t0 = power.iter().position(|v| *v > 0.02 * max).unwrap_or(0);
        let t1 = power.iter().position(|v| *v >= max).unwrap_or(0);
        let lat = ((t1.saturating_sub(t0)).max(1) as f32 / 1000.0).log10();
        let total = power.iter().sum::<f32>().max(1e-12);
        let tc = power
            .iter()
            .enumerate()
            .map(|(i, p)| i as f32 / 1000.0 * p)
            .sum::<f32>()
            / total;
        let mut spectrum = vec![0.0; 2049];
        for frame in power_frames(x, 4096, 2048, 4096) {
            for (s, v) in spectrum.iter_mut().zip(frame) {
                *s += v;
            }
        }
        let sc = spectrum
            .iter()
            .enumerate()
            .map(|(k, v)| k as f32 * SR / 4096.0 * v)
            .sum::<f32>()
            / spectrum.iter().sum::<f32>().max(1e-12);
        vec![lat, tc, sc]
    }
    fn distance(&self, a: &[f32], b: &[f32]) -> f32 {
        let d = |i: usize| a[i] - b[i];
        (d(0) * 0.3 + d(1) * 0.6).hypot(d(2) * 1e-4)
    }
}

/// Mean and deviation of 13 MFCCs with first and second deltas: the usual
/// "bag of frames" timbre vector, 78 numbers.
pub struct Mfcc {
    bank: Filterbank,
    scaler: Scaler,
}

impl Mfcc {
    pub fn new() -> Self {
        Mfcc {
            bank: Filterbank::new(mel, 40, 30.0, 16_000.0, 2048),
            scaler: Scaler::default(),
        }
    }
}

impl Method for Mfcc {
    fn name(&self) -> &'static str {
        "mfcc-stats"
    }
    fn extract(&self, clip: &Clip) -> Vec<f32> {
        let base: Vec<Vec<f32>> = power_frames(&clip.norm, 2048, 512, 2048)
            .iter()
            .map(|f| {
                let db: Vec<f32> = self
                    .bank
                    .apply(f)
                    .iter()
                    .map(|p| 10.0 * p.max(1e-8).log10())
                    .collect();
                dct(&db, 13)
            })
            .collect();
        let delta = |rows: &[Vec<f32>]| -> Vec<Vec<f32>> {
            (0..rows.len())
                .map(|t| {
                    let next = &rows[(t + 1).min(rows.len() - 1)];
                    let prev = &rows[t.saturating_sub(1)];
                    next.iter().zip(prev).map(|(a, b)| (a - b) / 2.0).collect()
                })
                .collect()
        };
        let d1 = delta(&base);
        let d2 = delta(&d1);
        let mut out = Vec::with_capacity(78);
        for rows in [&base, &d1, &d2] {
            let n = rows.len() as f32;
            for c in 0..13 {
                let mean = rows.iter().map(|r| r[c]).sum::<f32>() / n;
                let var = rows.iter().map(|r| (r[c] - mean).powi(2)).sum::<f32>() / n;
                out.extend([mean, var.sqrt()]);
            }
        }
        out
    }
    fn fit(&mut self, library: &[Vec<f32>]) {
        self.scaler = Scaler::fit(library);
    }
    fn distance(&self, a: &[f32], b: &[f32]) -> f32 {
        self.scaler.distance(a, b)
    }
}

const PK_BANDS: usize = 72;
const PK_HOP: usize = 512;

/// The best-on-average model from Pampalk et al.: 93 ms window, 1/8 hop,
/// 72 Bark bands, Terhardt ear weighting, dB, no masking, Euclidean distance
/// minimized over time shifts up to 100 ms. Images are capped at 2 s here.
pub struct Pampalk {
    name: &'static str,
    bank: Filterbank,
    ear: Vec<f32>,
    /// dB added to full scale before clamping at 0. The paper does not state
    /// its silence floor, and it matters a great deal.
    range_db: f32,
}

impl Pampalk {
    pub fn new() -> Self {
        Self::variant("pampalk-image", 96.0)
    }
    pub fn floor50() -> Self {
        Self::variant("pampalk-floor50", 50.0)
    }
    fn variant(name: &'static str, range_db: f32) -> Self {
        Pampalk {
            name,
            range_db,
            bank: Filterbank::new(bark, PK_BANDS, 10.0, 13_500.0, 4096),
            ear: (0..=2048)
                .map(|k| 10f32.powf(terhardt_db(k as f32 * SR / 4096.0) / 10.0))
                .collect(),
        }
    }
}

impl Method for Pampalk {
    fn name(&self) -> &'static str {
        self.name
    }
    fn extract(&self, clip: &Clip) -> Vec<f32> {
        let x = &clip.norm[..clip.norm.len().min(2 * SR as usize)];
        power_frames(x, 4096, PK_HOP, 4096)
            .into_iter()
            .flat_map(|mut f| {
                for (p, e) in f.iter_mut().zip(&self.ear) {
                    *p *= e;
                }
                // Silence maps to 0, so zero columns are silence, as the
                // paper's padding requires.
                self.bank
                    .apply(&f)
                    .into_iter()
                    .map(|p| (10.0 * p.max(1e-12).log10() + self.range_db).max(0.0))
            })
            .collect()
    }
    fn distance(&self, a: &[f32], b: &[f32]) -> f32 {
        let max_shift = (0.1 * SR) as usize / PK_HOP;
        let mut best = f32::INFINITY;
        for shift in 0..=max_shift {
            best = best.min(image_distance(a, b, shift, best));
            if shift > 0 {
                best = best.min(image_distance(b, a, shift, best));
            }
        }
        best.sqrt()
    }
}

/// Squared distance with `b` delayed by `shift` columns, abandoning early once
/// it exceeds `limit`.
fn image_distance(a: &[f32], b: &[f32], shift: usize, limit: f32) -> f32 {
    let offset = shift * PK_BANDS;
    let total = a.len().max(b.len() + offset);
    let mut sum = 0.0;
    let mut at = 0;
    while at < total && sum < limit {
        let left = a.get(at..at + PK_BANDS);
        let right = at.checked_sub(offset).and_then(|i| b.get(i..i + PK_BANDS));
        sum += match (left, right) {
            (Some(l), Some(r)) => l.iter().zip(r).map(|(x, y)| (x - y) * (x - y)).sum(),
            (Some(v), None) | (None, Some(v)) => v.iter().map(|x| x * x).sum(),
            (None, None) => 0.0,
        };
        at += PK_BANDS;
    }
    sum
}

const GRID_BANDS: usize = 32;
/// Slice edges in ms from the onset. Roughly doubling, so the attack gets as
/// many numbers as the tail even though it is a hundred times shorter.
const GRID_EDGES: [f32; 9] = [0.0, 10.0, 25.0, 50.0, 100.0, 200.0, 400.0, 800.0, 1600.0];

/// Candidate index descriptor: an onset-anchored mel image resampled to eight
/// log-spaced time slices, 256 fixed dimensions. Fixed length means exact scan
/// is a flat dot-product loop, and each slice/band keeps its meaning, so
/// "attack" or "tail" emphasis is just a weight vector.
pub struct Grid {
    name: &'static str,
    bank: Filterbank,
    /// Levels this far below the loudest cell count as silence.
    floor_db: f32,
    /// Subtract the mean cell level, so a broadband offset costs nothing.
    centered: bool,
}

impl Grid {
    fn variant(name: &'static str, floor_db: f32, centered: bool) -> Self {
        Grid {
            name,
            bank: Filterbank::new(mel, GRID_BANDS, 40.0, 16_000.0, 4096),
            floor_db,
            centered,
        }
    }
    pub fn new() -> Self {
        Self::variant("grid-256", 60.0, false)
    }
    pub fn floor40() -> Self {
        Self::variant("grid-floor40", 40.0, false)
    }
    pub fn centered() -> Self {
        Self::variant("grid-centered", 60.0, true)
    }
}

impl Method for Grid {
    fn name(&self) -> &'static str {
        self.name
    }
    fn extract(&self, clip: &Clip) -> Vec<f32> {
        const HOP: usize = 128;
        let x = &clip.norm[..clip.norm.len().min((1.6 * SR) as usize)];
        let mut power = vec![0.0_f32; 8 * GRID_BANDS];
        let frames = power_frames(x, 1024, HOP, 4096);
        for (slice, edge) in GRID_EDGES.windows(2).enumerate() {
            let at = |ms: f32| (ms * SR / 1000.0 / HOP as f32).round() as usize;
            let (from, to) = (at(edge[0]), at(edge[1]));
            for f in frames.iter().take(to).skip(from) {
                for (b, p) in self.bank.apply(f).into_iter().enumerate() {
                    power[slice * GRID_BANDS + b] += p / (to - from) as f32;
                }
            }
        }
        // dB below the loudest cell, floored, mapped to [0, 1].
        let max = power.iter().fold(1e-12_f32, |m, v| m.max(*v));
        let mut cells: Vec<f32> = power
            .iter()
            .map(|p| (10.0 * (p / max).max(1e-12).log10() / self.floor_db + 1.0).max(0.0))
            .collect();
        if self.centered {
            let mean = cells.iter().sum::<f32>() / cells.len() as f32;
            cells.iter_mut().for_each(|c| *c -= mean);
        }
        cells
    }
    fn distance(&self, a: &[f32], b: &[f32]) -> f32 {
        euclid(a, b)
    }
}

/// Several methods' distances added after scaling each to a typical library
/// distance of 1. Weights are deliberately equal: nothing here is tuned.
pub struct Blend {
    name: &'static str,
    /// Each part with its feature width. The last part takes whatever is left,
    /// so it may have variable length.
    parts: Vec<(Box<dyn Method + Send>, usize)>,
    scale: Vec<f32>,
}

const GRID_DIMS: usize = 8 * GRID_BANDS;
const MFCC_DIMS: usize = 78;

impl Blend {
    /// Envelope from the grid, level-free timbre from the MFCCs.
    pub fn grid_mfcc() -> Self {
        Self::of(
            "blend-2",
            vec![
                (Box::new(Grid::floor40()), GRID_DIMS),
                (Box::new(Mfcc::new()), MFCC_DIMS),
            ],
        )
    }
    /// The same plus the fine-grained image, which is what survives noise.
    pub fn all_three() -> Self {
        Self::of(
            "blend-3",
            vec![
                (Box::new(Grid::floor40()), GRID_DIMS),
                (Box::new(Mfcc::new()), MFCC_DIMS),
                (Box::new(Pampalk::floor50()), 0),
            ],
        )
    }
    fn of(name: &'static str, parts: Vec<(Box<dyn Method + Send>, usize)>) -> Self {
        let scale = vec![1.0; parts.len()];
        Blend { name, parts, scale }
    }
    fn split<'a>(&self, mut v: &'a [f32]) -> Vec<&'a [f32]> {
        let last = self.parts.len() - 1;
        (0..=last)
            .map(|i| {
                let width = if i == last { v.len() } else { self.parts[i].1 };
                let (head, tail) = v.split_at(width);
                v = tail;
                head
            })
            .collect()
    }
}

impl Method for Blend {
    fn name(&self) -> &'static str {
        self.name
    }
    fn extract(&self, clip: &Clip) -> Vec<f32> {
        self.parts
            .iter()
            .flat_map(|(m, _)| m.extract(clip))
            .collect()
    }
    fn fit(&mut self, library: &[Vec<f32>]) {
        for i in 0..self.parts.len() {
            let own: Vec<Vec<f32>> = library.iter().map(|v| self.split(v)[i].to_vec()).collect();
            let part = &mut self.parts[i].0;
            part.fit(&own);
            // Mean distance over a fixed, reproducible set of distinct pairs.
            let mut rng = Rng::new(3);
            let (mut sum, mut pairs) = (0.0, 0.0);
            for _ in 0..1000 {
                let (a, b) = (rng.below(own.len()), rng.below(own.len()));
                if a != b {
                    sum += part.distance(&own[a], &own[b]);
                    pairs += 1.0;
                }
            }
            self.scale[i] = if sum > 0.0 { pairs / sum } else { 1.0 };
        }
    }
    fn distance(&self, a: &[f32], b: &[f32]) -> f32 {
        self.parts
            .iter()
            .zip(&self.scale)
            .zip(self.split(a).into_iter().zip(self.split(b)))
            .map(|(((m, _), s), (x, y))| s * m.distance(x, y))
            .sum()
    }
}

/// Every full-scan candidate, in report order.
pub fn all() -> Vec<Box<dyn Method>> {
    vec![
        Box::new(Today::default()),
        Box::new(Mpeg7),
        Box::new(Mfcc::new()),
        Box::new(Pampalk::new()),
        Box::new(Pampalk::floor50()),
        Box::new(Grid::new()),
        Box::new(Grid::floor40()),
        Box::new(Grid::centered()),
        Box::new(Blend::grid_mfcc()),
        Box::new(Blend::all_three()),
    ]
}

#[cfg(test)]
mod tests {
    use super::*;

    fn kick(hz: f32, decay: f32) -> Clip {
        Clip::new(
            (0..22_050)
                .map(|i| {
                    let t = i as f32 / SR;
                    let sweep = hz * (1.0 + 3.0 * (-t * 60.0).exp());
                    (std::f32::consts::TAU * sweep * t).sin() * (-t * decay).exp()
                })
                .collect(),
        )
    }

    #[test]
    fn distances_are_zero_to_self_and_symmetric() {
        let clips = [kick(50.0, 10.0), kick(60.0, 25.0), kick(90.0, 5.0)];
        for mut m in all() {
            let f: Vec<_> = clips.iter().map(|c| m.extract(c)).collect();
            m.fit(&f);
            assert_eq!(m.distance(&f[0], &f[0]), 0.0, "{}", m.name());
            let (ab, ba) = (m.distance(&f[0], &f[1]), m.distance(&f[1], &f[0]));
            assert!(ab > 0.0 && (ab - ba).abs() < 1e-3 * ab, "{}", m.name());
        }
    }

    #[test]
    fn leading_silence_and_gain_do_not_change_normalized_descriptors() {
        let a = kick(55.0, 12.0);
        let mut quiet = vec![0.0; 4000];
        quiet.extend(a.raw.iter().map(|v| v * 0.1));
        let b = Clip::new(quiet);
        for m in all().iter().filter(|m| m.name() != "punks-today") {
            let (x, y) = (m.extract(&a), m.extract(&b));
            assert!(
                euclid(&x, &y) < 0.02 * euclid(&x, &vec![0.0; x.len()]),
                "{}",
                m.name()
            );
        }
    }

    #[test]
    fn pampalk_alignment_absorbs_a_column_shift() {
        let m = Pampalk::new();
        let f = m.extract(&kick(50.0, 10.0));
        let mut late = vec![0.0; PK_BANDS * 3];
        late.extend_from_slice(&f);
        assert_eq!(m.distance(&f, &late), 0.0);
    }
}
