//! Search by sound. Punks owns finding, decoding, storing and ranking; Linda
//! owns what is stored and what "close" means.
//!
//! Experimental: which methods stay, and what they are called, depends on
//! listening tests. See `docs/similarity-m0.md`.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::fmt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};

use linda::{Analyzer, AudioView, Focus, Profile, Representation};
use punks_audio::{decode_file, decode_window, instrument_from_path, DecodedAudio};
use punks_library::{
    content_hash, scan_files_cancellable, AssetContent, Fact, Known, Library, LibraryError,
    Outcome, ScanSummary, Shape, SimilarityStore, SoundRecord,
};
use serde::{Deserialize, Serialize};

use crate::shape;

mod cases;

pub use cases::{replay, Case, Cases, Label, Replayed};

/// Raise when decoding gains a format, so that skipped files get another try.
const GENERATION: u32 = 1;

/// How to compare sounds.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum SearchMethod {
    /// About 1 KB a sound. Can look at only the attack or only the tail.
    Compact,
    /// About 6 KB a sound. Copes best with other sounds in the background.
    Auditory,
}

impl SearchMethod {
    pub const ALL: [SearchMethod; 2] = [SearchMethod::Compact, SearchMethod::Auditory];

    pub fn name(self) -> &'static str {
        match self {
            SearchMethod::Compact => "compact",
            SearchMethod::Auditory => "auditory",
        }
    }

    pub fn profile(self) -> Profile {
        match self {
            SearchMethod::Compact => Profile::ONE_SHOT_COMPACT,
            SearchMethod::Auditory => Profile::ONE_SHOT_AUDITORY,
        }
    }
}

/// Which part of the sounds has to match.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum MatchPart {
    #[default]
    All,
    Attack,
    Tail,
}

impl From<MatchPart> for Focus {
    fn from(part: MatchPart) -> Focus {
        match part {
            MatchPart::All => Focus::Whole,
            MatchPart::Attack => Focus::Attack,
            MatchPart::Tail => Focus::Tail,
        }
    }
}

#[derive(Debug)]
pub enum SimilarityError {
    Library(LibraryError),
    /// The query file could not be read or decoded.
    Query(String),
    /// The query lasts longer than a one-shot can.
    TooLong(PathBuf),
    /// No index exists, or it lacks the method asked for.
    NotIndexed(PathBuf),
    Cancelled,
}

impl fmt::Display for SimilarityError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            SimilarityError::Library(e) => e.fmt(f),
            SimilarityError::Query(e) => f.write_str(e),
            SimilarityError::TooLong(path) => write!(
                f,
                "{}: longer than {} seconds; choose the sound inside it with a start and a duration",
                path.display(),
                linda::MAX_SECONDS
            ),
            SimilarityError::NotIndexed(root) => {
                write!(f, "{} has not been indexed yet", root.display())
            }
            SimilarityError::Cancelled => f.write_str("cancelled"),
        }
    }
}

impl std::error::Error for SimilarityError {}

impl From<LibraryError> for SimilarityError {
    fn from(e: LibraryError) -> Self {
        SimilarityError::Library(e)
    }
}

/// `(0..n).map(f)` over every core, in order. Items are claimed one at a time,
/// so uneven work balances and disk reads stay near index order.
pub fn parallel<T: Send>(n: usize, f: impl Fn(usize) -> T + Sync) -> Vec<T> {
    let workers = std::thread::available_parallelism().map_or(4, |p| p.get());
    let next = AtomicUsize::new(0);
    let mut done: Vec<(usize, T)> = std::thread::scope(|s| {
        let handles: Vec<_> = (0..workers.min(n))
            .map(|_| {
                s.spawn(|| {
                    let mut own = Vec::new();
                    loop {
                        let i = next.fetch_add(1, Ordering::Relaxed);
                        if i >= n {
                            return own;
                        }
                        own.push((i, f(i)));
                    }
                })
            })
            .collect();
        handles
            .into_iter()
            .flat_map(|h| h.join().expect("a worker panicked"))
            .collect()
    });
    done.sort_unstable_by_key(|(i, _)| *i);
    done.into_iter().map(|(_, v)| v).collect()
}

#[derive(Clone, Copy, Debug)]
pub enum Progress {
    /// Comparing the folder with the library.
    Scanning,
    Analyzing {
        done: usize,
        total: usize,
    },
}

/// What an indexing run found. `skipped` and `failed` cover the whole library,
/// not only this run, so a gap in the index is never silent.
#[derive(Debug, Serialize)]
pub struct IndexReport {
    pub files: usize,
    /// Distinct sounds that can be searched. Copies count once.
    pub sounds: usize,
    /// Sounds analyzed by this run.
    pub analyzed: usize,
    /// Reason -> files, for files that decode but are not one-shots.
    pub skipped: BTreeMap<String, usize>,
    /// Files that could not be decoded, and why.
    pub failed: Vec<(PathBuf, String)>,
    pub seconds: f32,
}

/// Bring the library at `root` and its search index up to date, creating either
/// if needed. Only new and changed contents are analyzed, and work is saved as
/// it goes, so an interrupted run picks up where it stopped.
pub fn index(
    root: &Path,
    progress: &mut dyn FnMut(Progress),
    cancelled: &(dyn Fn() -> bool + Sync),
) -> Result<(ScanSummary, IndexReport), SimilarityError> {
    let start = Instant::now();
    let stop = |e: LibraryError| match cancelled() {
        true => SimilarityError::Cancelled,
        false => SimilarityError::Library(e),
    };
    progress(Progress::Scanning);
    let mut library = if Library::exists(root) {
        Library::open(root)?
    } else {
        Library::create(root)?
    };
    let files = scan_files_cancellable(root, cancelled).map_err(stop)?;
    let summary = library
        .reconcile_cancellable(&files, |_| {}, cancelled)
        .map_err(stop)?;
    let contents = library.contents()?;
    drop(library);

    let mut store = SimilarityStore::open(root)?;
    let wanted: Vec<u32> = Profile::ALL.iter().map(|p| p.id()).collect();
    store.retain_profiles(&wanted)?;
    let known = store.known(GENERATION)?;
    let complete = |hash: &str| {
        let have = known.profiles.get(hash);
        have.is_some_and(|h| wanted.iter().all(|p| h.contains(p)))
            || known.skipped.contains_key(hash)
    };
    // One file per content, in path order, which is kind to hard disks.
    let mut seen = HashSet::new();
    let todo: Vec<&AssetContent> = contents
        .iter()
        .filter(|a| !complete(&a.content_hash) && seen.insert(a.content_hash.as_str()))
        .collect();
    let linda = Analyzer::new();
    const BATCH: usize = 512;
    for (n, batch) in todo.chunks(BATCH).enumerate() {
        progress(Progress::Analyzing {
            done: n * BATCH,
            total: todo.len(),
        });
        if cancelled() {
            return Err(SimilarityError::Cancelled);
        }
        let records = parallel(batch.len(), |i| {
            let (outcome, shape) = analyze(&linda, batch[i]);
            SoundRecord {
                content_hash: batch[i].content_hash.clone(),
                outcome,
                shape,
            }
        });
        store.store(&records, GENERATION)?;
    }
    progress(Progress::Analyzing {
        done: todo.len(),
        total: todo.len(),
    });

    let held = Held::of(&contents, &store.known(GENERATION)?);
    let report = IndexReport {
        files: contents.len(),
        sounds: held.sounds,
        analyzed: todo.len(),
        skipped: held.skipped,
        failed: held.failed,
        seconds: start.elapsed().as_secs_f32(),
    };
    Ok((summary, report))
}

/// What the index at `root` holds and what it left out, as [`index`] last
/// reported it. Opens no sound, but reads the whole index.
pub fn report(root: &Path) -> Result<IndexReport, SimilarityError> {
    if !SimilarityStore::exists(root) {
        return Err(SimilarityError::NotIndexed(root.to_path_buf()));
    }
    let contents = Library::open(root)?.contents()?;
    let held = Held::of(&contents, &SimilarityStore::open(root)?.known(GENERATION)?);
    Ok(IndexReport {
        files: contents.len(),
        sounds: held.sounds,
        analyzed: 0,
        skipped: held.skipped,
        failed: held.failed,
        seconds: 0.0,
    })
}

/// What the index holds of a library's files.
struct Held {
    sounds: usize,
    skipped: BTreeMap<String, usize>,
    failed: Vec<(PathBuf, String)>,
}

impl Held {
    fn of(contents: &[AssetContent], known: &Known) -> Held {
        let mut skipped: BTreeMap<String, usize> = BTreeMap::new();
        let mut failed = Vec::new();
        for asset in contents {
            if let Some(why) = known.skipped.get(&asset.content_hash) {
                match why.strip_prefix(UNDECODABLE) {
                    Some(error) => failed.push((asset.path.clone(), error.to_owned())),
                    None => *skipped.entry(why.clone()).or_default() += 1,
                }
            }
        }
        let present: HashSet<&str> = contents.iter().map(|a| a.content_hash.as_str()).collect();
        let searchable = present.iter().filter(|h| known.profiles.contains_key(**h));
        Held {
            sounds: searchable.count(),
            skipped,
            failed,
        }
    }
}

/// Files on disk that a library's search index does not reflect. [`index`]
/// brings it up to date.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize)]
pub struct Stale {
    /// Files the index has nothing for.
    pub new: usize,
    /// Files whose size or time differs from what the library recorded. One
    /// that the library has since rescanned counts as new.
    pub changed: usize,
    /// Files the library still lists that are gone.
    pub removed: usize,
}

impl Stale {
    pub fn total(&self) -> usize {
        self.new + self.changed + self.removed
    }
}

/// Compare the folder with its index. Lists the files and reads the databases,
/// but opens no sound, so it is cheap next to [`index`].
pub fn stale(root: &Path, cancelled: &(dyn Fn() -> bool + Sync)) -> Result<Stale, SimilarityError> {
    if !SimilarityStore::exists(root) {
        return Err(SimilarityError::NotIndexed(root.to_path_buf()));
    }
    let library = Library::open(root)?;
    let indexed = SimilarityStore::open(root)?.hashes(GENERATION)?;
    let hashes: HashMap<PathBuf, String> = library
        .contents()?
        .into_iter()
        .map(|a| (a.path, a.content_hash))
        .collect();
    let mut listed: HashMap<PathBuf, (u64, i64)> = library
        .list_assets()?
        .into_iter()
        .map(|a| (root.join(a.relative_path), (a.size, a.mtime_ms)))
        .collect();
    let mut stale = Stale::default();
    for file in scan_files_cancellable(root, cancelled)? {
        let path = root.join(file.relative_path);
        match listed.remove(&path) {
            None => stale.new += 1,
            Some(seen) if seen != (file.size, file.mtime_ms) => stale.changed += 1,
            Some(_) if hashes.get(&path).is_some_and(|h| indexed.contains(h)) => {}
            Some(_) => stale.new += 1,
        }
    }
    stale.removed = listed.len();
    Ok(stale)
}

/// What a library's index holds and how far behind the folder it is.
#[derive(Debug, Serialize)]
pub struct IndexStatus {
    /// Files the library lists.
    pub files: usize,
    /// Distinct sounds that can be searched.
    pub sounds: usize,
    pub skipped: BTreeMap<String, usize>,
    pub failed: Vec<(PathBuf, String)>,
    pub stale: Stale,
    /// Size of the search data on disk.
    pub index_bytes: u64,
}

/// [`stale`] plus what was left out. Reads the whole index, so not for opening.
pub fn status(root: &Path) -> Result<IndexStatus, SimilarityError> {
    let stale = stale(root, &|| false)?;
    let contents = Library::open(root)?.contents()?;
    let held = Held::of(&contents, &SimilarityStore::open(root)?.known(GENERATION)?);
    let data = SimilarityStore::path(root);
    let size = |p: &Path| std::fs::metadata(p).map_or(0, |m| m.len());
    Ok(IndexStatus {
        files: contents.len(),
        sounds: held.sounds,
        skipped: held.skipped,
        failed: held.failed,
        stale,
        index_bytes: size(&data) + size(&data.with_extension("db-wal")),
    })
}

const UNDECODABLE: &str = "error: ";
const TOO_LONG: &str = "too_long";

fn analyze(linda: &Analyzer, asset: &AssetContent) -> (Outcome, Option<Shape>) {
    if too_big(asset) {
        return (Outcome::Skipped(TOO_LONG.into()), None);
    }
    let audio = match decode_file(&asset.path) {
        Ok(audio) => audio,
        Err(e) => {
            let path = format!("{:?}: ", asset.path);
            let why = e.to_string().replace(&path, "");
            return (Outcome::Skipped(format!("{UNDECODABLE}{why}")), None);
        }
    };
    let represented = AudioView::interleaved(&audio.interleaved, audio.channels, audio.sample_rate)
        .and_then(|view| {
            let all = linda.represent_all(&view, &Profile::ALL)?;
            Ok((linda::measure(&view), all))
        });
    let outcome = match represented {
        Ok((measured, all)) => Outcome::Indexed {
            active_ms: active_ms(&measured).unwrap_or(0.0),
            representations: all
                .iter()
                .map(|r| (r.profile().id(), r.as_bytes().to_vec()))
                .collect(),
        },
        Err(linda::Error::NotApplicable(reason)) => Outcome::Skipped(reason.to_string()),
        Err(e) => Outcome::Skipped(format!("{UNDECODABLE}{e}")),
    };
    let searchable = matches!(outcome, Outcome::Indexed { .. });
    let shape = searchable.then(|| shape::measure(&audio)).flatten();
    (outcome, shape)
}

/// How long a sound sounds, without the silence around it. 0 for one that never does.
pub(crate) fn sounding_ms(audio: &DecodedAudio) -> f64 {
    AudioView::interleaved(&audio.interleaved, audio.channels, audio.sample_rate)
        .ok()
        .and_then(|view| active_ms(&linda::measure(&view)))
        .unwrap_or(0.0)
}

fn active_ms(m: &linda::Measurements) -> Option<f64> {
    Some(m.active.value()?.milliseconds(m.sample_rate))
}

/// Files this large cannot be a one-shot in any common format, so there is no
/// need to read them. Errs on the side of decoding.
fn too_big(asset: &AssetContent) -> bool {
    let extension = asset.path.extension().unwrap_or_default();
    let per_second = match extension.to_string_lossy().to_ascii_lowercase().as_str() {
        "mp3" | "ogg" => 64_000.0,
        // 96 kHz, 32-bit, stereo.
        _ => 768_000.0,
    };
    // Room for cover art and other metadata.
    asset.size as f32 > per_second * linda::MAX_SECONDS + 2e6
}

/// The library that holds `path`, if any.
pub fn library_around(path: &Path) -> Option<PathBuf> {
    Library::find_root(path)
}

/// What identifies a file's contents wherever it moves.
pub fn content_of(path: &Path) -> Option<String> {
    content_hash(path).ok()
}

/// The sound to search for.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Query {
    pub path: PathBuf,
    /// Seconds into the file, and how many seconds to use.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub selection: Option<(f64, f64)>,
}

/// A query, decoded and encoded for every method.
pub struct PreparedQuery {
    representations: Vec<Representation>,
    /// Length of its sounding part.
    pub active_ms: f64,
    /// Set when the whole file was used, so that the file itself and exact
    /// copies can be left out of the results.
    content_hash: Option<String>,
}

impl Query {
    pub fn prepare(&self, linda: &Analyzer) -> Result<PreparedQuery, SimilarityError> {
        let name = self.path.display();
        let failed = |e: &dyn fmt::Display| SimilarityError::Query(format!("{name}: {e}"));
        let audio = match self.selection {
            None => decode_file(&self.path).map_err(|e| failed(&e))?,
            Some((start, length)) => decode_exact(&self.path, start, length)?,
        };
        let view = AudioView::interleaved(&audio.interleaved, audio.channels, audio.sample_rate)
            .map_err(|e| failed(&e))?;
        let representations = linda
            .represent_all(&view, &Profile::ALL)
            .map_err(|e| match e {
                linda::Error::NotApplicable(linda::Reason::TooLong) => {
                    SimilarityError::TooLong(self.path.clone())
                }
                linda::Error::NotApplicable(linda::Reason::Silent) => {
                    failed(&"there is nothing but silence to search for")
                }
                e => failed(&e),
            })?;
        Ok(PreparedQuery {
            representations,
            active_ms: active_ms(&linda::measure(&view)).unwrap_or(0.0),
            content_hash: match self.selection {
                None => Some(content_hash(&self.path)?),
                Some(_) => None,
            },
        })
    }
}

/// Decode exactly the frames asked for. Seeking lands on packet boundaries, so
/// read a little more and cut.
fn decode_exact(path: &Path, start: f64, length: f64) -> Result<DecodedAudio, SimilarityError> {
    let failed = |e: &dyn fmt::Display| SimilarityError::Query(format!("{}: {e}", path.display()));
    let valid = |v: f64| v.is_finite() && (0.0..1e9).contains(&v);
    if !valid(start) || !valid(length) || length == 0.0 {
        return Err(failed(&"the start and duration must be positive"));
    }
    let seconds = Duration::from_secs_f64;
    let mut audio =
        decode_window(path, seconds(start), seconds(length + 0.5)).map_err(|e| failed(&e))?;
    let (rate, channels) = (audio.sample_rate as f64, audio.channels.max(1) as usize);
    let skip = ((start - audio.window_start.as_secs_f64()) * rate)
        .round()
        .max(0.0) as usize;
    let keep = (length * rate).round().max(1.0) as usize;
    let frames = audio.interleaved.len() / channels;
    if skip >= frames {
        return Err(failed(&"the start is past the end of the file"));
    }
    audio
        .interleaved
        .truncate((skip + keep).min(frames) * channels);
    audio.interleaved.drain(..skip * channels);
    Ok(audio)
}

/// One distinct sound in the results.
#[derive(Clone, Debug, Serialize)]
pub struct Match {
    /// 0 is identical and about 1 is usual for unrelated sounds. Not a
    /// percentage, and only comparable within one method and part.
    pub distance: f32,
    /// The first 50 ms alone, where the method can tell.
    pub attack: Option<f32>,
    /// The rest alone, where the method can tell.
    pub tail: Option<f32>,
    pub active_ms: f64,
    pub instrument: Option<String>,
    pub path: PathBuf,
    /// The library's lasting name for the file.
    pub asset_id: String,
    /// Other files with exactly these contents.
    pub copies: Vec<PathBuf>,
    #[serde(skip)]
    pub content_hash: String,
    #[serde(skip)]
    pub size: u64,
}

/// A library opened for searching. Representations are read when a method is
/// first used and kept.
pub struct SoundIndex {
    root: PathBuf,
    store: SimilarityStore,
    files: HashMap<String, Vec<(AssetContent, Option<String>)>>,
    loaded: HashMap<u32, Vec<Loaded>>,
}

struct Loaded {
    content_hash: String,
    active_ms: f64,
    representation: Representation,
}

impl SoundIndex {
    pub fn open(root: &Path) -> Result<SoundIndex, SimilarityError> {
        if !SimilarityStore::exists(root) {
            return Err(SimilarityError::NotIndexed(root.to_path_buf()));
        }
        let library = Library::open(root)?;
        // A person's correction beats what the name says.
        let corrected: HashMap<PathBuf, Option<String>> = library
            .all_overrides()?
            .into_iter()
            .filter_map(|(path, facts)| {
                let (_, fact) = facts.into_iter().find(|(m, _)| m == "instrument")?;
                let name = match fact {
                    Some(Fact::Text(name)) => Some(name),
                    _ => None,
                };
                Some((path, name))
            })
            .collect();
        let mut files: HashMap<String, Vec<_>> = HashMap::new();
        for asset in library.contents()? {
            let named = || instrument_from_path(&asset.path).map(String::from);
            let instrument = corrected.get(&asset.path).cloned().unwrap_or_else(named);
            let same = files.entry(asset.content_hash.clone()).or_default();
            same.push((asset, instrument));
        }
        Ok(SoundIndex {
            root: root.to_path_buf(),
            store: SimilarityStore::open(root)?,
            files,
            loaded: HashMap::new(),
        })
    }

    pub fn root(&self) -> &Path {
        &self.root
    }

    fn load(&mut self, method: SearchMethod) -> Result<&[Loaded], SimilarityError> {
        let profile = method.profile();
        if !self.loaded.contains_key(&profile.id()) {
            let mut sounds = Vec::new();
            for s in self.store.load(profile.id())? {
                // Present files only: the store remembers deleted ones.
                if !self.files.contains_key(&s.content_hash) {
                    continue;
                }
                let representation = Representation::from_bytes(profile, s.bytes)
                    .map_err(|e| LibraryError::Db(format!("{}: {e}", s.content_hash)))?;
                sounds.push(Loaded {
                    content_hash: s.content_hash,
                    active_ms: s.active_ms,
                    representation,
                });
            }
            if sounds.is_empty() {
                return Err(SimilarityError::NotIndexed(self.root.clone()));
            }
            self.loaded.insert(profile.id(), sounds);
        }
        Ok(&self.loaded[&profile.id()])
    }

    /// The stored shape of each match. One indexed before shapes were kept has
    /// none; see [`measure_shapes`](Self::measure_shapes).
    pub fn shapes(&self, found: &[Match]) -> Vec<Option<Shape>> {
        let stored = |m: &Match| self.store.shape(&m.content_hash).ok().flatten();
        found.iter().map(stored).collect()
    }

    /// Fill in the shapes that are missing by reading those files again.
    pub fn measure_shapes(
        &mut self,
        found: &[Match],
        shapes: &mut [Option<Shape>],
        cancelled: &(dyn Fn() -> bool + Sync),
        measured: &(dyn Fn() + Sync),
    ) {
        let missing: Vec<usize> = (0..found.len()).filter(|&i| shapes[i].is_none()).collect();
        let shapes_read = parallel(missing.len(), |n| {
            if cancelled() {
                return None;
            }
            let shape = decode_file(&found[missing[n]].path)
                .ok()
                .and_then(|audio| shape::measure(&audio));
            measured();
            shape
        });
        let new: Vec<(usize, Shape)> = missing
            .into_iter()
            .zip(shapes_read)
            .filter_map(|(i, s)| Some((i, s?)))
            .collect();
        let rows: Vec<(&str, &Shape)> = new
            .iter()
            .map(|(i, s)| (found[*i].content_hash.as_str(), s))
            .collect();
        // Only a cache: a library that cannot be written to is measured again.
        if let Err(e) = self.store.store_shapes(&rows) {
            log::warn!("storing sound shapes in {}: {e}", self.root.display());
        }
        for (i, shape) in new {
            shapes[i] = Some(shape);
        }
    }

    /// The closest sounds, closest first, optionally of one instrument. The
    /// query file and exact copies of it are left out.
    pub fn search(
        &mut self,
        query: &PreparedQuery,
        method: SearchMethod,
        part: MatchPart,
        instrument: Option<&str>,
        limit: usize,
    ) -> Result<Vec<Match>, SimilarityError> {
        self.load(method)?;
        let sounds = &self.loaded[&method.profile().id()];
        let wanted = query
            .representations
            .iter()
            .find(|r| r.profile() == method.profile())
            .expect("queries are prepared for every profile");
        let of_type = |file: &(AssetContent, Option<String>)| {
            instrument.is_none_or(|i| file.1.as_deref() == Some(i))
        };
        const CHUNK: usize = 256;
        let compared = parallel(sounds.len().div_ceil(CHUNK), |c| {
            let end = ((c + 1) * CHUNK).min(sounds.len());
            (c * CHUNK..end)
                .filter(|&i| Some(&sounds[i].content_hash) != query.content_hash.as_ref())
                .filter(|&i| self.files[&sounds[i].content_hash].iter().any(of_type))
                .map(|i| Ok((i, wanted.compare(&sounds[i].representation, part.into())?)))
                .collect::<Result<Vec<_>, linda::Error>>()
        });
        let mut found = Vec::with_capacity(sounds.len());
        for chunk in compared {
            found.extend(chunk.map_err(|e| SimilarityError::Query(e.to_string()))?);
        }
        found.sort_by(|a, b| a.1.distance.total_cmp(&b.1.distance).then(a.0.cmp(&b.0)));
        found.truncate(limit);
        Ok(found
            .into_iter()
            .map(|(i, c)| {
                let sound = &sounds[i];
                let same = &self.files[&sound.content_hash];
                let (asset, instrument) = same.iter().find(|f| of_type(f)).expect("filtered above");
                Match {
                    distance: c.distance,
                    attack: c.attack,
                    tail: c.tail,
                    active_ms: sound.active_ms,
                    instrument: instrument.clone(),
                    path: asset.path.clone(),
                    asset_id: asset.uuid.clone(),
                    copies: same
                        .iter()
                        .filter(|(a, _)| a.uuid != asset.uuid)
                        .map(|(a, _)| a.path.clone())
                        .collect(),
                    content_hash: sound.content_hash.clone(),
                    size: asset.size,
                }
            })
            .collect())
    }
}

#[cfg(test)]
mod tests;
