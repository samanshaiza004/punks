//! Runs the real program on a small generated library.

use std::path::{Path, PathBuf};
use std::process::{Command, Output};

fn punks(args: &[&str], folder: &Path) -> Output {
    Command::new(env!("CARGO_BIN_EXE_punks-cli"))
        .args(args)
        .current_dir(folder)
        .output()
        .unwrap()
}

fn text(o: &Output) -> String {
    assert!(o.status.success(), "{}", String::from_utf8_lossy(&o.stderr));
    String::from_utf8(o.stdout.clone()).unwrap()
}

fn tone(path: PathBuf, hz: f32) {
    let data: Vec<u8> = (0..22_050)
        .map(|i| i as f32 / 44_100.0)
        .map(|t| 0.8 * (std::f32::consts::TAU * hz * t).sin() * (-t * 12.0).exp())
        .flat_map(|v| ((v * 32767.0) as i16).to_le_bytes())
        .collect();
    let mut out = b"RIFF".to_vec();
    out.extend((36 + data.len() as u32).to_le_bytes());
    out.extend(b"WAVEfmt \x10\0\0\0\x01\0\x01\0\x44\xac\0\0\x88\x58\x01\0\x02\0\x10\0data");
    out.extend((data.len() as u32).to_le_bytes());
    out.extend(data);
    std::fs::write(path, out).unwrap();
}

#[test]
fn index_search_judge_and_repeat() {
    let dir = std::env::temp_dir().join(format!("punks-cli-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    tone(dir.join("query.wav"), 60.0);
    tone(dir.join("near é.wav"), 62.0);
    tone(dir.join("far.wav"), 900.0);

    let early = punks(&["similar", "query.wav", "--library", "."], &dir);
    assert!(!early.status.success());
    assert!(String::from_utf8_lossy(&early.stderr).contains("not been indexed"));

    let report: serde_json::Value =
        serde_json::from_str(&text(&punks(&["index", ".", "--json"], &dir))).unwrap();
    assert_eq!(report["searchable_sounds"], 3);

    // The library is found from the query's own folder.
    let found = text(&punks(&["similar", "query.wav"], &dir));
    let (near, far) = (found.find("near é.wav"), found.find("far.wav"));
    assert!(near.unwrap() < far.unwrap(), "{found}");

    let json = text(&punks(
        &["similar", "query.wav", "--compare-methods", "--json"],
        &dir,
    ));
    let json: serde_json::Value = serde_json::from_str(&json).unwrap();
    let methods = json["methods"].as_array().unwrap();
    assert_eq!(methods.len(), 2);
    assert_eq!(
        methods[0]["results"][0]["parts"]["attack"]["status"],
        "measured"
    );
    assert_eq!(
        methods[1]["results"][0]["parts"]["attack"]["status"],
        "not_applicable"
    );

    let bad = punks(&["similar", "query.wav", "--good", "9"], &dir);
    assert!(!bad.status.success(), "there is no ninth result");
    let judge = [
        "similar",
        "query.wav",
        "--good",
        "1",
        "--bad",
        "2",
        "--note",
        "tuned",
    ];
    text(&punks(&judge, &dir));
    let cases = text(&punks(&["cases"], &dir));
    assert!(cases.contains("query.wav: tuned"), "{cases}");
    assert!(cases.contains("1 of 1"), "{cases}");

    assert!(!punks(&["similar", "query.wav", "--methd", "x"], &dir)
        .status
        .success());
    std::fs::remove_dir_all(&dir).unwrap();
}
