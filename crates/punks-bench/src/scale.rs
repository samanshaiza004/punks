//! What search costs at library size: how much a shortlist loses, how fast an
//! exact scan is, and whether the detailed representation should be stored or
//! recomputed. Accuracy belongs to `run`; nothing here picks an algorithm.

use std::collections::BTreeMap;
use std::fmt::Write;
use std::path::Path;
use std::time::Instant;

use crate::corpus::{load_file, Corpus, Entry, Pcm};
use crate::dsp::{squared, Rng};
use crate::engine::{systems, Bank};
use crate::methods::Clip;
use crate::run::{pick_queries, seed_of};
use crate::stats::mean;
use crate::transforms::{self, Material, Task};
use punks_core::similarity::parallel;

const COARSE: [(&str, &[&str]); 5] = [
    ("mfcc-stats", &["mfcc-stats"]),
    ("grid-floor40", &["grid-floor40"]),
    ("grid-u8", &["grid-u8"]),
    ("image-lite", &["image-lite"]),
    ("blend-2", &["grid-floor40", "mfcc-stats"]),
];
const FINE: &str = "blend-3";
const SIZES: [usize; 5] = [50, 100, 200, 500, 1000];
const TOP: usize = 10;

pub fn run(corpus: &Corpus, pcm: &Pcm, entries: &[Entry], wanted: usize) -> Result<String, String> {
    let load = |i: usize| pcm.load(entries[i].audio);
    let mut out = String::new();
    let w = &mut out;

    let systems = systems(Some(&["blend-3", "grid-u8", "image-lite"]))?;
    let start = Instant::now();
    let bank = Bank::build(&systems, entries.len(), |i| load(i).map(Clip::new))?;
    let seconds = start.elapsed().as_secs_f32();
    let files: usize = corpus.scan.formats.values().map(|t| t.decoded).sum();
    let _ = writeln!(
        w,
        "{} samples.\n\nIndexing, all cores: decoding {:.0} files/s, features {:.0} samples/s.",
        entries.len(),
        files as f32 / corpus.scan.decode_wall_seconds.max(1e-3),
        entries.len() as f32 / seconds
    );

    // Shortlist loss: how much of the full ranking's top 10 does each cheap
    // scan keep, for clean and for damaged queries?
    let queries = pick_queries(entries, wanted, |_| true);
    let moderate = |task: Task| -> Vec<transforms::Condition> {
        let mut all = transforms::all();
        all.retain(|c| c.task == task && c.level == Some(1));
        all
    };
    let kinds = [
        ("clean", Vec::new()),
        ("processed", moderate(Task::KnownItem)),
        ("in music", moderate(Task::Isolation)),
    ];
    let beds: Vec<_> = corpus.beds.iter().collect();
    // [query][kind][coarse][size] -> share kept.
    let kept: Vec<Vec<Vec<Vec<f32>>>> = parallel(queries.len(), |q| {
        let e = &entries[queries[q]];
        let mut rng = Rng::new(seed_of(e) ^ 0x5ca1e);
        let x = load(queries[q])?;
        let other = load(rng.below(entries.len()))?;
        let bed = match beds.is_empty() {
            true => vec![0.0; 1],
            false => pcm.load(beds[rng.below(beds.len())].audio)?,
        };
        let material = Material {
            x: &x,
            other: &other,
            bed: &bed,
        };
        Ok(kinds
            .iter()
            .map(|(_, conditions)| {
                let y = match conditions.len() {
                    0 => x.clone(),
                    n => conditions[rng.below(n)].query(&material, seed_of(e)),
                };
                let y = bank.extract(&Clip::new(y));
                let fine = systems.iter().find(|s| s.name == FINE).expect("listed");
                let mut want = bank.search(fine, &y);
                want.truncate(TOP);
                COARSE
                    .iter()
                    .map(|(_, parts)| {
                        let near = bank.nearest(parts, &y, SIZES[SIZES.len() - 1]);
                        SIZES
                            .iter()
                            .map(|&n| {
                                let head = &near[..n.min(near.len())];
                                mean(want.iter().map(|i| f32::from(head.contains(i))))
                            })
                            .collect()
                    })
                    .collect()
            })
            .collect())
    })
    .into_iter()
    .collect::<Result<_, String>>()?;
    let _ = writeln!(
        w,
        "\nShare of {FINE}'s top {TOP} that survives a shortlist, %: clean / processed / in music, {} queries\n\n| shortlist by | {} |\n|---|{}",
        queries.len(),
        SIZES.map(|n| n.to_string()).join(" | "),
        "---|".repeat(SIZES.len())
    );
    for (c, (name, _)) in COARSE.iter().enumerate() {
        let cells: Vec<String> = (0..SIZES.len())
            .map(|n| {
                let parts: Vec<String> = (0..kinds.len())
                    .map(|k| format!("{:.0}", 100.0 * mean(kept.iter().map(|q| q[k][c][n]))))
                    .collect();
                parts.join(" / ")
            })
            .collect();
        let _ = writeln!(w, "| {name} | {} |", cells.join(" | "));
    }

    let _ = writeln!(
        w,
        "\nExact scan of a flat 256-value index, one thread, best of 5\n\n| samples | f32 | u8 |\n|---|---|---|"
    );
    for n in [10_000, 50_000, 100_000, 250_000] {
        let (a, b) = flat_scan(n);
        let _ = writeln!(
            w,
            "| {n} | {a:.1} ms, {:.0} MiB | {b:.1} ms, {:.0} MiB |",
            (n * 1024) as f32 / 1048576.0,
            (n * 256) as f32 / 1048576.0
        );
    }

    let _ = writeln!(w, "\n{}", recompute(entries));
    if let Some(bytes) = peak_memory() {
        let _ = writeln!(
            w,
            "Peak memory of this run, which holds every representation at once: {:.0} MiB.",
            bytes as f32 / 1048576.0
        );
    }
    Ok(out)
}

/// Milliseconds to compare one query with `n` descriptors as floats and bytes.
fn flat_scan(n: usize) -> (f32, f32) {
    let mut rng = Rng::new(1);
    let bytes: Vec<u8> = (0..n * 256).map(|_| rng.next() as u8).collect();
    let floats: Vec<f32> = bytes.iter().map(|b| *b as f32 / 255.0).collect();
    let best = |f: &dyn Fn() -> f32| {
        (0..5)
            .map(|_| {
                let start = Instant::now();
                std::hint::black_box(f());
                start.elapsed().as_secs_f32() * 1000.0
            })
            .fold(f32::INFINITY, f32::min)
    };
    let a = best(&|| {
        let q = &floats[..256];
        let each = floats.as_chunks::<256>().0.iter().map(|v| squared(q, v));
        each.fold(f32::INFINITY, f32::min)
    });
    let b = best(&|| {
        let q = &bytes[..256];
        let each = bytes.as_chunks::<256>().0.iter().map(|v| {
            let squares = q.iter().zip(v).map(|(x, y)| (*x as i32 - *y as i32).pow(2));
            squares.sum::<i32>()
        });
        each.min().unwrap_or(0) as f32
    });
    (a, b)
}

/// Time to decode a shortlist's files and rebuild the detailed image, against
/// comparing stored ones.
fn recompute(entries: &[Entry]) -> String {
    const N: usize = 200;
    let mut order: Vec<usize> = (0..entries.len()).collect();
    Rng::new(99).shuffle(&mut order);
    order.truncate(N);
    let pass = |n: usize| {
        let start = Instant::now();
        let done = parallel(n, |i| load_file(&entries[order[i]].path).is_ok());
        let read = start.elapsed().as_secs_f32() * 1000.0;
        (read, done.into_iter().filter(|ok| *ok).count())
    };
    let (first, ok) = pass(order.len());
    let (second, _) = pass(order.len());
    let mut folders: BTreeMap<&Path, usize> = BTreeMap::new();
    for &i in &order {
        if let Some(p) = entries[i].path.parent() {
            *folders.entry(p).or_default() += 1;
        }
    }
    format!(
        "Decoding a {N}-sample shortlist from its files, spread over {} folders, all cores: {first:.0} ms the first time, {second:.0} ms straight after ({ok} files read). The first figure is only cold if the operating system had dropped those files from its cache.",
        folders.len()
    )
}

#[cfg(windows)]
fn peak_memory() -> Option<usize> {
    use windows_sys::Win32::System::ProcessStatus::{
        K32GetProcessMemoryInfo, PROCESS_MEMORY_COUNTERS,
    };
    use windows_sys::Win32::System::Threading::GetCurrentProcess;
    let size = std::mem::size_of::<PROCESS_MEMORY_COUNTERS>() as u32;
    // SAFETY: the struct is plain data and `size` is its real size.
    unsafe {
        let mut counters: PROCESS_MEMORY_COUNTERS = std::mem::zeroed();
        counters.cb = size;
        (K32GetProcessMemoryInfo(GetCurrentProcess(), &mut counters, size) != 0)
            .then_some(counters.PeakWorkingSetSize)
    }
}

#[cfg(not(windows))]
fn peak_memory() -> Option<usize> {
    let status = std::fs::read_to_string("/proc/self/status").ok()?;
    let line = status.lines().find(|l| l.starts_with("VmHWM:"))?;
    let kib: usize = line.split_whitespace().nth(1)?.parse().ok()?;
    Some(kib * 1024)
}
