//! M0 similarity benchmark. See `docs/similarity-m0.md`.
//!
//! ```sh
//! punks-bench corpus [--root PACK ...] [--library FOLDER_OF_PACKS ...] [--out FILE]
//!                    [--transient-below S] [--max-seconds S] [--holdout F] [--seed N]
//! punks-bench describe [--corpus FILE]
//! punks-bench run    [--corpus FILE] [--out FILE] [--queries N] [--category one-shot|transient] [SELECTION]
//! punks-bench scale  [--corpus FILE] [--queries N] [--limit N]
//! punks-bench listen [--corpus FILE] [--out DIR] [--triplets N] [SELECTION]
//! punks-bench rate   [--corpus FILE] [--out DIR] [--references N] [--depth N] [SELECTION]
//! punks-bench score  --key FILE --ratings FILE [--ratings FILE ...]
//! punks-bench agree  --key FILE --ratings FILE [--ratings FILE ...] [SELECTION]
//! ```
//!
//! SELECTION is `[--systems a,b|all] [--limit N] [--pack-cap N]
//! [--split dev|holdout]`. The holdout also needs `--open-holdout REASON`, which
//! is recorded next to the manifest.

mod corpus;
mod dsp;
mod engine;
mod listen;
mod methods;
mod rate;
mod run;
mod scale;
mod stats;
mod transforms;

use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::ExitCode;

use corpus::{Category, Corpus, Pcm, Split};

const CORPUS: &str = "target/bench/corpus.json";
const RESULTS: &str = "target/bench/results.json";

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match dispatch(&args) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("punks-bench: {e}");
            ExitCode::FAILURE
        }
    }
}

const SELECTION: [&str; 6] = [
    "--corpus",
    "--systems",
    "--limit",
    "--pack-cap",
    "--split",
    "--open-holdout",
];

fn dispatch(args: &[String]) -> Result<(), String> {
    let (command, rest) = args.split_first().ok_or(
        "expected `corpus`, `describe`, `run`, `scale`, `listen`, `rate`, `score` or `agree`",
    )?;
    let mut flags = Vec::new();
    let mut it = rest.iter();
    while let Some(name) = it.next() {
        let value = it.next().ok_or_else(|| format!("{name} needs a value"))?;
        flags.push((name.as_str(), value.as_str()));
    }
    let (own, selects): (&[&str], bool) = match command.as_str() {
        "corpus" => (
            &[
                "--root",
                "--library",
                "--out",
                "--transient-below",
                "--max-seconds",
                "--holdout",
                "--seed",
            ],
            false,
        ),
        "describe" => (&["--corpus"], false),
        "run" => (&["--out", "--queries", "--category"], true),
        "scale" => (&["--corpus", "--queries", "--limit"], false),
        "listen" => (&["--out", "--triplets"], true),
        "rate" => (&["--out", "--references", "--depth"], true),
        "score" => (&["--key", "--ratings"], false),
        "agree" => (&["--key", "--ratings"], true),
        other => return Err(format!("unknown command {other}")),
    };
    let known = |n: &str| own.contains(&n) || (selects && SELECTION.contains(&n));
    if let Some((name, _)) = flags.iter().find(|(n, _)| !known(n)) {
        return Err(format!("unknown option {name} for {command}"));
    }
    let get = |name: &str| flags.iter().find(|(n, _)| *n == name).map(|(_, v)| *v);
    fn parse<T: std::str::FromStr>(name: &str, v: Option<&str>, default: T) -> Result<T, String> {
        v.map_or(Ok(default), |v| {
            v.parse().map_err(|_| format!("{name}: not a number: {v}"))
        })
    }
    let real = |name: &str, default: f32| parse(name, get(name), default);
    let count = |name: &str, default: usize| parse(name, get(name), default);

    if command == "corpus" {
        let mut roots = Vec::new();
        for &(name, value) in &flags {
            let path = PathBuf::from(value);
            match name {
                "--root" => roots.push((path.clone(), corpus::pack_name(&path))),
                "--library" => roots.extend(corpus::packs_in(&path)?),
                _ => {}
            }
        }
        if roots.is_empty() {
            return Err("corpus needs at least one --root or --library".into());
        }
        let settings = corpus::Settings {
            holdout: real("--holdout", 0.25)?,
            seed: parse("--seed", get("--seed"), 1)?,
            transient_below_seconds: real("--transient-below", 0.05)?,
            max_seconds: real("--max-seconds", 4.0)?,
        };
        return corpus::build(&roots, settings, Path::new(get("--out").unwrap_or(CORPUS)));
    }

    let ratings: Vec<&str> = flags
        .iter()
        .filter(|(n, _)| *n == "--ratings")
        .map(|(_, v)| *v)
        .collect();
    if command == "score" {
        let key = get("--key").ok_or("score needs --key")?;
        print!("{}", score(key, &ratings)?);
        return Ok(());
    }

    let manifest = Path::new(get("--corpus").unwrap_or(CORPUS));
    let corpus = Corpus::read(manifest)?;
    if command == "describe" {
        print!("{}", corpus.summary());
        return Ok(());
    }
    let pcm = Pcm::open(manifest)?;
    if command == "scale" {
        let entries = corpus.select(Split::Dev, usize::MAX, count("--limit", usize::MAX)?);
        print!(
            "{}",
            scale::run(&corpus, &pcm, &entries, count("--queries", 200)?)?
        );
        return Ok(());
    }

    let split = match get("--split").unwrap_or("dev") {
        "dev" => Split::Dev,
        "holdout" => {
            let why = get("--open-holdout").ok_or(
                "the holdout is for a final check of choices already made; say why with --open-holdout REASON",
            )?;
            record_holdout_use(manifest, command, why)?;
            Split::Holdout
        }
        other => return Err(format!("--split: expected dev or holdout, got {other}")),
    };
    let entries = corpus.select(
        split,
        count("--pack-cap", 600)?,
        count("--limit", usize::MAX)?,
    );
    let beds: Vec<corpus::Bed> = corpus
        .beds
        .iter()
        .filter(|b| b.split == split)
        .cloned()
        .collect();
    if entries.len() < 2 {
        return Err(format!("the {split:?} split has {} samples", entries.len()));
    }
    let only = get("--systems").map(|m| m.split(',').collect::<Vec<_>>());
    if command == "agree" {
        let key = get("--key").ok_or("agree needs --key")?;
        let systems = engine::systems(only.as_deref())?;
        let key: rate::Key = parse_json(key)?;
        let raters = ratings
            .iter()
            .map(|p| parse_json(p))
            .collect::<Result<Vec<_>, _>>()?;
        print!(
            "{}",
            rate::agreement(&key, &raters, &entries, &pcm, &systems)?
        );
        return Ok(());
    }
    if command == "listen" || command == "rate" {
        let systems = engine::systems(Some(only.as_deref().unwrap_or(&listen::CONTENDERS)))?;
        let out = PathBuf::from(
            get("--out").map_or_else(|| format!("target/bench/{command}"), String::from),
        );
        return if command == "listen" {
            listen::build(&entries, &pcm, &systems, count("--triplets", 60)?, &out)
        } else {
            let (references, depth) = (count("--references", 30)?, count("--depth", 5)?);
            rate::build(&entries, &pcm, &systems, references, depth, &out)
        };
    }
    let report = run::run(
        get("--split").unwrap_or("dev"),
        &entries,
        &beds,
        &pcm,
        &run::Options {
            queries: count("--queries", 500)?,
            category: match get("--category").unwrap_or("one-shot") {
                "one-shot" => Category::OneShot,
                "transient" => Category::Transient,
                other => return Err(format!("--category: unknown category {other}")),
            },
            systems: &engine::systems(only.as_deref())?,
        },
    )?;
    print!("{}", report.markdown());
    write_json(Path::new(get("--out").unwrap_or(RESULTS)), &report)
}

/// Every look at the holdout makes it a little less independent, so each one
/// leaves a trace.
fn record_holdout_use(manifest: &Path, command: &str, why: &str) -> Result<(), String> {
    let log = manifest.with_extension("holdout-log.txt");
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_secs());
    std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&log)
        .and_then(|mut f| writeln!(f, "unix {now}\t{command}\t{why}"))
        .map_err(|e| format!("{}: {e}", log.display()))
}

fn parse_json<T: serde::de::DeserializeOwned>(path: &str) -> Result<T, String> {
    let text = std::fs::read_to_string(path).map_err(|e| format!("{path}: {e}"))?;
    serde_json::from_str(&text).map_err(|e| format!("{path}: {e}"))
}

/// Score either listening test; the key says which one it belongs to.
fn score(key: &str, ratings: &[&str]) -> Result<String, String> {
    if ratings.is_empty() {
        return Err("score needs at least one --ratings".into());
    }
    if let Ok(key) = parse_json::<rate::Key>(key) {
        let raters = ratings.iter().map(|p| parse_json(p));
        return rate::report(&key, &raters.collect::<Result<Vec<_>, _>>()?);
    }
    let key: listen::Key = parse_json(key)?;
    let raters = ratings.iter().map(|p| parse_json(p));
    listen::score(&key, &raters.collect::<Result<Vec<_>, _>>()?)
}

pub fn write_json<T: serde::Serialize>(path: &Path, value: &T) -> Result<(), String> {
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    }
    let text = serde_json::to_string_pretty(value).map_err(|e| e.to_string())?;
    std::fs::write(path, text).map_err(|e| format!("{}: {e}", path.display()))?;
    eprintln!("wrote {}", path.display());
    Ok(())
}
