//! Punks from the command line. Results go to standard output and everything
//! else to standard error, so output can be piped.
//!
//! The binary is `punks-cli`, because the desktop application already builds as
//! `punks` into the same folder.

mod args;
mod show;

use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::ExitCode;

use linda::Analyzer;
use punks_core::filesystem;
use punks_core::similarity::{
    self, Case, Cases, Label, Match, MatchPart, Progress, Query, SearchMethod, SoundIndex,
};
use punks_core::SUPPORTED_EXTENSIONS;

use args::Args;

const HELP: &str = "\
Search a sample library by sound. Experimental: methods and output may change.

  punks-cli index FOLDER [--json] [--failures]
      Add a folder's sounds to its search index, or bring it up to date.
      --failures lists every file that could not be decoded.

  punks-cli rescan [FOLDER] [--json] [--failures]
      The same as index. Default: the library holding the current folder.

  punks-cli status [FOLDER] [--json] [--failures]
      What the index of the library holding FOLDER (default: the current
      folder) has, what it left out, and how many files are new, changed or
      removed since.

  punks-cli search QUERY [FOLDER] [--json]
      List the sounds in FOLDER (default: the current folder) and below whose
      file name contains QUERY, ignoring case. Needs no index.

  punks-cli similar FILE [options]
      List the library sounds closest to FILE.

      --library FOLDER      Which library. Default: the one holding FILE or the
                            current folder.
      --start S --duration S
                            Use only this part of FILE, in seconds.
      --method compact      Fast; about 1 KB a sound (default).
      --method auditory     Copes better with other sounds in the background.
      --compare-methods     Show every method's results.
      --match attack|tail   Compare only the first 50 ms, or only the rest.
                            Compact only.
      --type NAME           Only this instrument: kick, snare, hihat, bass, ...
      --limit N             Results to show (default 10).
      --json                Machine-readable output.

      Keep a search as a test case by judging the results it just showed:
      --good 1,3 --bad 2 --note \"why\"

  punks-cli cases [--library FOLDER] [--json]
      Repeat every kept search and show where the judged sounds rank now.

Distance is 0 for identical sounds and about 1 for unrelated ones. It is not a
percentage, and distances from different methods cannot be compared.
";

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.is_empty() || args.iter().any(|a| a == "--help" || a == "-h") {
        print!("{HELP}");
        return ExitCode::SUCCESS;
    }
    match run(&args) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("punks-cli: {e}");
            ExitCode::FAILURE
        }
    }
}

fn run(args: &[String]) -> Result<(), String> {
    match args[0].as_str() {
        "index" => {
            let args = Args::parse(&args[1..], &[], &["--json", "--failures"])?;
            let folder = full_path(args.one("a folder to index")?)?;
            index(&args, &folder)
        }
        "rescan" => {
            let args = Args::parse(&args[1..], &[], &["--json", "--failures"])?;
            let folder = match args.optional()? {
                Some(named) => full_path(named)?,
                None => library_here()?,
            };
            index(&args, &folder)
        }
        "status" => status(Args::parse(&args[1..], &[], &["--json", "--failures"])?),
        "search" => search(Args::parse(&args[1..], &[], &["--json"])?),
        "similar" => similar(Args::parse(
            &args[1..],
            &[
                "--library",
                "--start",
                "--duration",
                "--method",
                "--match",
                "--type",
                "--limit",
                "--good",
                "--bad",
                "--note",
            ],
            &["--json", "--compare-methods"],
        )?),
        "cases" => cases(Args::parse(&args[1..], &["--library"], &["--json"])?),
        other => Err(format!("unknown command {other}; see punks-cli --help")),
    }
}

fn index(args: &Args, folder: &Path) -> Result<(), String> {
    let mut last = std::time::Instant::now();
    let mut shown = false;
    let (files, report) = similarity::index(
        folder,
        &mut |p| match p {
            Progress::Scanning => eprintln!("Looking for new and changed files"),
            // One line a second is enough for a person and bearable in a log.
            Progress::Analyzing { done, total } if done < total => {
                if !shown || last.elapsed().as_secs() >= 1 {
                    eprintln!("Analyzing {done} of {total}");
                    (shown, last) = (true, std::time::Instant::now());
                }
            }
            Progress::Analyzing { .. } => {}
        },
        &|| false,
    )
    .map_err(|e| e.to_string())?;
    if args.has("--json") {
        return print_json(&show::index_json(folder, &files, &report));
    }
    print(&show::index(&files, &report, args.has("--failures")))
}

fn status(args: Args) -> Result<(), String> {
    let root = match args.optional()? {
        Some(named) => {
            let folder = full_path(named)?;
            similarity::library_around(&folder)
                .ok_or_else(|| format!("{} has not been indexed yet", folder.display()))?
        }
        None => library_here()?,
    };
    let status = similarity::status(&root).map_err(|e| e.to_string())?;
    if args.has("--json") {
        return print_json(&show::status_json(&root, &status));
    }
    print(&show::status(&root, &status, args.has("--failures")))
}

/// The application's search by name, which covers the folder and needs no index.
fn search(args: Args) -> Result<(), String> {
    let (query, folder) = match args.all() {
        [query] if !query.is_empty() => (query, "."),
        [query, folder] if !query.is_empty() => (query, folder.as_str()),
        _ => return Err("expected part of a file name, and at most one folder".into()),
    };
    let folder = full_path(folder)?;
    let found =
        filesystem::search_directory_cancellable(&folder, query, SUPPORTED_EXTENSIONS, || false)
            .map_err(|e| format!("{}: {e}", folder.display()))?;
    if args.has("--json") {
        return print_json(&show::search_json(&folder, query, &found));
    }
    if found.is_empty() {
        eprintln!("Nothing to show.");
    }
    print(&show::search(&folder, &found))
}

fn similar(args: Args) -> Result<(), String> {
    let file = full_path(args.one("a sound to search with")?)?;
    if file.is_dir() {
        return Err(format!("{} is a folder; name one sound", file.display()));
    }
    let root = library(&args, Some(&file))?;
    let selection = match (args.number("--start")?, args.number("--duration")?) {
        (None, None) => None,
        (start, Some(length)) => Some((start.unwrap_or(0.0), length)),
        (Some(_), None) => return Err("--start also needs --duration".into()),
    };
    let part = match args.get("--match") {
        None | Some("all") => MatchPart::All,
        Some("attack") => MatchPart::Attack,
        Some("tail") => MatchPart::Tail,
        Some(other) => return Err(format!("--match: expected attack or tail, got {other}")),
    };
    let methods = match (args.get("--method"), args.has("--compare-methods")) {
        (Some(_), true) => return Err("choose --method or --compare-methods, not both".into()),
        (None, true) if part != MatchPart::All => {
            return Err("only the compact method can match one part".into())
        }
        (None, true) => SearchMethod::ALL.to_vec(),
        (name, false) => {
            let name = name.unwrap_or("compact");
            let found = SearchMethod::ALL.into_iter().find(|m| m.name() == name);
            vec![found.ok_or_else(|| format!("--method: no method called {name}"))?]
        }
    };
    let limit = args.number("--limit")?.unwrap_or(10.0);
    if limit < 1.0 || limit.fract() != 0.0 {
        return Err("--limit: expected a whole number above 0".into());
    }
    let judged = [args.ranks("--good")?, args.ranks("--bad")?];
    let judging = judged.iter().any(|j| !j.is_empty());
    if judging && methods.len() > 1 {
        return Err("judge one method's results at a time, with --method".into());
    }
    if !judging && args.get("--note").is_some() {
        return Err("--note goes with --good or --bad".into());
    }

    let linda = Analyzer::new();
    let query = Query {
        path: file,
        selection,
    };
    let prepared = query.prepare(&linda).map_err(|e| e.to_string())?;
    let mut sounds = open(&root)?;
    let instrument = args.get("--type");
    let mut results: Vec<(SearchMethod, Vec<Match>)> = Vec::new();
    for method in methods {
        let found = sounds
            .search(&prepared, method, part, instrument, limit as usize)
            .map_err(|e| e.to_string())?;
        results.push((method, found));
    }
    if args.has("--json") {
        print_json(&show::similar_json(
            &root, &query, &prepared, part, &results,
        ))?;
    } else {
        print(&show::similar(&root, prepared.active_ms, &results))?;
    }
    if !judging {
        return Ok(());
    }

    let (method, found) = &results[0];
    let labels = |ranks: &[usize]| -> Result<Vec<Label>, String> {
        let pick = |&r: &usize| {
            let m = found.get(r - 1);
            m.map(Label::from)
                .ok_or_else(|| format!("there is no result {r}"))
        };
        ranks.iter().map(pick).collect()
    };
    if judged[0].iter().any(|r| judged[1].contains(r)) {
        return Err("a result cannot be both good and bad".into());
    }
    let mut kept = Cases::load(&root)?;
    kept.cases.push(Case {
        query_content: similarity::content_of(&query.path),
        query,
        method: *method,
        part,
        instrument: instrument.map(String::from),
        note: args.get("--note").unwrap_or_default().into(),
        good: labels(&judged[0])?,
        bad: labels(&judged[1])?,
        saved_unix: std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_secs()),
    });
    kept.save(&root)?;
    eprintln!("Kept as case {}.", kept.cases.len());
    Ok(())
}

fn cases(args: Args) -> Result<(), String> {
    args.none()?;
    let root = library(&args, None)?;
    let kept = Cases::load(&root)?;
    if kept.cases.is_empty() && !args.has("--json") {
        return print("No searches kept yet. Add --good or --bad to a search.\n");
    }
    let linda = Analyzer::new();
    let mut sounds = open(&root)?;
    let replayed: Vec<_> = kept
        .cases
        .iter()
        .map(|c| similarity::replay(&mut sounds, &linda, c).map_err(|e| e.to_string()))
        .collect();
    if args.has("--json") {
        return print_json(&show::cases_json(&kept.cases, &replayed));
    }
    print(&show::cases(&kept.cases, &replayed))
}

fn library_here() -> Result<PathBuf, String> {
    let here = std::env::current_dir().map_err(|e| e.to_string())?;
    similarity::library_around(&here).ok_or_else(|| "no library here; name a folder".into())
}

fn open(root: &Path) -> Result<SoundIndex, String> {
    SoundIndex::open(root).map_err(|e| e.to_string())
}

/// `--library`, or the library around the query, or around the current folder.
fn library(args: &Args, file: Option<&Path>) -> Result<PathBuf, String> {
    if let Some(named) = args.get("--library") {
        return full_path(named);
    }
    let here = std::env::current_dir().map_err(|e| e.to_string())?;
    file.and_then(similarity::library_around)
        .or_else(|| similarity::library_around(&here))
        .ok_or_else(|| "no library here; name one with --library".into())
}

/// Absolute, so that kept searches and results work from any folder. Unlike
/// `canonicalize`, this leaves Windows paths in the form people type.
fn full_path(path: &str) -> Result<PathBuf, String> {
    let full = std::path::absolute(path).map_err(|e| format!("{path}: {e}"))?;
    match full.exists() {
        true => Ok(full),
        false => Err(format!("{path}: not found")),
    }
}

/// A closed pipe, as in `| head`, is not an error worth reporting.
fn print(text: &str) -> Result<(), String> {
    match std::io::stdout().write_all(text.as_bytes()) {
        Err(e) if e.kind() != std::io::ErrorKind::BrokenPipe => Err(e.to_string()),
        _ => Ok(()),
    }
}

fn print_json(value: &serde_json::Value) -> Result<(), String> {
    print(&format!("{value:#}\n"))
}
