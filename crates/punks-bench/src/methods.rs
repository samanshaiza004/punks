//! The representations under comparison. Each turns one clip into numbers and
//! measures the distance between two of them; `engine.rs` combines them into
//! complete search systems. All are private to this crate: M0 exists to choose,
//! and only winners get promoted.
//!
//! The grid and image recipes live in Linda. What is here varies them.

use linda::recipe;

use crate::dsp::{dct, mel, peak, power_frames, sounding, squared, Filterbank, SR};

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
        let norm = if p > 0.0 {
            raw[sounding(&raw)].iter().map(|v| v / p).collect()
        } else {
            raw.clone()
        };
        Clip { raw, norm }
    }
}

/// The part of a sound a search is about.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Focus {
    Attack,
    Tail,
}

/// Where the attack ends and the tail begins, in ms from the onset.
pub const ATTACK_MS: f32 = 50.0;

pub trait Method: Sync {
    fn name(&self) -> &'static str;
    fn extract(&self, clip: &Clip) -> Vec<f32>;
    /// Learn per-dimension scaling from the indexed library, if any is needed.
    fn fit(&mut self, _library: &[Vec<f32>]) {}
    fn distance(&self, a: &[f32], b: &[f32]) -> f32;
    /// The same distance, or anything greater than `limit` once the true value
    /// is known to exceed it.
    fn distance_within(&self, a: &[f32], b: &[f32], _limit: f32) -> f32 {
        self.distance(a, b)
    }
    /// Distance over one part of the sound, if the stored numbers allow it.
    fn focused(&self, _a: &[f32], _b: &[f32], _focus: Focus) -> Option<f32> {
        None
    }
    /// Bytes needed to store one value.
    fn value_bytes(&self) -> usize {
        4
    }
}

fn euclid(a: &[f32], b: &[f32]) -> f32 {
    squared(a, b).sqrt()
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

/// Linda's auditory image with its parameters open. Variants shrink it, since
/// storing the original whole costs about 20 KB a sample.
pub struct Image {
    name: &'static str,
    recipe: recipe::Image,
    /// Round each level to one of 256, as a byte would store it.
    bytes: bool,
}

impl Image {
    /// The paper's recipe, keeping everything above 16-bit silence.
    pub fn pampalk() -> Self {
        Self::variant("image-floor96", 72, 512, 96.0, false)
    }
    pub fn floor50() -> Self {
        Self::variant("image-floor50", 72, 512, 50.0, false)
    }
    pub fn floor50_u8() -> Self {
        Self::variant("image-u8", 72, 512, 50.0, true)
    }
    /// Half the bands and a quarter of the frames, one byte each.
    pub fn lite() -> Self {
        Self::variant("image-lite", 36, 2048, 50.0, true)
    }
    fn variant(name: &'static str, bands: usize, hop: usize, range_db: f32, bytes: bool) -> Self {
        Image {
            name,
            bytes,
            recipe: recipe::Image::new(bands, hop, range_db),
        }
    }

    /// Squared distance with `b` delayed by `shift` columns, abandoned once it
    /// exceeds `limit`.
    fn shifted(&self, a: &[f32], b: &[f32], shift: usize, limit: f32) -> f32 {
        let bands = self.recipe.bands;
        let offset = shift * bands;
        let total = a.len().max(b.len() + offset);
        let energy = |v: &[f32]| v.iter().map(|x| x * x).sum::<f32>();
        let mut sum = 0.0;
        let mut at = 0;
        while at < total && sum <= limit {
            let left = a.get(at..at + bands);
            let right = at.checked_sub(offset).and_then(|i| b.get(i..i + bands));
            sum += match (left, right) {
                (Some(l), Some(r)) => squared(l, r),
                (Some(v), None) | (None, Some(v)) => energy(v),
                (None, None) => 0.0,
            };
            at += bands;
        }
        sum
    }
}

impl Method for Image {
    fn name(&self) -> &'static str {
        self.name
    }
    fn extract(&self, clip: &Clip) -> Vec<f32> {
        let levels = self.recipe.levels(&clip.norm);
        if self.bytes {
            rounded(&levels, self.recipe.range_db)
        } else {
            levels
        }
    }
    fn distance(&self, a: &[f32], b: &[f32]) -> f32 {
        self.distance_within(a, b, f32::INFINITY)
    }
    fn distance_within(&self, a: &[f32], b: &[f32], limit: f32) -> f32 {
        // A little slack, so rounding cannot abandon an exact tie.
        let mut best = limit * limit * (1.0 + 1e-5) + 1e-12;
        for shift in 0..=self.recipe.max_shift() {
            best = best.min(self.shifted(a, b, shift, best));
            if shift > 0 {
                best = best.min(self.shifted(b, a, shift, best));
            }
        }
        best.sqrt()
    }
    fn value_bytes(&self) -> usize {
        if self.bytes {
            1
        } else {
            4
        }
    }
}

/// Linda's grid with its parameters open.
pub struct Grid {
    name: &'static str,
    recipe: recipe::Grid,
    /// Subtract the mean cell level, so a broadband offset costs nothing.
    centered: bool,
    /// Round each level to one of 256, as a byte would store it.
    bytes: bool,
}

/// What a level becomes after a trip through one byte.
fn rounded(levels: &[f32], top: f32) -> Vec<f32> {
    recipe::to_bytes(levels, top)
        .into_iter()
        .map(|b| b as f32 * top / 255.0)
        .collect()
}

impl Grid {
    fn variant(name: &'static str, floor_db: f32, centered: bool) -> Self {
        Grid {
            name,
            recipe: recipe::Grid::new(floor_db),
            centered,
            bytes: false,
        }
    }
    pub fn floor60() -> Self {
        Self::variant("grid-floor60", 60.0, false)
    }
    pub fn floor40() -> Self {
        Self::variant("grid-floor40", 40.0, false)
    }
    pub fn floor40_u8() -> Self {
        Grid {
            bytes: true,
            ..Self::variant("grid-u8", 40.0, false)
        }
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
        let mut cells = self.recipe.levels(&clip.norm);
        if self.centered {
            let mean = cells.iter().sum::<f32>() / cells.len() as f32;
            cells.iter_mut().for_each(|c| *c -= mean);
        }
        if self.bytes {
            cells = rounded(&cells, 1.0);
        }
        cells
    }
    fn distance(&self, a: &[f32], b: &[f32]) -> f32 {
        euclid(a, b)
    }
    fn focused(&self, a: &[f32], b: &[f32], focus: Focus) -> Option<f32> {
        let cells = match focus {
            Focus::Attack => 0..recipe::Grid::TAIL,
            Focus::Tail => recipe::Grid::TAIL..a.len(),
        };
        Some(euclid(&a[cells.clone()], &b[cells]))
    }
    fn value_bytes(&self) -> usize {
        if self.bytes {
            1
        } else {
            4
        }
    }
}

/// Every representation, by the name systems refer to it with.
pub fn all() -> Vec<Box<dyn Method + Send>> {
    vec![
        Box::new(Today::default()),
        Box::new(Mpeg7),
        Box::new(Mfcc::new()),
        Box::new(Image::pampalk()),
        Box::new(Image::floor50()),
        Box::new(Image::floor50_u8()),
        Box::new(Image::lite()),
        Box::new(Grid::floor60()),
        Box::new(Grid::floor40()),
        Box::new(Grid::floor40_u8()),
        Box::new(Grid::centered()),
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
    fn image_alignment_absorbs_a_column_shift() {
        let m = Image::pampalk();
        let f = m.extract(&kick(50.0, 10.0));
        let mut late = vec![0.0; m.recipe.bands * 3];
        late.extend_from_slice(&f);
        assert_eq!(m.distance(&f, &late), 0.0);
    }

    #[test]
    fn a_limit_never_hides_a_closer_sound_or_invents_one() {
        let m = Image::floor50();
        let clips = [kick(50.0, 10.0), kick(51.0, 11.0), kick(90.0, 25.0)];
        let f: Vec<_> = clips.iter().map(|c| m.extract(c)).collect();
        let (near, far) = (m.distance(&f[0], &f[1]), m.distance(&f[0], &f[2]));
        assert!(near < far);
        assert_eq!(m.distance_within(&f[0], &f[1], near), near);
        assert_eq!(m.distance_within(&f[0], &f[1], far), near);
        assert!(m.distance_within(&f[0], &f[2], near) > near);
    }

    #[test]
    fn focus_ignores_the_other_part() {
        let m = Grid::floor40();
        let (a, mut b) = (m.extract(&kick(50.0, 10.0)), m.extract(&kick(50.0, 10.0)));
        b[255] += 1.0;
        assert_eq!(m.focused(&a, &b, Focus::Attack), Some(0.0));
        assert_eq!(m.focused(&a, &b, Focus::Tail), Some(1.0));
        b[0] += 1.0;
        assert_eq!(m.focused(&a, &b, Focus::Attack), Some(1.0));
    }
}
