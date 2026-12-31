//! Where the time of Find similar goes, on a made library.
//! `cargo run --release -p punks-core --example find_similar_stages -- FOLDER COUNT`
//! makes the library in FOLDER unless it is there.

use punks_core::similarity::{index, MatchPart, Query, SearchMethod, SoundIndex};
use std::path::Path;
use std::time::Instant;

fn wav(i: usize) -> Vec<u8> {
    let rate = 44_100u32;
    let (hz, decay) = (40.0 + (i % 97) as f32 * 31.0, 4.0 + (i % 41) as f32);
    let mut noise = i as u32 + 1;
    let data: Vec<u8> = (0..rate as usize * (1 + i % 4) / 4)
        .flat_map(|n| {
            let t = n as f32 / rate as f32;
            noise = noise.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
            let hiss = (noise as f32 / u32::MAX as f32 - 0.5) * (i % 7) as f32 / 7.0;
            let tone = (std::f32::consts::TAU * hz * t).sin() * 0.5;
            (((tone + hiss) * (-t * decay).exp() * 30_000.0) as i16).to_le_bytes()
        })
        .collect();
    let mut out = b"RIFF".to_vec();
    out.extend((36 + data.len() as u32).to_le_bytes());
    out.extend(b"WAVEfmt \x10\0\0\0\x01\0\x01\0");
    out.extend(rate.to_le_bytes());
    out.extend((rate * 2).to_le_bytes());
    out.extend(b"\x02\0\x10\0data");
    out.extend((data.len() as u32).to_le_bytes());
    out.extend(data);
    out
}

fn timed<T>(name: &str, f: impl FnOnce() -> T) -> T {
    let at = Instant::now();
    let out = f();
    println!("{name:<34}{:>9.1} ms", at.elapsed().as_secs_f64() * 1e3);
    out
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let (folder, count) = (Path::new(&args[1]), args[2].parse::<usize>().unwrap());
    if !folder.exists() {
        std::fs::create_dir_all(folder).unwrap();
        for i in 0..count {
            std::fs::write(folder.join(format!("{i:05}.wav")), wav(i)).unwrap();
        }
        timed("index the library", || {
            index(folder, &mut |_| {}, &|| false).unwrap()
        });
    }
    let file = |i: usize| Query {
        path: folder.join(format!("{i:05}.wav")),
        selection: None,
    };
    let linda = timed("make the analyzer", linda::Analyzer::new);
    let query = timed("analyze the reference", || file(5).prepare(&linda).unwrap());
    timed("decode it for its waveform", || {
        punks_audio::decode_file(&file(5).path).unwrap()
    });
    let mut index = timed("open the index", || SoundIndex::open(folder).unwrap());
    let find = |index: &mut SoundIndex, query: &_| {
        index
            .search(query, SearchMethod::Compact, MatchPart::All, None, 200)
            .unwrap()
    };
    let found = timed("first ranking, reads the index", || {
        find(&mut index, &query)
    });
    let mut shapes = timed("read the shapes", || index.shapes(&found));
    println!(
        "{} of {} shapes are there",
        shapes.iter().flatten().count(),
        found.len()
    );
    shapes.iter_mut().for_each(|s| *s = None);
    timed("measure all shapes anew", || {
        index.measure_shapes(&found, &mut shapes, &|| false, &|| ())
    });
    let mut warm: Vec<f64> = (0..100)
        .map(|i| {
            let at = Instant::now();
            let query = file(i * 7 % count).prepare(&linda).unwrap();
            let found = find(&mut index, &query);
            std::hint::black_box(index.shapes(&found));
            at.elapsed().as_secs_f64() * 1e3
        })
        .collect();
    warm.sort_by(f64::total_cmp);
    println!(
        "warm search, whole: median {:.1} ms, 95th {:.1} ms",
        warm[50], warm[95]
    );
}
