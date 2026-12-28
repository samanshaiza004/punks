//! The application's core and the command line are equal clients: the same
//! folder gives the same answers through either, with no audio device.

use std::path::{Path, PathBuf};
use std::process::{Command, Output};
use std::sync::Arc;
use std::time::{Duration, Instant};

use punks_core::config::PunksConfig;
use punks_core::{MatchPart, SampleBrowser, SimilarStatus};
use serde_json::Value;

fn cli(args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_punks-cli"))
        .args(args)
        .output()
        .unwrap()
}

fn json(args: &[&str]) -> Value {
    let o = cli(args);
    assert!(o.status.success(), "{}", String::from_utf8_lossy(&o.stderr));
    serde_json::from_slice(&o.stdout).unwrap()
}

/// A decaying mix of two sines, 16-bit mono.
fn wav(path: PathBuf, seconds: f32, hz: f32, over: f32, decay: f32) {
    let tau = std::f32::consts::TAU;
    let data: Vec<u8> = (0..(seconds * 44_100.0) as usize)
        .map(|i| i as f32 / 44_100.0)
        .map(|t| ((tau * hz * t).sin() + (tau * over * t).sin()) * 0.4 * (-t * decay).exp())
        .flat_map(|v| ((v * 32767.0) as i16).to_le_bytes())
        .collect();
    let mut out = b"RIFF".to_vec();
    out.extend((36 + data.len() as u32).to_le_bytes());
    out.extend(b"WAVEfmt \x10\0\0\0\x01\0\x01\0\x44\xac\0\0\x88\x58\x01\0\x02\0\x10\0data");
    out.extend((data.len() as u32).to_le_bytes());
    out.extend(data);
    std::fs::write(path, out).unwrap();
}

struct Folder(PathBuf);

impl Folder {
    fn new(name: &str) -> Folder {
        let root = std::env::temp_dir().join(format!("punks-parity-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(root.join("Drums")).unwrap();
        wav(root.join("query.wav"), 0.5, 60.0, 120.0, 10.0);
        for i in 0..12 {
            let n = i as f32;
            wav(
                root.join(format!("Drums/Kick {i:02}.wav")),
                0.3 + 0.05 * n,
                55.0 + 17.0 * n,
                130.0 + 201.0 * n,
                4.0 + n,
            );
        }
        wav(root.join("long kick.wav"), 4.5, 60.0, 90.0, 0.5);
        wav(root.join("silent.wav"), 0.5, 0.0, 0.0, 1.0);
        std::fs::write(root.join("broken kick.wav"), b"not audio").unwrap();
        Folder(root)
    }

    fn text(&self) -> &str {
        self.0.to_str().unwrap()
    }

    fn file(&self, name: &str) -> String {
        self.0.join(name).to_str().unwrap().to_owned()
    }
}

impl Drop for Folder {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn app(folder: &Folder) -> SampleBrowser {
    let mut b = SampleBrowser::without_audio(&PunksConfig::default(), Arc::new(|| {})).unwrap();
    assert!(!b.audio_available());
    b.open_directory(&folder.0).unwrap();
    b
}

fn settle(b: &mut SampleBrowser, check: impl Fn(&SampleBrowser) -> bool) {
    let deadline = Instant::now() + Duration::from_secs(60);
    loop {
        if !b.poll().pending && check(b) {
            return;
        }
        assert!(Instant::now() < deadline, "never settled");
        std::thread::sleep(Duration::from_millis(5));
    }
}

fn find(b: &mut SampleBrowser, reference: &str, part: MatchPart) -> SimilarStatus {
    b.find_similar(Path::new(reference), part);
    settle(b, |b| {
        b.similar()
            .is_some_and(|s| s.status != SimilarStatus::Searching)
    });
    b.similar().unwrap().status.clone()
}

/// Paths below `root`, so that two copies of a folder can be compared.
fn below<'a>(root: &Path, paths: impl Iterator<Item = &'a Path>) -> Vec<PathBuf> {
    paths
        .map(|p| p.strip_prefix(root).unwrap().to_path_buf())
        .collect()
}

fn rows(root: &Path, b: &SampleBrowser) -> Vec<PathBuf> {
    below(root, b.rows().iter().map(|e| e.path.as_path()))
}

/// The same, for the `path` of each result in the command line's JSON.
fn listed(root: &Path, results: &Value) -> Vec<PathBuf> {
    let results = results.as_array().unwrap().iter();
    below(
        root,
        results.map(|r| Path::new(r["path"].as_str().unwrap())),
    )
}

#[test]
fn the_application_and_the_command_line_agree() {
    // One folder indexed by each client.
    let by_cli = Folder::new("cli");
    let by_app = Folder::new("app");
    let report = json(&["index", by_cli.text(), "--json"]);
    let mut b = app(&by_app);
    b.index_sounds();
    settle(&mut b, |b| b.index_report().is_some());
    let other = &b.index_report().unwrap().1;
    assert_eq!(report["searchable_sounds"], other.sounds);
    assert_eq!(
        report["skipped"],
        serde_json::to_value(&other.skipped).unwrap()
    );
    assert_eq!(other.skipped["too_long"], 1);
    assert_eq!(other.skipped["silent"], 1);
    assert_eq!(other.failed.len(), 1);
    let failed = other.failed.iter().map(|f| f.0.as_path());
    assert_eq!(
        listed(&by_cli.0, &report["failed"]),
        below(&by_app.0, failed)
    );

    let status = json(&["status", by_app.text(), "--json"]);
    for key in ["searchable_sounds", "skipped", "files"] {
        assert_eq!(status[key], report[key], "{key}");
    }
    assert_eq!(status["stale_files"], 0);

    // The same ranking for the same reference, whoever built the index.
    for folder in [&by_cli, &by_app] {
        let mut b = app(folder);
        let reference = folder.file("query.wav");
        for (part, name) in [
            (MatchPart::All, "all"),
            (MatchPart::Attack, "attack"),
            (MatchPart::Tail, "tail"),
        ] {
            assert_eq!(find(&mut b, &reference, part), SimilarStatus::Ready);
            let found = json(&[
                "similar", &reference, "--match", name, "--limit", "200", "--json",
            ]);
            let ranked = rows(&folder.0, &b);
            assert_eq!(ranked.len(), 12);
            assert_eq!(
                listed(&folder.0, &found["methods"][0]["results"]),
                ranked,
                "{name}"
            );
        }

        // Both refuse a reference over four seconds.
        let long = folder.file("long kick.wav");
        let refused = find(&mut b, &long, MatchPart::All);
        assert!(
            matches!(&refused, SimilarStatus::Failed(why) if why.starts_with("Longer than 4 seconds")),
            "{refused:?}"
        );
        let o = cli(&["similar", &long]);
        assert!(!o.status.success());
        assert!(String::from_utf8_lossy(&o.stderr).contains("longer than 4 seconds"));

        // Search by name.
        b.search("KICK");
        settle(&mut b, |b| !b.is_searching());
        let found = json(&["search", "KICK", folder.text(), "--json"]);
        let named = rows(&folder.0, &b);
        assert_eq!(named.len(), 14);
        assert_eq!(listed(&folder.0, &found["results"]), named);
    }
}

#[test]
fn status_and_rescan_follow_the_files() {
    let f = Folder::new("status");
    assert!(!cli(&["status", f.text()]).status.success());
    // Searching by name needs no index, and does not make one.
    let found = json(&["search", "kick 03", f.text(), "--json"]);
    assert_eq!(found["results"].as_array().unwrap().len(), 1);
    assert!(!f.0.join(".punks").exists());

    json(&["index", f.text(), "--json"]);
    wav(f.0.join("added.wav"), 0.4, 80.0, 300.0, 8.0);
    wav(f.0.join("Drums/Kick 00.wav"), 0.9, 80.0, 500.0, 8.0);
    std::fs::remove_file(f.0.join("Drums/Kick 01.wav")).unwrap();
    let status = json(&["status", &f.file("Drums"), "--json"]);
    let counts = ["new", "changed", "removed", "stale_files"].map(|k| status[k].as_u64());
    assert_eq!(counts, [Some(1), Some(1), Some(1), Some(3)]);

    // Without a folder, the library around the current one.
    let o = Command::new(env!("CARGO_BIN_EXE_punks-cli"))
        .args(["rescan", "--json"])
        .current_dir(f.0.join("Drums"))
        .output()
        .unwrap();
    assert!(o.status.success(), "{}", String::from_utf8_lossy(&o.stderr));
    let report: Value = serde_json::from_slice(&o.stdout).unwrap();
    assert_eq!((&report["new"], &report["gone"]), (&1.into(), &1.into()));
    let status = json(&["status", f.text(), "--json"]);
    assert_eq!(status["stale_files"], 0);
}
