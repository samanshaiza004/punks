use caliber_ffi::*;
use punks_caliber::*;
use serde_json::{json, Value};
use std::{
    path::PathBuf,
    sync::{
        atomic::{AtomicU64, Ordering},
        mpsc,
    },
    time::{Duration, Instant},
};
struct Fixture(PathBuf);
impl Fixture {
    fn new(count: usize) -> Self {
        static N: AtomicU64 = AtomicU64::new(0);
        let p = std::env::temp_dir().join(format!(
            "punks-contract-{}-{}",
            std::process::id(),
            N.fetch_add(1, Ordering::Relaxed)
        ));
        std::fs::create_dir_all(&p).unwrap();
        for i in 0..count {
            std::fs::write(p.join(format!("kick-{i:04}.wav")), b"invalid audio").unwrap();
        }
        Self(p)
    }
}
impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}
struct Client {
    session: *mut PunksSession,
    context: *mut CaliberContext,
    waiter: Option<std::thread::JoinHandle<()>>,
    rx: mpsc::Receiver<()>,
}
impl Client {
    fn new() -> Self {
        let mut session = std::ptr::null_mut();
        let mut context = std::ptr::null_mut();
        assert_eq!(
            unsafe { punks_create(1, 3, &mut session, &mut context) },
            CaliberStatus::Ok
        );
        let (tx, rx) = mpsc::sync_channel(1);
        let address = context as usize;
        let waiter = std::thread::spawn(move || {
            let context = address as *mut CaliberContext;
            let mut sequence = 0;
            loop {
                let status = unsafe { caliber_context_wait_wake(context, sequence, &mut sequence) };
                if status == CaliberStatus::Stopped {
                    break;
                }
                assert_eq!(status, CaliberStatus::Ok);
                let _ = tx.try_send(());
            }
        });
        Self {
            session,
            context,
            waiter: Some(waiter),
            rx,
        }
    }
    fn send(&self, value: Value) {
        let data = serde_json::to_vec(&value).unwrap();
        assert_eq!(
            unsafe { punks_dispatch(self.session, data.as_ptr(), data.len()) },
            CaliberStatus::Ok
        );
    }
    fn state(&self) -> Option<(u64, State)> {
        let mut p = CaliberStatePublication::default();
        if unsafe { caliber_context_read_latest_state(self.context, &mut p) } != CaliberStatus::Ok {
            return None;
        }
        let result =
            serde_json::from_slice(unsafe { std::slice::from_raw_parts(p.data, p.len) }).unwrap();
        let rev = p.revision;
        unsafe { caliber_state_publication_release(&mut p) };
        Some((rev, result))
    }
    fn map(&self, r: Resource) -> SoundMap {
        let mut view = CaliberResourceView::default();
        assert_eq!(
            unsafe { caliber_context_map_resource(self.context, r.id, r.generation, &mut view) },
            CaliberStatus::Ok
        );
        let bytes = unsafe { std::slice::from_raw_parts(view.data, view.len) };
        let map = serde_json::from_slice(bytes).unwrap();
        unsafe { caliber_resource_release(&mut view) };
        map
    }
    fn wait(&self, check: impl Fn(&State) -> bool) -> (u64, State) {
        let deadline = Instant::now() + Duration::from_secs(20);
        loop {
            if let Some(s) = self.state() {
                if check(&s.1) {
                    return s;
                }
            }
            self.rx
                .recv_timeout(deadline.saturating_duration_since(Instant::now()))
                .expect("backend failed to publish expected state");
        }
    }
    fn open(&self, f: &Fixture) -> State {
        self.send(json!({"v":1,"op":"open","path":f.0}));
        self.wait(|s| s.total > 0 && !s.searching).1
    }
    fn window(&self, r: Resource) -> EntryWindow {
        let mut view = CaliberResourceView::default();
        assert_eq!(
            unsafe { caliber_context_map_resource(self.context, r.id, r.generation, &mut view) },
            CaliberStatus::Ok
        );
        let window =
            serde_json::from_slice(unsafe { std::slice::from_raw_parts(view.data, view.len) })
                .unwrap();
        unsafe { caliber_resource_release(&mut view) };
        window
    }
    /// Wait until every row of the entry window has its thumbnail.
    fn thumbnails(&self) -> (State, EntryWindow) {
        let deadline = Instant::now() + Duration::from_secs(20);
        loop {
            let state = self.wait(|s| s.ready).1;
            let window = self.window(state.entries);
            if window.entries.iter().all(|e| e.thumbnail.is_some()) {
                return (state, window);
            }
            self.rx
                .recv_timeout(deadline.saturating_duration_since(Instant::now()))
                .expect("thumbnails never arrived");
        }
    }
    fn stop(&mut self) {
        assert_eq!(unsafe { punks_stop(self.session) }, CaliberStatus::Ok);
        if let Some(w) = self.waiter.take() {
            w.join().unwrap();
        }
    }
}
impl Drop for Client {
    fn drop(&mut self) {
        if !self.session.is_null() {
            self.stop();
            assert_eq!(unsafe { punks_destroy(self.session) }, CaliberStatus::Ok);
        }
    }
}
#[test]
fn bounded_windows_selection_search_and_errors_use_the_real_transport() {
    let f = Fixture::new(2300);
    let c = Client::new();
    let s = c.open(&f);
    let w = c.window(s.entries);
    assert_eq!(s.total, 2300);
    assert_eq!(w.entries.len(), 128);
    let row = &w.entries[0];
    c.send(json!({"v":1,"op":"select","id":row.id,"index":row.index,"listing_revision":s.listing_revision,"audition":true}));
    // These are not audio, and saying so takes over from "no output device".
    let selected = c.wait(|s| !s.error_file.is_empty()).1;
    assert_eq!(selected.selected.id, row.id);
    assert!(selected.error_file.ends_with("kick-0000.wav"));
    assert!(selected.error.starts_with("decode error"));
    assert!(selected.audio_error.contains("disabled"));
    c.send(json!({"v":1,"op":"search","query":"kick-0007"}));
    let searched = c.wait(|s| s.query == "kick-0007" && !s.searching).1;
    assert_eq!(searched.total, 1);
    let before = searched.listing_revision;
    c.send(
        json!({"v":1,"op":"select","id":row.id,"index":0,"listing_revision":s.listing_revision}),
    );
    let rejected = c.wait(|s| s.error.contains("Stale")).1;
    assert_eq!(rejected.listing_revision, before);
    assert_eq!(rejected.total, 1);
    c.send(json!({"v":1,"op":"open","path":f.0.join("missing")}));
    let failed = c
        .wait(|s| !s.error.is_empty() && !s.error.contains("Stale"))
        .1;
    assert_eq!(failed.total, 1);
}
#[test]
fn repeated_commands_are_ordered_and_idle_has_no_publication_timer() {
    let f = Fixture::new(10);
    let c = Client::new();
    let initial = c.open(&f);
    for request in 1..=32 {
        c.send(json!({"v":1,"op":"stop","request_id":request}));
    }
    let (revision, s) = c.wait(|s| s.last_request_id == 32);
    assert_eq!(s.command_sequence, initial.command_sequence + 32);
    // Quiet is measured once the rows' thumbnails have been published.
    c.thumbnails();
    let revision = revision.max(c.state().unwrap().0);
    std::thread::sleep(Duration::from_millis(30));
    let mut before = 0;
    assert_eq!(
        unsafe { caliber_context_wake_sequence(c.context, &mut before) },
        CaliberStatus::Ok
    );
    std::thread::sleep(Duration::from_millis(100));
    let mut after = 0;
    unsafe { caliber_context_wake_sequence(c.context, &mut after) };
    assert_eq!(before, after);
    assert_eq!(c.state().unwrap().0, revision);
}
#[test]
fn leases_survive_retirement_and_context_destruction_but_stale_handles_fail() {
    let f = Fixture::new(500);
    let mut c = Client::new();
    let s = c.open(&f);
    let mut lease = CaliberResourceView::default();
    assert_eq!(
        unsafe {
            caliber_context_map_resource(c.context, s.entries.id, s.entries.generation, &mut lease)
        },
        CaliberStatus::Ok
    );
    let saved = unsafe { std::slice::from_raw_parts(lease.data, lease.len) }.to_vec();
    for offset in [128, 256, 384, 0, 128] {
        c.send(json!({"v":1,"op":"window","offset":offset,"listing_revision":s.listing_revision}));
        c.wait(|state| state.offset == offset);
    }
    // The worker retires the oldest list just after publishing the state that
    // the last wait saw.
    let deadline = Instant::now() + Duration::from_secs(5);
    let status = loop {
        let mut stale = CaliberResourceView::default();
        let status = unsafe {
            caliber_context_map_resource(c.context, s.entries.id, s.entries.generation, &mut stale)
        };
        if status != CaliberStatus::Ok || Instant::now() >= deadline {
            break status;
        }
        unsafe { caliber_resource_release(&mut stale) };
        std::thread::sleep(Duration::from_millis(1));
    };
    assert!(matches!(
        status,
        CaliberStatus::Stale | CaliberStatus::NotFound
    ));
    let mut state_lease = CaliberStatePublication::default();
    unsafe { caliber_context_read_latest_state(c.context, &mut state_lease) };
    c.stop();
    assert_eq!(
        unsafe { punks_dispatch(c.session, std::ptr::null(), 0) },
        CaliberStatus::Stopped
    );
    assert_eq!(unsafe { punks_destroy(c.session) }, CaliberStatus::Ok);
    c.session = std::ptr::null_mut();
    assert_eq!(
        unsafe { std::slice::from_raw_parts(lease.data, lease.len) },
        saved
    );
    assert!(state_lease.len > 0);
    unsafe {
        caliber_resource_release(&mut lease);
        caliber_state_publication_release(&mut state_lease)
    };
    assert!(lease.lease.is_null());
    assert!(state_lease.lease.is_null());
}
#[test]
fn malformed_oversized_and_versioned_input_preserve_valid_domain_state() {
    let f = Fixture::new(1);
    let c = Client::new();
    let s = c.open(&f);
    let malformed = b"{broken";
    assert_eq!(
        unsafe { punks_dispatch(c.session, malformed.as_ptr(), malformed.len()) },
        CaliberStatus::Ok
    );
    c.wait(|s| s.error.starts_with("Invalid command"));
    c.send(json!({"v":99,"op":"up"}));
    let invalid = c.wait(|s| s.error.contains("Unsupported")).1;
    assert_eq!(invalid.directory, s.directory);
    let data = vec![0; MAX_COMMAND + 1];
    assert_eq!(
        unsafe { punks_dispatch(c.session, data.as_ptr(), data.len()) },
        CaliberStatus::LimitExceeded
    );
    let mut session = std::ptr::null_mut();
    let mut context = std::ptr::null_mut();
    assert_eq!(
        unsafe { punks_create(99, 0, &mut session, &mut context) },
        CaliberStatus::UnsupportedVersion
    );
    assert!(session.is_null());
}
#[test]
fn repeated_open_close_and_shutdown_during_search_are_clean() {
    let f = Fixture::new(1000);
    for _ in 0..8 {
        let c = Client::new();
        c.open(&f);
        for q in ["kick-0", "kick-1", "kick-2"] {
            c.send(json!({"v":1,"op":"search","query":q}));
        }
        drop(c);
    }
}

#[test]
fn waveform_resources_are_stable_across_transport_updates_and_reject_stale_seeks() {
    let c = Client::new();
    let first = c.wait(|s| s.ready).1;
    let reference = first.waveform;
    assert_ne!(reference.id, 0);
    let mut lease = CaliberResourceView::default();
    assert_eq!(
        unsafe {
            caliber_context_map_resource(c.context, reference.id, reference.generation, &mut lease)
        },
        CaliberStatus::Ok
    );
    let waveform: WaveformWindow =
        serde_json::from_slice(unsafe { std::slice::from_raw_parts(lease.data, lease.len) })
            .unwrap();
    assert_eq!(waveform.analysis_version, 4);
    assert_eq!(waveform.channel_policy, "combined_envelope");
    assert_eq!(waveform.peak_resolution as usize, waveform.peaks.len());
    for i in 1..=8 {
        c.send(json!({"v":1,"op":"volume","value": i as f32/10.0, "request_id":i}));
        let state = c.wait(|s| s.last_request_id == i).1;
        assert_eq!(state.waveform, reference);
        let serialized = serde_json::to_value(&state).unwrap();
        assert!(serialized.get("waveform_peaks").is_none());
    }
    c.send(json!({"v":1,"op":"seek","seconds":1, "waveform":{"id":reference.id,"generation":reference.generation+1}, "request_id":99}));
    let rejected = c.wait(|s| s.last_request_id == 99).1;
    assert_eq!(rejected.error, "Stale waveform seek");
    assert_eq!(rejected.waveform, reference);
    // A lease survives owner shutdown and is released by its reader.
    drop(c);
    let after: WaveformWindow =
        serde_json::from_slice(unsafe { std::slice::from_raw_parts(lease.data, lease.len) })
            .unwrap();
    assert_eq!(after.channel_policy, waveform.channel_policy);
    unsafe { caliber_resource_release(&mut lease) };
}

fn tone(hz: f32) -> Vec<u8> {
    let rate = 44_100u32;
    let samples = (0..rate / 4).map(|i| {
        let t = i as f32 / rate as f32;
        ((std::f32::consts::TAU * hz * t).sin() * (-t * 9.0).exp() * 26_000.0) as i16
    });
    let data: Vec<u8> = samples.flat_map(i16::to_le_bytes).collect();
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

#[test]
fn a_search_by_sound_lists_neighbours_with_their_folders_and_reference() {
    let f = Fixture::new(0);
    std::fs::create_dir(f.0.join("kicks")).unwrap();
    for (name, hz) in [("a.wav", 60.0), ("b.wav", 66.0), ("c.wav", 900.0)] {
        std::fs::write(f.0.join("kicks").join(name), tone(hz)).unwrap();
    }
    let reference = f.0.join("kicks").join("a.wav");
    let c = Client::new();
    let folder = c.open(&f);
    let folder_row = &c.window(folder.entries).entries[0];
    c.send(json!({"v":1,"op":"find_similar","path":reference}));
    let s = c.wait(|s| s.similar.status == "not_indexed").1;
    assert!(s.similar.listed, "it is open before it can answer");
    assert_eq!((s.total, s.similar.stage.as_str()), (0, ""));

    c.send(json!({"v":1,"op":"index_sounds"}));
    let s = c
        .wait(|s| s.similar.status == "ready" && !s.indexing.active)
        .1;
    assert_eq!(s.indexing.report.as_ref().unwrap().sounds, 3);
    let w = c.window(s.entries);
    let names: Vec<_> = w.entries.iter().map(|e| e.name.as_str()).collect();
    assert_eq!(
        names,
        ["b.wav", "c.wav"],
        "the reference itself is left out"
    );
    assert_eq!(w.entries[0].folder, "kicks");
    assert!(w.entries[0].active_ms > 0.0);
    assert_ne!(s.similar.waveform.id, 0);

    let row = &w.entries[0];
    c.send(
        json!({"v":1,"op":"select","id":row.id,"index":0,"listing_revision":s.listing_revision}),
    );
    assert_eq!(c.wait(|s| s.selected_index == 0).1.selected.name, "b.wav");
    // Indexing made a library, which is scanned after. That moves no row, and a
    // press on one from before it counts.
    std::thread::sleep(Duration::from_millis(400));
    let scanned = c.wait(|s| !s.scanning).1;
    assert_eq!(scanned.listing_revision, s.listing_revision);
    c.send(json!({"v":1,"op":"select","id":w.entries[1].id,"index":1,"listing_revision":s.listing_revision}));
    assert_eq!(c.wait(|s| s.selected_index == 1).1.selected.name, "c.wav");
    c.send(json!({"v":1,"op":"step","delta":-1}));
    c.wait(|s| s.selected_index == 0);

    // Every result has a measured place on the map, including those of an index
    // made before shapes were kept.
    let map = c.map(s.similar.map);
    assert_eq!(map.listing_revision, s.listing_revision);
    assert_eq!(map.points.len(), 2);
    assert_eq!(map.points[0].name, row.name);
    assert!(folder_row.id.starts_with("path:"));
    assert!(map
        .points
        .iter()
        .all(|p| p.shape.tail_ms > 0.0 && p.shape.levels.len() == 8));
    // What the map's other axes and the comparison show.
    assert!(map
        .points
        .iter()
        .all(|p| p.shape.active_ms > 0.0 && p.shape.brightness_hz > 20.0 && p.shape.low <= 1.0));
    assert!(s.similar.reference_shape.is_some());

    // Searching on from a result keeps the way back, with what was chosen.
    let next = f.0.join("kicks").join("b.wav");
    c.send(json!({"v":1,"op":"find_similar","path":next}));
    let s = c
        .wait(|s| s.similar.status == "ready" && s.similar.reference.ends_with("b.wav"))
        .1;
    assert!(s.similar.can_go_back && !s.similar.can_go_forward);
    c.send(json!({"v":1,"op":"similar_back"}));
    let s = c
        .wait(|s| s.similar.status == "ready" && s.similar.reference.ends_with("a.wav"))
        .1;
    assert_eq!(s.selected.name, "b.wav");
    assert!(!s.similar.can_go_back && s.similar.can_go_forward);

    // Another part of the same reference needs no path.
    c.send(json!({"v":1,"op":"find_similar","part":"attack"}));
    let s = c
        .wait(|s| s.similar.status == "ready" && s.similar.part == punks_core::MatchPart::Attack)
        .1;
    assert_eq!(s.selected_index, 0, "the closest match is chosen, unheard");
    assert_eq!(s.playback.status, "idle");
    c.send(json!({"v":1,"op":"close_similar"}));
    let s = c.wait(|s| s.similar.status.is_empty()).1;
    assert_eq!(s.total, 1);
}

#[test]
fn closing_similar_sounds_returns_to_the_place_in_a_long_folder() {
    let f = Fixture::new(0);
    for i in 0..300 {
        std::fs::write(f.0.join(format!("{i:03}.wav")), tone(60.0 + i as f32)).unwrap();
    }
    let c = Client::new();
    let s = c.open(&f);
    c.send(json!({"v":1,"op":"index_sounds"}));
    c.wait(|s| s.indexing.indexed && !s.indexing.active);
    c.send(json!({"v":1,"op":"window","offset":250,"listing_revision":s.listing_revision}));
    let s = c.wait(|s| s.offset == 250).1;
    let row = &c.window(s.entries).entries[5];
    c.send(
        json!({"v":1,"op":"select","id":row.id,"index":255,"listing_revision":s.listing_revision}),
    );
    c.send(json!({"v":1,"op":"find_similar","path":f.0.join("255.wav")}));
    let s = c.wait(|s| s.similar.status == "ready").1;
    assert_eq!(s.offset, 0);
    c.send(json!({"v":1,"op":"close_similar"}));
    let s = c.wait(|s| s.similar.status.is_empty()).1;
    assert_eq!((s.offset, s.selected_index, s.total), (250, 255, 300));

    // Another folder is not a return.
    c.send(json!({"v":1,"op":"find_similar","path":f.0.join("255.wav")}));
    c.wait(|s| s.similar.status == "ready");
    c.send(json!({"v":1,"op":"reveal","path":f.0.join("007.wav")}));
    let s = c.wait(|s| s.similar.status.is_empty()).1;
    assert_eq!((s.offset, s.selected.name.as_str()), (0, "007.wav"));
    c.send(json!({"v":1,"op":"reveal","path":f.0.join("290.wav")}));
    let s = c.wait(|s| s.selected.name == "290.wav").1;
    let window = c.window(s.entries);
    assert!(window.entries.iter().any(|e| e.name == "290.wav"));
}

#[test]
fn picked_sounds_are_the_only_ones_listed_until_others_are() {
    let f = Fixture::new(0);
    for i in 0..8 {
        std::fs::write(f.0.join(format!("{i}.wav")), tone(60.0 + 9.0 * i as f32)).unwrap();
    }
    let c = Client::new();
    c.open(&f);
    c.send(json!({"v":1,"op":"index_sounds"}));
    c.wait(|s| s.indexing.indexed && !s.indexing.active);
    c.send(json!({"v":1,"op":"find_similar","path":f.0.join("0.wav")}));
    let s = c.wait(|s| s.similar.listed && s.total == 7).1;
    assert_eq!((s.similar.found, s.similar.picked), (7, 0));
    let map = c.map(s.similar.map);
    let ranks: Vec<_> = map.points.iter().map(|p| (p.index, p.rank)).collect();
    assert_eq!(ranks, (0..7).map(|i| (i as i64, i)).collect::<Vec<_>>());

    let picks = |s: &punks_caliber::State, ranks: &[usize]| {
        c.send(json!({"v":1,"op":"pick","picks":ranks,"listing_revision":s.listing_revision}))
    };
    picks(&s, &[4, 1, 5]);
    let s = c.wait(|s| s.similar.picked == 3).1;
    assert_eq!((s.total, s.similar.found, s.selected_index), (3, 7, 0));
    let w = c.window(s.entries);
    let listed: Vec<_> = w.entries.iter().map(|e| e.name.clone()).collect();
    assert_eq!(
        listed,
        [1, 4, 5].map(|r: usize| map.points[r].name.clone()),
        "closest first"
    );
    // The map keeps all of them, and says which are listed.
    let now = c.map(s.similar.map);
    let rows: Vec<_> = now.points.iter().map(|p| p.index).collect();
    assert_eq!(rows, [-1, 0, -1, -1, 1, 2, -1]);

    // They step in turn, and are marked together.
    c.send(json!({"v":1,"op":"step","delta":1}));
    let s = c.wait(|s| s.selected_index == 1).1;
    assert_eq!(s.selected.name, map.points[4].name);
    c.send(json!({"v":1,"op":"favorite_picked","after":true}));
    let s = c.wait(|s| s.favorite_count == 3).1;
    assert_eq!(s.similar.picked_favorites, 3);

    // Another ranking of the same search keeps them; a stale one is refused.
    picks(&s, &[99]);
    c.wait(|s| s.error.contains("out of bounds"));
    c.send(json!({"v":1,"op":"find_similar","part":"attack"}));
    let ready = |s: &punks_caliber::State| s.similar.status == "ready";
    let s = c
        .wait(|s| ready(s) && s.similar.part == punks_core::MatchPart::Attack)
        .1;
    assert_eq!((s.similar.picked, s.total), (3, 3));
    assert_eq!(s.selected.name, map.points[4].name);

    // Choosing one that is listed keeps them, and one beside them lists all.
    let now = c.map(s.similar.map);
    let choose = |p: &punks_caliber::MapPoint| {
        c.send(json!({"v":1,"op":"choose","index":p.rank,"id":p.id,"listing_revision":s.listing_revision}))
    };
    choose(now.points.iter().find(|p| p.index == 2).unwrap());
    assert_eq!(c.wait(|s| s.selected_index == 2).1.similar.picked, 3);
    let other = now.points.iter().find(|p| p.index < 0).unwrap();
    choose(other);
    let s = c.wait(|s| s.similar.picked == 0).1;
    assert_eq!((s.total, s.selected_index), (7, other.rank as i64));
    assert_eq!(s.selected.name, other.name);

    // Another reference is another search.
    picks(&s, &[0, 1]);
    c.wait(|s| s.similar.picked == 2);
    c.send(json!({"v":1,"op":"find_similar","path":f.0.join("5.wav")}));
    let s = c
        .wait(|s| ready(s) && s.similar.reference.ends_with("5.wav"))
        .1;
    assert_eq!((s.similar.picked, s.total), (0, 7));
}

#[test]
fn settings_are_published_and_refused_when_unknown() {
    let c = Client::new();
    let s = c.wait(|s| s.ready).1;
    assert!(s.settings.preview_on_click && !s.settings.loop_preview);
    assert!(
        !s.settings.skip_silence && !s.settings.spread_map,
        "on trial"
    );
    assert!(!s.settings.always_on_top, "nobody asked for that");
    c.send(json!({"v":1,"op":"settings","settings":{"density":"compact","loop_preview":true}}));
    let s = c.wait(|s| s.settings.loop_preview).1;
    assert_eq!(s.settings.density, punks_core::Density::Compact);
    c.send(json!({"v":1,"op":"settings","settings":{"density":"huge"}}));
    let s = c.wait(|s| !s.error.is_empty()).1;
    assert!(s.settings.loop_preview, "a refused change changes nothing");
}

#[test]
fn a_part_can_be_selected_of_the_file_in_the_deck_only() {
    let f = Fixture::new(1);
    let path = f.0.join("low.wav");
    std::fs::write(&path, tone(60.0)).unwrap();
    let c = Client::new();
    c.send(json!({"v":1,"op":"play_file","path":path}));
    let s = c.wait(|s| s.playback.sound_end > 0.0).1;
    let path = std::path::PathBuf::from(&s.waveform_file);
    assert!(s.playback.sound_start < s.playback.sound_end);
    let part = |path: &std::path::Path, from: f64, to: f64| {
        c.send(json!({"v":1,"op":"play_selection","path":path,"min_seconds":from,"max_seconds":to}))
    };
    part(&f.0.join("other.wav"), 0.0, 0.01);
    c.wait(|s| s.error.contains("no longer in the deck"));
    part(&path, 0.02, 0.01);
    c.wait(|s| s.error.contains("end after it starts"));
}

#[test]
fn folders_can_be_revisited_and_favorites_listed_without_a_library() {
    let f = Fixture::new(2);
    let inner = f.0.join("inner");
    std::fs::create_dir_all(&inner).unwrap();
    std::fs::write(inner.join("a.wav"), tone(60.0)).unwrap();
    let c = Client::new();
    let s = c.open(&f);
    assert!(!s.can_go_back);
    let w = c.window(s.entries);
    let folder = w.entries.iter().find(|e| e.directory).unwrap();
    c.send(json!({"v":1,"op":"enter","id":folder.id,"index":folder.index,"listing_revision":s.listing_revision}));
    let s = c.wait(|s| s.breadcrumbs.len() == 2).1;
    assert!(s.can_go_back && !s.can_go_forward);
    let sound = c.window(s.entries).entries.remove(0);
    c.send(json!({"v":1,"op":"favorite","path":sound.path,"after":true}));
    let s = c.wait(|s| s.favorite_count == 1).1;
    assert!(c.window(s.entries).entries[0].favorite);
    c.send(json!({"v":1,"op":"back"}));
    let s = c.wait(|s| s.can_go_forward).1;
    assert_eq!((s.breadcrumbs.len(), s.total), (1, 3));

    c.send(json!({"v":1,"op":"show_favorites"}));
    let s = c.wait(|s| s.favorites_listed).1;
    assert_eq!(s.total, 1);
    assert_eq!(c.window(s.entries).entries[0].path, sound.path);
    // The row stays until the list is left, so a slip can be undone.
    c.send(json!({"v":1,"op":"favorite","path":sound.path}));
    assert_eq!(c.wait(|s| s.favorite_count == 0).1.total, 1);
    c.send(json!({"v":1,"op":"close_favorites"}));
    assert_eq!(c.wait(|s| !s.favorites_listed).1.total, 3);
    c.send(json!({"v":1,"op":"forward"}));
    assert_eq!(c.wait(|s| !s.can_go_forward).1.breadcrumbs.len(), 2);
    assert!(!f.0.join(".punks").exists(), "nothing was written there");
}

#[test]
fn thumbnails_follow_the_listing_without_changing_it_and_then_stop() {
    let f = Fixture::new(1);
    for i in 0..40 {
        std::fs::write(f.0.join(format!("tone-{i:02}.wav")), tone(60.0 + i as f32)).unwrap();
    }
    let c = Client::new();
    let listed = c.open(&f);
    assert_eq!(listed.total, 41);
    let (state, window) = c.thumbnails();
    // The broken file of the fixture is answered too: empty, with no length.
    assert_eq!(state.listing_revision, listed.listing_revision);
    let broken = &window.entries[0];
    assert_eq!(broken.thumbnail.as_deref(), Some(""));
    assert_eq!(broken.seconds, None);
    let sound = &window.entries[1];
    assert_eq!(sound.thumbnail.as_ref().unwrap().len(), 2 * 480);
    assert_eq!(sound.seconds, Some(0.25));
    assert!(state.selected.thumbnail.is_none());

    std::thread::sleep(Duration::from_millis(300));
    let revision = c.state().unwrap().0;
    let mut before = 0;
    unsafe { caliber_context_wake_sequence(c.context, &mut before) };
    std::thread::sleep(Duration::from_millis(300));
    let mut after = 0;
    unsafe { caliber_context_wake_sequence(c.context, &mut after) };
    assert_eq!((before, c.state().unwrap().0), (after, revision));
}

#[test]
fn files_added_and_removed_after_indexing_are_reported_and_refreshed() {
    let f = Fixture::new(0);
    for (name, hz) in [("a.wav", 60.0), ("b.wav", 900.0)] {
        std::fs::write(f.0.join(name), tone(hz)).unwrap();
    }
    let c = Client::new();
    c.open(&f);
    let reference = f.0.join("a.wav");
    c.send(json!({"v":1,"op":"find_similar","path":reference}));
    c.wait(|s| s.similar.status == "not_indexed");
    c.send(json!({"v":1,"op":"index_sounds"}));
    let s = c
        .wait(|s| s.similar.status == "ready" && !s.indexing.active)
        .1;
    assert_eq!((s.total, s.indexing.stale_files), (1, 0));

    std::fs::write(f.0.join("c.wav"), tone(66.0)).unwrap();
    std::fs::remove_file(f.0.join("b.wav")).unwrap();
    c.send(json!({"v":1,"op":"open","path":f.0}));
    c.wait(|s| s.indexing.stale_files == 2);

    c.send(json!({"v":1,"op":"find_similar","path":reference}));
    let old = c.wait(|s| s.similar.status == "ready").1;
    c.send(json!({"v":1,"op":"index_sounds"}));
    let s = c
        .wait(|s| {
            s.similar.status == "ready"
                && s.indexing.stale_files == 0
                && s.listing_revision > old.listing_revision
        })
        .1;
    let w = c.window(s.entries);
    let names: Vec<_> = w.entries.iter().map(|e| e.name.as_str()).collect();
    assert_eq!(names, ["c.wav"]);
}

#[test]
fn a_selection_without_a_device_publishes_its_waveform() {
    let f = Fixture::new(0);
    std::fs::write(f.0.join("a.wav"), tone(60.0)).unwrap();
    let c = Client::new();
    let s = c.open(&f);
    let row = c.window(s.entries).entries.remove(0);
    c.send(json!({"v":1,"op":"select","id":row.id,"index":0,"listing_revision":s.listing_revision,"audition":true}));
    let s = c.wait(|s| !s.waveform_file.is_empty()).1;
    assert_eq!(s.waveform_file, row.path);
    assert_eq!(s.playback.status, "idle");
    assert!(s.playback.duration > 0.0 && s.waveform_duration > 0.0);
    assert!(s.error_file.is_empty());
    assert!(s.error.contains("disabled"), "{}", s.error);
    let mut view = CaliberResourceView::default();
    assert_eq!(
        unsafe {
            caliber_context_map_resource(c.context, s.waveform.id, s.waveform.generation, &mut view)
        },
        CaliberStatus::Ok
    );
    let waveform: WaveformWindow =
        serde_json::from_slice(unsafe { std::slice::from_raw_parts(view.data, view.len) }).unwrap();
    unsafe { caliber_resource_release(&mut view) };
    assert!(!waveform.peaks.is_empty());
    c.send(json!({"v":1,"op":"close_similar"}));
    c.wait(|s| s.error.is_empty());
}

/// A silent 8 kHz mono WAV.
fn wav(path: &std::path::Path, seconds: f64) {
    let data = vec![0u8; (seconds * 8000.0) as usize * 2];
    let mut out = b"RIFF".to_vec();
    out.extend((36 + data.len() as u32).to_le_bytes());
    out.extend(b"WAVEfmt \x10\0\0\0\x01\0\x01\0");
    out.extend(8000u32.to_le_bytes());
    out.extend(16000u32.to_le_bytes());
    out.extend(b"\x02\0\x10\0data");
    out.extend((data.len() as u32).to_le_bytes());
    out.extend(data);
    std::fs::write(path, out).unwrap();
}
#[test]
fn filters_narrow_a_folder_a_search_and_the_next_folder() {
    let f = Fixture::new(2); // two files that cannot be read
    let sub = f.0.join("a folder");
    std::fs::create_dir_all(&sub).unwrap();
    std::fs::write(f.0.join("song.mp3"), b"invalid audio").unwrap();
    for i in 0..300 {
        wav(
            &f.0.join(format!("hit-{i:03}.wav")),
            0.25 + f64::from(i % 3),
        );
    }
    wav(&sub.join("hit below.wav"), 0.25);
    wav(&sub.join("long below.wav"), 7.0);
    let c = Client::new();
    let s = c.open(&f);
    assert_eq!(s.total, 304);
    assert_eq!(s.filter.available, ["wav", "mp3"]);
    let settled = |s: &State| s.filter.total == 0;

    // A kind alone needs nothing read. Folders stay.
    c.send(json!({"v":1,"op":"filter","kinds":["mp3"],"request_id":1}));
    let s = c.wait(|s| s.last_request_id == 1).1;
    assert_eq!((s.total, s.filter.total), (2, 0));
    let w = c.window(s.entries);
    assert_eq!(w.entries[1].name, "song.mp3");
    // A row's index is among the rows shown, and what it selects is that row.
    c.send(json!({"v":1,"op":"select","id":w.entries[1].id,"index":1,"listing_revision":s.listing_revision}));
    let s = c.wait(|s| s.selected_index == 1).1;
    assert_eq!(s.selected.name, "song.mp3");

    // A length: rows arrive at the end of one and the same listing.
    c.send(json!({"v":1,"op":"filter","max_seconds":1.0,"request_id":2}));
    let first = c.wait(|s| s.last_request_id == 2).1;
    let s = c.wait(|s| s.last_request_id == 2 && settled(s)).1;
    assert_eq!(s.listing_revision, first.listing_revision);
    assert_eq!(s.total, 101);
    assert_eq!(s.selected_index, -1);
    let w = c.window(s.entries);
    assert_eq!((w.total, w.entries.len()), (101, 101));
    assert!(w.entries[1..].iter().all(|e| e.name.starts_with("hit-")));
    c.send(json!({"v":1,"op":"step","delta":1}));
    c.send(json!({"v":1,"op":"step","delta":2}));
    let s = c.wait(|s| s.selected_index == 2).1;
    assert_eq!(s.selected.name, "hit-003.wav");

    // The selection is still that sound without the filter.
    c.send(json!({"v":1,"op":"filter","request_id":3}));
    let s = c.wait(|s| s.last_request_id == 3).1;
    assert_eq!((s.total, s.selected.name.as_str()), (304, "hit-003.wav"));

    // It applies to a search, and to a folder entered through a filtered row.
    c.send(json!({"v":1,"op":"filter","min_seconds":5.0,"request_id":4}));
    c.send(json!({"v":1,"op":"search","query":"below"}));
    let s = c
        .wait(|s| s.query == "below" && !s.searching && settled(s))
        .1;
    assert_eq!(s.total, 1);
    c.send(json!({"v":1,"op":"search"}));
    let s = c.wait(|s| s.query.is_empty() && settled(s)).1;
    assert_eq!(s.total, 1);
    let row = &c.window(s.entries).entries[0];
    c.send(json!({"v":1,"op":"enter","id":row.id,"index":0,"listing_revision":s.listing_revision}));
    let s = c.wait(|s| s.breadcrumbs.len() == 2 && settled(s)).1;
    assert_eq!(c.window(s.entries).entries[0].name, "long below.wav");
    assert_eq!((s.total, s.filter.min_seconds), (1, 5.0));

    for (id, bad) in [
        json!({"kinds":["exe"]}),
        json!({"min_seconds":2.0,"max_seconds":1.0}),
        json!({"min_seconds":-1.0}),
    ]
    .into_iter()
    .enumerate()
    {
        let mut command = json!({"v":1,"op":"filter","request_id":10 + id});
        command
            .as_object_mut()
            .unwrap()
            .extend(bad.as_object().unwrap().clone());
        c.send(command);
        let s = c.wait(|s| s.last_request_id == 10 + id as u64).1;
        assert!(!s.error.is_empty(), "{bad}");
        assert_eq!(s.filter.min_seconds, 5.0);
    }
}

#[test]
fn an_earlier_index_still_says_what_it_left_out() {
    let f = Fixture::new(0);
    std::fs::write(f.0.join("fine.wav"), tone(90.0)).unwrap();
    std::fs::write(f.0.join("broken.wav"), b"RIFF, but not really a sound").unwrap();
    let c = Client::new();
    c.open(&f);
    c.send(json!({"v":1,"op":"index_sounds"}));
    c.wait(|s| s.indexing.report.is_some() && !s.indexing.active);
    drop(c);

    let c = Client::new();
    c.open(&f);
    let s = c.wait(|s| s.indexing.indexed).1;
    assert!(
        s.indexing.report.is_none(),
        "it is only read when asked for"
    );
    c.send(json!({"v":1,"op":"index_report"}));
    let s = c.wait(|s| s.indexing.report.is_some()).1;
    let report = s.indexing.report.unwrap();
    assert_eq!((report.failed, report.unreadable.len()), (1, 0));
    c.send(json!({"v":1,"op":"index_report","after":true}));
    let listed = |s: &State| {
        let report = s.indexing.report.as_ref();
        report.is_some_and(|r| !r.unreadable.is_empty())
    };
    let s = c.wait(listed).1;
    let file = &s.indexing.report.unwrap().unreadable[0];
    assert_eq!(file.path, "broken.wav");
    assert!(!file.why.is_empty());
    c.send(json!({"v":1,"op":"index_report"}));
    c.wait(|s| !listed(s));
}

#[test]
fn a_lens_orders_the_matches_and_is_kept_for_later() {
    let f = Fixture::new(0);
    for i in 0..8 {
        std::fs::write(f.0.join(format!("{i}.wav")), tone(60.0 + 40.0 * i as f32)).unwrap();
    }
    let c = Client::new();
    c.open(&f);
    c.send(json!({"v":1,"op":"index_sounds"}));
    c.wait(|s| s.indexing.indexed && !s.indexing.active);
    c.send(json!({"v":1,"op":"find_similar","path":f.0.join("0.wav")}));
    let s = c.wait(|s| s.similar.listed && s.total == 7).1;
    let closest = c.window(s.entries);
    let names = |w: &punks_caliber::EntryWindow| -> Vec<String> {
        w.entries.iter().map(|e| e.name.clone()).collect()
    };
    assert!(closest.entries.iter().all(|e| e.standing.len() == 6));

    // The brightest first. What was selected stays so, wherever it goes.
    let selected = s.selected.name.clone();
    c.send(json!({"v":1,"op":"lens","lens":{"brightness":1.0}}));
    let s = c.wait(|s| s.similar.lens.brightness == 1.0).1;
    let bright = c.window(s.entries);
    assert_eq!(
        names(&bright),
        (1..8).rev().map(|i| format!("{i}.wav")).collect::<Vec<_>>()
    );
    assert_eq!(bright.entries[0].standing[0], 1.0);
    assert_eq!(s.selected.name, selected);
    assert_eq!(names(&bright)[s.selected_index as usize], selected);
    let map = c.map(s.similar.map);
    for p in &map.points {
        assert_eq!(
            names(&bright)[p.index as usize],
            p.name,
            "the map knows the rows"
        );
    }

    // It stays for the next reference, and picks are in its order.
    c.send(json!({"v":1,"op":"pick","picks":[0, 3, 6],"listing_revision":s.listing_revision}));
    let s = c.wait(|s| s.similar.picked == 3).1;
    let picked = c.window(s.entries);
    let order: Vec<f32> = picked.entries.iter().map(|e| e.standing[0]).collect();
    assert!(order.windows(2).all(|w| w[0] > w[1]), "{order:?}");
    c.send(json!({"v":1,"op":"find_similar","path":f.0.join("7.wav")}));
    let s = c
        .wait(|s| s.similar.status == "ready" && s.similar.reference.ends_with("7.wav"))
        .1;
    assert_eq!((s.similar.lens.brightness, s.total), (1.0, 7));
    assert_eq!(c.window(s.entries).entries[0].name, "6.wav");

    // Too short a limit lists nothing, and going to one of them lifts it.
    c.send(json!({"v":1,"op":"lens","lens":{"longest_ms":1.0}}));
    let s = c.wait(|s| s.similar.lens.longest_ms == 1.0).1;
    assert_eq!((s.total, s.similar.found), (0, 7));
    let point = &c.map(s.similar.map).points[2];
    c.send(
        json!({"v":1,"op":"choose","index":2,"id":point.id,"listing_revision":s.listing_revision}),
    );
    let s = c.wait(|s| s.total == 7).1;
    assert_eq!(
        (s.similar.lens, s.selected_index),
        (punks_core::Lens::default(), 2)
    );

    // One that leans the same way takes the place of the one kept.
    c.send(json!({"v":1,"op":"keep_lens","after":true,"lens":{"brightness":1.0,"tail":-0.5}}));
    c.send(json!({"v":1,"op":"keep_lens","after":true,"lens":{"noise":1.0}}));
    c.send(json!({"v":1,"op":"keep_lens","after":true,"lens":{"brightness":0.4,"tail":-1.0}}));
    let s = c
        .wait(|s| s.similar.lenses.first().is_some_and(|l| l.tail == -1.0))
        .1;
    assert_eq!(s.similar.lenses.len(), 2);
    c.send(json!({"v":1,"op":"keep_lens","after":false,"lens":{"noise":0.2}}));
    let s = c.wait(|s| s.similar.lenses.len() == 1).1;
    assert_eq!(s.similar.lenses[0].brightness, 0.4);
}
