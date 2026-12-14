//! Explicit, reproducible corpora. A corpus is a manifest the user builds from
//! named folders; nothing is harvested implicitly, and the manifest (which holds
//! local paths) stays out of the repository.

use std::collections::HashSet;
use std::path::{Path, PathBuf};

use punks_audio::{decode_file, run_all, AnalysisContext, AudioBuffer};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::dsp::{resample, SR};
use crate::methods::Clip;

#[derive(Clone, Serialize, Deserialize)]
pub struct Entry {
    pub path: PathBuf,
    /// Origin of the sample: the root folder it was found under.
    pub pack: String,
    /// Instrument, when the file or folder name states exactly one.
    pub class: Option<String>,
    pub seconds: f32,
    /// Hash of decoded PCM, so renamed copies are still duplicates.
    pub pcm_sha256: String,
    pub split: Split,
}

#[derive(Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Debug)]
#[serde(rename_all = "lowercase")]
pub enum Split {
    Dev,
    Holdout,
}

pub fn load_mono(path: &Path) -> Result<Vec<f32>, String> {
    let audio = decode_file(path).map_err(|e| e.to_string())?;
    let ch = audio.channels.max(1) as usize;
    let mono: Vec<f32> = audio
        .interleaved
        .chunks_exact(ch)
        .map(|f| f.iter().sum::<f32>() / ch as f32)
        .collect();
    Ok(resample(&mono, audio.sample_rate as f64 / SR as f64))
}

/// A folder of packs: each subfolder is its own pack, loose files share one.
pub fn packs_in(library: &Path) -> Result<Vec<(PathBuf, String)>, String> {
    let read = std::fs::read_dir(library).map_err(|e| format!("{}: {e}", library.display()))?;
    let loose = pack_name(library);
    Ok(read
        .flatten()
        .map(|e| e.path())
        .map(|p| {
            let pack = if p.is_dir() {
                pack_name(&p)
            } else {
                loose.clone()
            };
            (p, pack)
        })
        .collect())
}

pub fn pack_name(root: &Path) -> String {
    root.file_name()
        .map_or_else(|| "root".into(), |n| n.to_string_lossy().into_owned())
}

/// Scan `(root, pack)` pairs into a manifest, dropping exact PCM duplicates, silence and
/// anything whose sounding part falls outside `seconds`. The lower bound matters:
/// packs ship millisecond clicks, meant for layering, under names like "kick". `holdout` is the fraction of packs, not
/// files, reserved for final evaluation: splitting within a pack would leak
/// near-identical siblings across the line.
pub fn build(
    roots: &[(PathBuf, String)],
    lengths: std::ops::RangeInclusive<f32>,
    holdout: f32,
) -> Vec<Entry> {
    let mut files = Vec::new();
    for (root, pack) in roots {
        walk(root, pack, &mut files);
    }
    eprintln!("{} audio files under {} roots", files.len(), roots.len());
    files.sort();
    let mut seen = HashSet::new();
    let mut entries = Vec::new();
    let (mut failed, mut length, mut duplicate) = (0, 0, 0);
    for (path, pack) in files {
        let x = match load_mono(&path) {
            Ok(x) if x.iter().any(|v| v.abs() > 1e-4) => x,
            Ok(_) => continue,
            Err(e) => {
                eprintln!("skip {}: {e}", path.display());
                failed += 1;
                continue;
            }
        };
        let seconds = x.len() as f32 / SR;
        let sounding = Clip::new(x.clone()).norm.len() as f32 / SR;
        if !lengths.contains(&sounding) {
            length += 1;
            continue;
        }
        let mut hash = Sha256::new();
        for v in &x {
            hash.update(v.to_le_bytes());
        }
        let pcm_sha256 = format!("{:x}", hash.finalize());
        if !seen.insert(pcm_sha256.clone()) {
            duplicate += 1;
            continue;
        }
        let pack_hash = Sha256::digest(pack.as_bytes());
        let split = if (pack_hash[0] as f32) < holdout * 256.0 {
            Split::Holdout
        } else {
            Split::Dev
        };
        entries.push(Entry {
            class: class_of(&path),
            path,
            pack,
            seconds,
            pcm_sha256,
            split,
        });
    }
    eprintln!(
        "kept {}; skipped {length} outside the length limits, {duplicate} duplicate, {failed} undecodable",
        entries.len()
    );
    entries
}

fn walk(path: &Path, pack: &str, out: &mut Vec<(PathBuf, String)>) {
    // macOS archives carry "._name.wav" resource forks that are not audio.
    let hidden = |n: &std::ffi::OsStr| n.to_string_lossy().starts_with('.');
    if path.file_name().is_some_and(hidden) {
        return;
    }
    if path.is_dir() {
        for entry in std::fs::read_dir(path).into_iter().flatten().flatten() {
            walk(&entry.path(), pack, out);
        }
    } else if path.extension().is_some_and(|e| {
        ["wav", "flac", "mp3", "ogg", "aif", "aiff"]
            .iter()
            .any(|k| e.eq_ignore_ascii_case(k))
    }) {
        out.push((path.to_owned(), pack.to_owned()));
    }
}

/// Use Punks' own filename parser on the file name, then on the parent folder.
/// A name that states two instruments ("claps n snares") states none.
fn class_of(path: &Path) -> Option<String> {
    let from = |name: &str| -> Option<String> {
        let mut found: Vec<String> = name
            .split(|c: char| !c.is_alphanumeric())
            .filter_map(|t| {
                let singular = t.strip_suffix('s').unwrap_or(t);
                instrument(t).or_else(|| instrument(singular))
            })
            .collect();
        found.sort();
        found.dedup();
        (found.len() == 1).then(|| found.remove(0))
    };
    from(&path.file_stem()?.to_string_lossy())
        .or_else(|| from(&path.parent()?.file_name()?.to_string_lossy()))
}

fn instrument(token: &str) -> Option<String> {
    run_all(&AnalysisContext {
        audio: AudioBuffer::new(&[], SR as u32, 1),
        source_duration: std::time::Duration::ZERO,
        file_stem: token,
    })
    .instrument
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn library_subfolders_become_packs() {
        let dir = std::env::temp_dir().join(format!("punks-bench-{}", std::process::id()));
        std::fs::create_dir_all(dir.join("KitA/kicks")).unwrap();
        for f in ["KitA/kicks/a.wav", "KitA/._a.wav", "loose.WAV", "notes.txt"] {
            std::fs::write(dir.join(f), b"").unwrap();
        }
        let mut found = Vec::new();
        for (root, pack) in packs_in(&dir).unwrap() {
            walk(&root, &pack, &mut found);
        }
        let mut packs: Vec<_> = found.into_iter().map(|(_, p)| p).collect();
        packs.sort();
        let loose = pack_name(&dir);
        std::fs::remove_dir_all(&dir).unwrap();
        assert_eq!(packs, ["KitA".to_owned(), loose]);
    }

    #[test]
    fn class_comes_from_file_then_folder_and_rejects_ambiguity() {
        let class = |p: &str| class_of(Path::new(p));
        assert_eq!(class("/a/stuff/MO_kick_01.wav").as_deref(), Some("kick"));
        assert_eq!(class("/a/kicks/Beuh.wav").as_deref(), Some("kick"));
        assert_eq!(class("/a/claps n snares/Cah.wav"), None);
        assert_eq!(class("/a/stuff/thing.wav"), None);
    }
}
