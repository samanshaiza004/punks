//! M0 similarity benchmark. See `docs/similarity-m0.md`.
//!
//! ```sh
//! punks-bench corpus [--root PACK ...] [--library FOLDER_OF_PACKS ...] [--out FILE]
//!                    [--min-seconds S] [--max-seconds S] [--holdout F]
//! punks-bench run [--corpus FILE] [--out FILE] [--split dev|holdout] [--queries N] [--methods a,b]
//! punks-bench listen [--corpus FILE] [--out DIR] [--split dev|holdout] [--triplets N] [--methods a,b]
//! punks-bench score --key FILE --ratings FILE [--ratings FILE ...]
//! ```

mod corpus;
mod dsp;
mod listen;
mod methods;
mod run;
mod transforms;

use std::path::PathBuf;
use std::process::ExitCode;

const CORPUS: &str = "target/bench/corpus.json";
const RESULTS: &str = "target/bench/results.json";
const LISTEN: &str = "target/bench/listen";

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

fn dispatch(args: &[String]) -> Result<(), String> {
    let (command, rest) = args
        .split_first()
        .ok_or("expected `corpus`, `run`, `listen` or `score`")?;
    let mut flags = Vec::new();
    let mut it = rest.iter();
    while let Some(name) = it.next() {
        let value = it.next().ok_or_else(|| format!("{name} needs a value"))?;
        flags.push((name.as_str(), value.as_str()));
    }
    let allowed: &[&str] = match command.as_str() {
        "corpus" => &[
            "--root",
            "--library",
            "--out",
            "--min-seconds",
            "--max-seconds",
            "--holdout",
        ],
        "run" => &["--corpus", "--out", "--split", "--queries", "--methods"],
        "listen" => &["--corpus", "--out", "--split", "--triplets", "--methods"],
        "score" => &["--key", "--ratings"],
        other => return Err(format!("unknown command {other}")),
    };
    if let Some((name, _)) = flags.iter().find(|(n, _)| !allowed.contains(n)) {
        return Err(format!("unknown option {name} for {command}"));
    }
    let get = |name: &str| flags.iter().find(|(n, _)| *n == name).map(|(_, v)| *v);
    let number = |name: &str, default: f32| -> Result<f32, String> {
        get(name).map_or(Ok(default), |v| {
            v.parse().map_err(|_| format!("{name}: not a number: {v}"))
        })
    };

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
        let entries = corpus::build(
            &roots,
            number("--min-seconds", 0.05)?..=number("--max-seconds", 4.0)?,
            number("--holdout", 0.0)?,
        );
        return write_json(get("--out").unwrap_or(CORPUS), &entries);
    }

    if command == "score" {
        let key = get("--key").ok_or("score needs --key")?;
        let ratings: Vec<&str> = flags
            .iter()
            .filter(|(n, _)| *n == "--ratings")
            .map(|(_, v)| *v)
            .collect();
        print!("{}", listen::score(key, &ratings)?);
        return Ok(());
    }

    let path = get("--corpus").unwrap_or(CORPUS);
    let text = std::fs::read_to_string(path).map_err(|e| format!("{path}: {e}"))?;
    let mut entries: Vec<corpus::Entry> =
        serde_json::from_str(&text).map_err(|e| format!("{path}: {e}"))?;
    let split = match get("--split").unwrap_or("dev") {
        "dev" => corpus::Split::Dev,
        "holdout" => corpus::Split::Holdout,
        other => return Err(format!("--split: expected dev or holdout, got {other}")),
    };
    entries.retain(|e| e.split == split);
    if entries.len() < 2 {
        return Err(format!("the {split:?} split has {} samples", entries.len()));
    }
    let only = get("--methods").map(|m| m.split(',').collect::<Vec<_>>());
    if command == "listen" {
        let out = PathBuf::from(get("--out").unwrap_or(LISTEN));
        let contenders = only.as_deref().unwrap_or(&listen::CONTENDERS);
        let triplets = number("--triplets", 60.0)? as usize;
        return listen::build(&entries, contenders, triplets, &out);
    }
    let report = run::run(
        &entries,
        number("--queries", 500.0)? as usize,
        only.as_deref(),
    )?;
    print!("{}", report.markdown());
    write_json(get("--out").unwrap_or(RESULTS), &report)
}

fn write_json<T: serde::Serialize>(path: &str, value: &T) -> Result<(), String> {
    let path = PathBuf::from(path);
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    }
    let text = serde_json::to_string_pretty(value).map_err(|e| e.to_string())?;
    std::fs::write(&path, text).map_err(|e| format!("{}: {e}", path.display()))?;
    eprintln!("wrote {}", path.display());
    Ok(())
}
