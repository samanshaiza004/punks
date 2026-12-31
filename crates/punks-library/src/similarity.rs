//! Storage for search-by-sound data.
//!
//! It lives beside `library.db`, not in it. Everything here can be recomputed
//! from the audio, so it may be deleted at any time, and the application reads
//! all of a library's facts at once, which thousands of blobs would slow down.
//!
//! Rows are keyed by file content. Renames, moves, copies and even a rebuilt
//! library database leave them valid. The bytes are opaque: whoever computes
//! them supplies the profile number that says what they are.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};

use rusqlite::{params, Connection};

use crate::{set_wal_mode_with_retry, LibraryError};

const VERSION: i64 = 2;

/// Sorting by this keeps a profile's rows together on disk. A plain integer key
/// also keeps each blob in its page. A two-column key would not: SQLite moves
/// anything over a quarter of a page into pages of its own, doubling the file.
const PROFILE_SHIFT: i64 = 1 << 32;

fn key(profile: u32, sound: i64) -> i64 {
    profile as i64 * PROFILE_SHIFT + sound
}

pub struct SimilarityStore {
    conn: Connection,
}

const LATER_COLUMNS: [(&str, &str); 4] = [
    ("peak_db", "REAL"),
    ("level_db", "REAL"),
    ("noise", "REAL"),
    ("hits", "INTEGER"),
];

/// How a sound starts and fades. Whoever measures it says how.
#[derive(Clone, Debug, PartialEq)]
pub struct Shape {
    pub attack_ms: f64,
    pub tail_ms: f64,
    /// The middle of its power across frequency, in Hz.
    pub brightness_hz: f64,
    /// The share of its power that is low, 0 to 1.
    pub low: f64,
    /// Its largest sample and the mean power of its sounding part, in dB relative to
    /// full scale. The first can be over 0 in a file with room for that.
    pub peak_db: f64,
    pub level_db: f64,
    /// From a tone, 0, to noise, 1.
    pub noise: f64,
    /// How many times it starts: 1 for a drum, more for a loop.
    pub hits: u32,
    /// Its outline, loudest part 255.
    pub levels: Vec<u8>,
}

/// One sound's outcome, ready to store.
pub struct SoundRecord {
    pub content_hash: String,
    pub outcome: Outcome,
    pub shape: Option<Shape>,
}

pub enum Outcome {
    Indexed {
        active_ms: f64,
        /// `(profile, bytes)`
        representations: Vec<(u32, Vec<u8>)>,
    },
    /// Why it cannot be searched. Tried again only when the generation changes.
    Skipped(String),
}

/// A sound loaded for comparison.
pub struct StoredSound {
    pub content_hash: String,
    pub active_ms: f64,
    pub bytes: Vec<u8>,
}

/// What is already stored, by content hash.
#[derive(Default)]
pub struct Known {
    pub profiles: HashMap<String, HashSet<u32>>,
    pub skipped: HashMap<String, String>,
}

impl SimilarityStore {
    pub fn path(root: &Path) -> PathBuf {
        root.join(".punks").join("similarity.db")
    }

    pub fn exists(root: &Path) -> bool {
        Self::path(root).is_file()
    }

    /// Open the store of the library at `root`, creating it if needed. A store
    /// in another format is emptied, since nothing in it is irreplaceable.
    pub fn open(root: &Path) -> Result<SimilarityStore, LibraryError> {
        let path = Self::path(root);
        let failed = |e: rusqlite::Error| LibraryError::Db(format!("{}: {e}", path.display()));
        let mut conn = Connection::open(&path).map_err(failed)?;
        conn.busy_timeout(std::time::Duration::from_secs(10))?;
        // Large pages keep a representation in one piece, so loading a profile
        // reads the disk in order. Only takes effect on a new file.
        conn.pragma_update(None, "page_size", 32768)
            .map_err(failed)?;
        set_wal_mode_with_retry(&conn)?;
        // A cache can afford to lose its last moments in a power cut.
        conn.pragma_update(None, "synchronous", "NORMAL")?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let version: i64 = tx.query_row("PRAGMA user_version", [], |r| r.get(0))?;
        if version != VERSION {
            tx.execute_batch(
                "DROP TABLE IF EXISTS representation;
                 DROP TABLE IF EXISTS sound;
                 CREATE TABLE sound(
                   id           INTEGER PRIMARY KEY,
                   content_hash TEXT NOT NULL UNIQUE,
                   active_ms    REAL,
                   skipped      TEXT,
                   generation   INTEGER NOT NULL,
                   CHECK ((active_ms IS NULL) != (skipped IS NULL))
                 );
                 CREATE TABLE representation(
                   key   INTEGER PRIMARY KEY,
                   bytes BLOB NOT NULL
                 );",
            )?;
            tx.pragma_update(None, "user_version", VERSION)?;
        }
        // Added later than the rest, and filled in when missing, so that an
        // index made before it stays valid.
        tx.execute_batch(
            "DROP TABLE IF EXISTS shape;
             CREATE TABLE IF NOT EXISTS sound_shape(
               content_hash  TEXT PRIMARY KEY,
               attack_ms     REAL NOT NULL,
               tail_ms       REAL NOT NULL,
               brightness_hz REAL NOT NULL,
               low           REAL NOT NULL,
               levels        BLOB NOT NULL
             ) WITHOUT ROWID;",
        )?;
        // Later still. A sound without them is measured again when it is found.
        for (name, kind) in LATER_COLUMNS {
            let there = tx
                .prepare(&format!("SELECT {name} FROM sound_shape"))
                .is_ok();
            if !there {
                tx.execute_batch(&format!("ALTER TABLE sound_shape ADD COLUMN {name} {kind}"))?;
            }
        }
        tx.commit()?;
        Ok(SimilarityStore { conn })
    }

    /// Contents already dealt with. Skipped ones count only if `generation`
    /// decided it, so a better decoder gets another try.
    pub fn known(&self, generation: u32) -> Result<Known, LibraryError> {
        let mut known = Known::default();
        let mut rows = self.conn.prepare(
            "SELECT s.content_hash, r.key / ?1 FROM representation r
               JOIN sound s ON s.id = r.key % ?1",
        )?;
        let rows = rows.query_map([PROFILE_SHIFT], |r| {
            Ok((r.get::<_, String>(0)?, r.get::<_, u32>(1)?))
        })?;
        for row in rows {
            let (hash, profile) = row?;
            known.profiles.entry(hash).or_default().insert(profile);
        }
        let mut rows = self.conn.prepare(
            "SELECT content_hash, skipped FROM sound
              WHERE skipped IS NOT NULL AND generation = ?1",
        )?;
        let rows = rows.query_map([generation], |r| Ok((r.get(0)?, r.get(1)?)))?;
        known.skipped = rows.collect::<Result<_, _>>()?;
        Ok(known)
    }

    /// The contents already dealt with, as [`known`](Self::known) sees them,
    /// without reading any representation. Cheap enough to ask on opening.
    pub fn hashes(&self, generation: u32) -> Result<HashSet<String>, LibraryError> {
        let mut rows = self
            .conn
            .prepare("SELECT content_hash FROM sound WHERE skipped IS NULL OR generation = ?1")?;
        let rows = rows.query_map([generation], |r| r.get(0))?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    pub fn shape(&self, content_hash: &str) -> Result<Option<Shape>, LibraryError> {
        let mut rows = self.conn.prepare_cached(
            "SELECT attack_ms, tail_ms, brightness_hz, low, levels,
                    peak_db, level_db, noise, hits
               FROM sound_shape WHERE content_hash = ?1 AND hits IS NOT NULL",
        )?;
        let found = rows.query_row([content_hash], |r| {
            Ok(Shape {
                attack_ms: r.get(0)?,
                tail_ms: r.get(1)?,
                brightness_hz: r.get(2)?,
                low: r.get(3)?,
                levels: r.get(4)?,
                peak_db: r.get(5)?,
                level_db: r.get(6)?,
                noise: r.get(7)?,
                hits: r.get(8)?,
            })
        });
        match found {
            Ok(shape) => Ok(Some(shape)),
            Err(rusqlite::Error::QueryReturnedNoRows) => Ok(None),
            Err(e) => Err(e.into()),
        }
    }

    pub fn store_shapes(&mut self, shapes: &[(&str, &Shape)]) -> Result<(), LibraryError> {
        let tx = self.conn.transaction()?;
        for (content_hash, shape) in shapes {
            store_shape(&tx, content_hash, shape)?;
        }
        tx.commit()?;
        Ok(())
    }

    /// Store a batch, replacing what was known about the same contents.
    pub fn store(&mut self, batch: &[SoundRecord], generation: u32) -> Result<(), LibraryError> {
        let tx = self.conn.transaction()?;
        for record in batch {
            let (active_ms, skipped) = match &record.outcome {
                Outcome::Indexed { active_ms, .. } => (Some(*active_ms), None),
                Outcome::Skipped(why) => (None, Some(why)),
            };
            let id: i64 = tx.query_row(
                "INSERT INTO sound(content_hash, active_ms, skipped, generation)
                 VALUES (?1, ?2, ?3, ?4)
                 ON CONFLICT(content_hash) DO UPDATE SET active_ms = excluded.active_ms,
                   skipped = excluded.skipped, generation = excluded.generation
                 RETURNING id",
                params![record.content_hash, active_ms, skipped, generation],
                |r| r.get(0),
            )?;
            if let Some(shape) = &record.shape {
                store_shape(&tx, &record.content_hash, shape)?;
            }
            if let Outcome::Indexed {
                representations, ..
            } = &record.outcome
            {
                for (profile, bytes) in representations {
                    tx.execute(
                        "INSERT OR REPLACE INTO representation(key, bytes) VALUES (?1, ?2)",
                        params![key(*profile, id), bytes],
                    )?;
                }
            }
        }
        tx.commit()?;
        Ok(())
    }

    /// Every sound that has a representation under `profile`.
    pub fn load(&self, profile: u32) -> Result<Vec<StoredSound>, LibraryError> {
        // CROSS JOIN fixes the order: representations in storage order.
        let mut rows = self.conn.prepare(
            "SELECT s.content_hash, s.active_ms, r.bytes FROM representation r
               CROSS JOIN sound s ON s.id = r.key % ?1
              WHERE r.key >= ?2 AND r.key < ?3",
        )?;
        let range = params![PROFILE_SHIFT, key(profile, 0), key(profile + 1, 0)];
        let rows = rows.query_map(range, |r| {
            Ok(StoredSound {
                content_hash: r.get(0)?,
                active_ms: r.get(1)?,
                bytes: r.get(2)?,
            })
        })?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    /// Forget representations whose profile is not in `keep`.
    pub fn retain_profiles(&mut self, keep: &[u32]) -> Result<(), LibraryError> {
        let mut found = self
            .conn
            .prepare("SELECT DISTINCT key / ?1 FROM representation")?;
        let found: Vec<u32> = found
            .query_map([PROFILE_SHIFT], |r| r.get(0))?
            .collect::<Result<_, _>>()?;
        for old in found.iter().filter(|p| !keep.contains(p)) {
            self.conn.execute(
                "DELETE FROM representation WHERE key >= ?1 AND key < ?2",
                [key(*old, 0), key(*old + 1, 0)],
            )?;
        }
        Ok(())
    }
}

fn store_shape(conn: &Connection, content_hash: &str, s: &Shape) -> Result<(), LibraryError> {
    conn.execute(
        "INSERT OR REPLACE INTO sound_shape
           (content_hash, attack_ms, tail_ms, brightness_hz, low, levels,
            peak_db, level_db, noise, hits)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
        params![
            content_hash,
            s.attack_ms,
            s.tail_ms,
            s.brightness_hz,
            s.low,
            s.levels,
            s.peak_db,
            s.level_db,
            s.noise,
            s.hits
        ],
    )?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("punks-sim-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(dir.join(".punks")).unwrap();
        dir
    }

    fn indexed(hash: &str, representations: &[(u32, &[u8])]) -> SoundRecord {
        SoundRecord {
            content_hash: hash.into(),
            outcome: Outcome::Indexed {
                active_ms: 12.5,
                representations: representations
                    .iter()
                    .map(|(p, b)| (*p, b.to_vec()))
                    .collect(),
            },
            shape: Some(Shape {
                attack_ms: 2.0,
                tail_ms: 80.0,
                brightness_hz: 900.0,
                low: 0.1,
                peak_db: -0.5,
                level_db: -14.0,
                noise: 0.3,
                hits: 1,
                levels: vec![255, 9],
            }),
        }
    }

    #[test]
    fn an_index_made_before_shapes_keeps_its_sounds() {
        let root = temp("shapes");
        let mut store = SimilarityStore::open(&root).unwrap();
        store.store(&[indexed("a", &[(1, &[1])])], 7).unwrap();
        store.conn.execute_batch("DROP TABLE sound_shape;").unwrap();
        drop(store);
        let mut store = SimilarityStore::open(&root).unwrap();
        assert_eq!(store.load(1).unwrap().len(), 1);
        assert_eq!(store.shape("a").unwrap(), None);
        let shape = Shape {
            attack_ms: 1.5,
            tail_ms: 300.0,
            brightness_hz: 2_000.0,
            low: 0.02,
            peak_db: 1.5,
            level_db: -9.0,
            noise: 0.8,
            hits: 4,
            levels: vec![1, 2],
        };
        store.store_shapes(&[("a", &shape)]).unwrap();
        assert_eq!(store.shape("a").unwrap(), Some(shape.clone()));
        // One from before levels and noise were measured counts as not measured.
        for (name, _) in LATER_COLUMNS {
            let drop = format!("ALTER TABLE sound_shape DROP COLUMN {name}");
            store.conn.execute_batch(&drop).unwrap();
        }
        drop(store);
        let mut store = SimilarityStore::open(&root).unwrap();
        assert_eq!(store.shape("a").unwrap(), None);
        store.store_shapes(&[("a", &shape)]).unwrap();
        assert_eq!(store.shape("a").unwrap(), Some(shape));
        drop(store);
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn sounds_survive_reopening_and_load_by_profile() {
        let root = temp("reopen");
        let mut store = SimilarityStore::open(&root).unwrap();
        let skipped = SoundRecord {
            content_hash: "c".into(),
            outcome: Outcome::Skipped("silent".into()),
            shape: None,
        };
        store
            .store(
                &[
                    indexed("a", &[(1, &[1, 2]), (2, &[9; 5])]),
                    indexed("b", &[(1, &[3, 4])]),
                    skipped,
                ],
                7,
            )
            .unwrap();
        drop(store);
        let mut store = SimilarityStore::open(&root).unwrap();
        let one = store.load(1).unwrap();
        let bytes: Vec<_> = one.iter().map(|s| s.bytes.clone()).collect();
        assert_eq!(bytes, [vec![1, 2], vec![3, 4]]);
        assert_eq!(
            (one[0].content_hash.as_str(), one[0].active_ms),
            ("a", 12.5)
        );
        assert_eq!(store.load(2).unwrap().len(), 1);
        let known = store.known(7).unwrap();
        assert_eq!(known.profiles["a"], HashSet::from([1, 2]));
        assert_eq!(known.skipped["c"], "silent");
        assert!(store.known(8).unwrap().skipped.is_empty(), "worth a retry");

        // The retry works this time.
        store.store(&[indexed("c", &[(1, &[5])])], 8).unwrap();
        assert_eq!(store.load(1).unwrap().len(), 3);
        assert!(store.known(8).unwrap().skipped.is_empty());

        store.retain_profiles(&[1]).unwrap();
        assert!(store.load(2).unwrap().is_empty());
        assert_eq!(store.load(1).unwrap().len(), 3);
        drop(store);
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn another_format_is_emptied_not_misread() {
        let root = temp("version");
        drop(SimilarityStore::open(&root).unwrap());
        let raw = Connection::open(SimilarityStore::path(&root)).unwrap();
        raw.execute_batch("DROP TABLE representation; PRAGMA user_version = 99;")
            .unwrap();
        drop(raw);
        assert!(SimilarityStore::open(&root)
            .unwrap()
            .load(1)
            .unwrap()
            .is_empty());
        std::fs::remove_dir_all(&root).unwrap();
    }
}
