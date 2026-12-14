//! Searches worth remembering: a person says which results were good or bad, and
//! later versions are checked against that.
//!
//! Kept in `.punks/search-cases.json`, apart from the index, because these are
//! somebody's judgements and cannot be recomputed.

use std::path::{Path, PathBuf};

use linda::{Analyzer, Focus};
use serde::{Deserialize, Serialize};

use super::{Match, MatchPart, Query, SearchMethod, SimilarityError, SoundIndex};

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Case {
    pub query: Query,
    /// Finds the query again after it has been moved within the library.
    pub query_content: Option<String>,
    /// How the labelled results were found. They favour this method, since it
    /// chose what there was to label.
    pub method: SearchMethod,
    pub part: MatchPart,
    pub instrument: Option<String>,
    pub note: String,
    pub good: Vec<Label>,
    pub bad: Vec<Label>,
    pub saved_unix: u64,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Label {
    pub path: PathBuf,
    pub content_hash: String,
}

impl From<&Match> for Label {
    fn from(m: &Match) -> Label {
        Label {
            path: m.path.clone(),
            content_hash: m.content_hash.clone(),
        }
    }
}

#[derive(Default, Serialize, Deserialize)]
pub struct Cases {
    pub cases: Vec<Case>,
}

impl Cases {
    pub fn path(root: &Path) -> PathBuf {
        root.join(".punks").join("search-cases.json")
    }

    pub fn load(root: &Path) -> Result<Cases, String> {
        let path = Self::path(root);
        let at = |e: &dyn std::fmt::Display| format!("{}: {e}", path.display());
        match std::fs::read_to_string(&path) {
            Ok(text) => serde_json::from_str(&text).map_err(|e| at(&e)),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Cases::default()),
            Err(e) => Err(at(&e)),
        }
    }

    /// Replaces the file in one step, so a failure cannot lose earlier cases.
    pub fn save(&self, root: &Path) -> Result<(), String> {
        let path = Self::path(root);
        let at = |e: &dyn std::fmt::Display| format!("{}: {e}", path.display());
        let text = serde_json::to_string_pretty(self).map_err(|e| at(&e))?;
        let temporary = path.with_extension("json.tmp");
        std::fs::write(&temporary, text).map_err(|e| at(&e))?;
        std::fs::rename(&temporary, &path).map_err(|e| at(&e))
    }
}

/// Where one method puts a case's labelled sounds.
#[derive(Debug, Serialize)]
pub struct Replayed {
    pub method: SearchMethod,
    /// 1-based ranks. `None` where the sound is no longer in the index.
    pub good: Vec<Option<usize>>,
    pub bad: Vec<Option<usize>>,
}

/// Repeat a case's search with every method that can look at the same part.
pub fn replay(
    index: &mut SoundIndex,
    linda: &Analyzer,
    case: &Case,
) -> Result<Vec<Replayed>, SimilarityError> {
    let mut query = case.query.clone();
    if !query.path.exists() {
        let moved = case
            .query_content
            .as_ref()
            .and_then(|h| index.files.get(h)?.first());
        if let Some((asset, _)) = moved {
            query.path = asset.path.clone();
        }
    }
    let prepared = query.prepare(linda)?;
    SearchMethod::ALL
        .into_iter()
        .filter(|m| m.profile().supports(Focus::from(case.part)))
        .map(|method| {
            let all = index.search(
                &prepared,
                method,
                case.part,
                case.instrument.as_deref(),
                usize::MAX,
            )?;
            let rank = |l: &Label| {
                let at = all.iter().position(|m| m.content_hash == l.content_hash);
                at.map(|i| i + 1)
            };
            Ok(Replayed {
                method,
                good: case.good.iter().map(rank).collect(),
                bad: case.bad.iter().map(rank).collect(),
            })
        })
        .collect()
}
