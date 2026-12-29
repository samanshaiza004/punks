use punks_audio::{PlaybackEngine, PlaybackStatus};
use std::path::PathBuf;
use std::time::{Duration, Instant};

fn wait_for(
    engine: &mut PlaybackEngine,
    timeout: Duration,
    mut ready: impl FnMut(&PlaybackEngine) -> bool,
) -> bool {
    let start = Instant::now();
    while start.elapsed() < timeout {
        let _ = engine.poll();
        if ready(engine) {
            return true;
        }
        std::thread::sleep(Duration::from_millis(2));
    }
    false
}

fn main() {
    let path: PathBuf = std::env::args()
        .nth(1)
        .unwrap_or_else(|| {
            r"C:\Users\saman\AppData\Local\Temp\opencode\punks-long\long-30min.wav".into()
        })
        .into();
    let mut engine = PlaybackEngine::new().expect("audio device");
    // Let the engine pick a non-default device? no.
    let t = Instant::now();
    engine.play(&path);
    let started = wait_for(&mut engine, Duration::from_secs(20), |e| {
        matches!(e.status(), PlaybackStatus::Playing { .. })
    });
    println!(
        "play_ready={started} elapsed_ms={}",
        t.elapsed().as_millis()
    );
    std::thread::sleep(Duration::from_millis(300));

    for target_s in [120.25_f64, 600.0, 240.5, 610.0, 1500.0] {
        let t = Instant::now();
        engine.seek_to(Duration::from_secs_f64(target_s));
        let reached = wait_for(
            &mut engine,
            Duration::from_secs(20),
            |e| matches!(e.status(), PlaybackStatus::Playing { position, .. } if position.as_secs_f64() >= target_s - 1.0),
        );
        let status = engine.status();
        let pos = match status {
            PlaybackStatus::Playing { position, .. } => position.as_secs_f64(),
            PlaybackStatus::Loading { .. } => -1.0,
            PlaybackStatus::Paused { position, .. } => -position.as_secs_f64(),
            PlaybackStatus::Idle => -2.0,
        };
        println!(
            "seek target={target_s} reached={reached} wall_ms={} position={pos:.3}",
            t.elapsed().as_millis()
        );
        std::thread::sleep(Duration::from_millis(100));
    }

    // Rapid scrub across targets, latest wins.
    let targets = [10.0, 900.0, 300.0, 1200.0, 5.0];
    let t = Instant::now();
    for target_s in targets {
        engine.seek_to(Duration::from_secs_f64(target_s));
        std::thread::sleep(Duration::from_millis(1));
    }
    let reached = wait_for(
        &mut engine,
        Duration::from_secs(20),
        |e| matches!(e.status(), PlaybackStatus::Playing { position, .. } if (position.as_secs_f64() - 5.0).abs() < 0.5),
    );
    println!(
        "scrub reached={reached} wall_ms={} status={:?}",
        t.elapsed().as_millis(),
        engine.status()
    );
    engine.stop();
}
