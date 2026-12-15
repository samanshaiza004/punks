//! Linda for JavaScript. This crate only translates: typed arrays in, plain
//! objects out, errors thrown. What the numbers mean is documented in Linda.
//!
//! Audio is copied into WebAssembly memory a block at a time, so a long song
//! costs no more memory here than a short one.

use js_sys::{Array, Float32Array, Object, Reflect};
use linda::{AudioView, Outcome};
use wasm_bindgen::prelude::*;

#[wasm_bindgen(typescript_custom_section)]
const TYPES: &str = r#"
/** A value that follows from the samples, or the reason there is none. */
export type Outcome<T> =
  | { status: "measured"; value: T }
  | { status: "not_applicable"; reason: "silent" | "too_long" | "not_stereo" };

/** Levels of everything a meter heard. See `LevelMeter`. */
export interface LevelReport {
  /** Frames measured, per channel. */
  frames: number;
  sampleRate: number;
  /** Largest sample in any channel, in dBFS. Not a true peak. */
  samplePeakDbfs: Outcome<number>;
  /** Mean over channels and time. A full-scale sine reads -3.01. Not a loudness. */
  rmsDbfs: Outcome<number>;
  /** Sample peak minus RMS. */
  crestDb: Outcome<number>;
  /** 0 for mono, 0.5 for unrelated channels, 1 for exact opposites. */
  sideEnergyFraction: Outcome<number>;
  /** The edges the meter was made with, in Hz. */
  bandEdgesHz: number[];
  /** Each band's share of the energy between the first and last edge. */
  bandShares: Outcome<number[]>;
}
"#;

#[wasm_bindgen]
extern "C" {
    #[wasm_bindgen(typescript_type = "LevelReport")]
    pub type LevelReport;
    #[wasm_bindgen(typescript_type = "Float32Array[]")]
    pub type Channels;
}

fn thrown(e: impl std::fmt::Display) -> JsError {
    JsError::new(&format!("linda: {e}"))
}

/// The version of the library behind these bindings.
#[wasm_bindgen]
pub fn version() -> String {
    env!("CARGO_PKG_VERSION").into()
}

/// Frames copied at a time.
const BLOCK: usize = 16_384;

/// Channel arrays from JavaScript, checked to be equally long.
fn channels(list: &Channels) -> Result<Vec<Float32Array>, JsError> {
    let all: Vec<Float32Array> = Array::from(list)
        .iter()
        .map(|c| c.dyn_into::<Float32Array>())
        .collect::<Result<_, _>>()
        .map_err(|_| thrown("channels must be Float32Arrays"))?;
    if all.windows(2).any(|w| w[0].length() != w[1].length()) {
        return Err(thrown("channels differ in length"));
    }
    Ok(all)
}

/// Measures level, dynamics, stereo and frequency balance of regions of audio.
/// Call `free()` when done with it.
#[wasm_bindgen]
pub struct LevelMeter {
    meter: linda::LevelMeter,
    sample_rate: u32,
    blocks: Vec<Vec<f32>>,
}

#[wasm_bindgen]
impl LevelMeter {
    /// `bandEdgesHz` must rise: each neighbouring pair is a band. Pass an empty
    /// array to skip frequency analysis.
    #[wasm_bindgen(constructor)]
    pub fn new(
        #[wasm_bindgen(js_name = sampleRate)] sample_rate: u32,
        channels: u16,
        #[wasm_bindgen(js_name = bandEdgesHz)] band_edges_hz: &[f32],
    ) -> Result<LevelMeter, JsError> {
        Ok(LevelMeter {
            meter: linda::LevelMeter::new(sample_rate, channels, band_edges_hz).map_err(thrown)?,
            sample_rate,
            blocks: vec![vec![0.0; BLOCK]; channels as usize],
        })
    }

    /// Measure frames `start` up to but not including `end` of whole recordings,
    /// one array per channel, and forget everything heard before.
    #[wasm_bindgen(js_name = measureRegion)]
    pub fn measure_region(
        &mut self,
        #[wasm_bindgen(js_name = channelData)] channel_data: &Channels,
        start: u32,
        end: u32,
    ) -> Result<Levels, JsError> {
        let data = channels(channel_data)?;
        if data.len() != self.blocks.len() {
            return Err(thrown("the meter was made for another number of channels"));
        }
        if start > end || end > data[0].length() {
            return Err(thrown("the region is outside the audio"));
        }
        self.meter.take();
        let mut at = start;
        while at < end {
            let next = end.min(at + BLOCK as u32);
            let frames = (next - at) as usize;
            for (block, channel) in self.blocks.iter_mut().zip(&data) {
                channel.subarray(at, next).copy_to(&mut block[..frames]);
            }
            let views: Vec<&[f32]> = self.blocks.iter().map(|b| &b[..frames]).collect();
            let audio = AudioView::planar(&views, self.sample_rate).map_err(thrown)?;
            self.meter.push(&audio).map_err(thrown)?;
            at = next;
        }
        Ok(Levels(self.meter.take()))
    }
}

/// Levels of one or more regions. Call `free()` when done with it.
#[wasm_bindgen]
pub struct Levels(linda::Levels);

#[wasm_bindgen]
impl Levels {
    /// Add another region, as if both had been measured together.
    pub fn merge(&mut self, other: &Levels) -> Result<(), JsError> {
        self.0.merge(&other.0).map_err(thrown)
    }

    /// A separate copy to merge into.
    #[wasm_bindgen(js_name = clone)]
    pub fn duplicate(&self) -> Levels {
        Levels(self.0.clone())
    }

    /// Everything, as a plain object.
    pub fn report(&self) -> LevelReport {
        let l = &self.0;
        let list = |v: Vec<f64>| JsValue::from(v.into_iter().map(JsValue::from).collect::<Array>());
        let edges = l.band_edges().iter().map(|e| *e as f64).collect();
        object(&[
            ("frames", (l.frames() as f64).into()),
            ("sampleRate", l.sample_rate().into()),
            (
                "samplePeakDbfs",
                outcome(l.sample_peak_dbfs(), JsValue::from),
            ),
            ("rmsDbfs", outcome(l.rms_dbfs(), JsValue::from)),
            ("crestDb", outcome(l.crest_db(), JsValue::from)),
            (
                "sideEnergyFraction",
                outcome(l.side_energy_fraction(), JsValue::from),
            ),
            ("bandEdgesHz", list(edges)),
            ("bandShares", outcome(l.band_shares(), list)),
        ])
        .unchecked_into()
    }
}

fn object(fields: &[(&str, JsValue)]) -> Object {
    let out = Object::new();
    for (name, value) in fields {
        Reflect::set(&out, &JsValue::from(*name), value).expect("a new object takes any field");
    }
    out
}

fn outcome<T>(o: Outcome<T>, value: impl Fn(T) -> JsValue) -> JsValue {
    match o {
        Outcome::Measured(v) => {
            object(&[("status", "measured".into()), ("value", value(v))]).into()
        }
        Outcome::NotApplicable(why) => object(&[
            ("status", "not_applicable".into()),
            ("reason", why.to_string().into()),
        ])
        .into(),
    }
}

#[cfg(feature = "similarity")]
mod similarity {
    use super::*;
    use linda::{Analyzer, Focus, Profile, Representation};

    fn profile(id: u32) -> Result<Profile, JsError> {
        Profile::from_id(id).ok_or_else(|| thrown(format!("there is no profile {id}")))
    }

    /// Encodes short sounds for comparison. Experimental, like every profile.
    /// Call `free()` when done with it.
    #[wasm_bindgen]
    pub struct SoundEncoder(Analyzer);

    #[wasm_bindgen]
    impl SoundEncoder {
        #[wasm_bindgen(constructor)]
        #[allow(clippy::new_without_default)]
        pub fn new() -> SoundEncoder {
            SoundEncoder(Analyzer::new())
        }

        /// The stored form of a sound under a profile. Keep the profile id with
        /// it. Copies the whole sound into WebAssembly memory.
        pub fn represent(
            &self,
            #[wasm_bindgen(js_name = channelData)] channel_data: &Channels,
            #[wasm_bindgen(js_name = sampleRate)] sample_rate: u32,
            #[wasm_bindgen(js_name = profileId)] profile_id: u32,
        ) -> Result<Vec<u8>, JsError> {
            let data: Vec<Vec<f32>> = channels(channel_data)?
                .iter()
                .map(Float32Array::to_vec)
                .collect();
            let views: Vec<&[f32]> = data.iter().map(Vec::as_slice).collect();
            let audio = AudioView::planar(&views, sample_rate).map_err(thrown)?;
            let sound = self.0.represent(&audio, profile(profile_id)?);
            Ok(sound.map_err(thrown)?.as_bytes().to_vec())
        }
    }

    /// How far apart two stored sounds are: 0 is identical, about 1 is usual for
    /// unrelated ones. `focus` is "whole", "attack" or "tail".
    #[wasm_bindgen(js_name = compareSounds)]
    pub fn compare_sounds(
        #[wasm_bindgen(js_name = profileId)] profile_id: u32,
        a: Vec<u8>,
        b: Vec<u8>,
        focus: &str,
    ) -> Result<f32, JsError> {
        let focus = match focus {
            "whole" => Focus::Whole,
            "attack" => Focus::Attack,
            "tail" => Focus::Tail,
            other => return Err(thrown(format!("there is no focus {other}"))),
        };
        let p = profile(profile_id)?;
        let stored = |bytes| Representation::from_bytes(p, bytes).map_err(thrown);
        let compared = stored(a)?.compare(&stored(b)?, focus);
        Ok(compared.map_err(thrown)?.distance)
    }
}
