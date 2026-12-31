use super::*;

/// A library in a temporary folder, removed afterwards.
struct Folder(PathBuf);

impl Folder {
    fn new(name: &str) -> Folder {
        let dir = std::env::temp_dir().join(format!("punks-search-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        Folder(dir)
    }

    fn add(&self, name: &str, samples: &[f32]) -> PathBuf {
        let path = self.0.join(name);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(&path, wav(samples)).unwrap();
        path
    }

    fn index(&self) -> (ScanSummary, IndexReport) {
        index(&self.0, &mut |_| {}, &|| false).unwrap()
    }

    fn find(&self, query: Query, method: SearchMethod, part: MatchPart) -> Vec<String> {
        let mut sounds = SoundIndex::open(&self.0).unwrap();
        let query = query.prepare(&Analyzer::new()).unwrap();
        let found = sounds.search(&query, method, part, None, 10).unwrap();
        found.iter().map(|m| file_name(&m.path)).collect()
    }
}

impl Drop for Folder {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn file_name(path: &Path) -> String {
    path.file_name().unwrap().to_string_lossy().into_owned()
}

fn whole(path: &Path) -> Query {
    Query {
        path: path.into(),
        selection: None,
    }
}

const RATE: u32 = 44_100;

fn wav(samples: &[f32]) -> Vec<u8> {
    let data: Vec<u8> = samples
        .iter()
        .flat_map(|v| ((v * 32767.0) as i16).to_le_bytes())
        .collect();
    let mut out = b"RIFF".to_vec();
    out.extend((36 + data.len() as u32).to_le_bytes());
    out.extend(b"WAVEfmt \x10\0\0\0\x01\0\x01\0");
    out.extend(RATE.to_le_bytes());
    out.extend((RATE * 2).to_le_bytes());
    out.extend(b"\x02\0\x10\0data");
    out.extend((data.len() as u32).to_le_bytes());
    out.extend(data);
    out
}

fn tone(hz: f32, decay: f32) -> Vec<f32> {
    (0..RATE / 2)
        .map(|i| {
            let t = i as f32 / RATE as f32;
            0.8 * (std::f32::consts::TAU * hz * t).sin() * (-t * decay).exp()
        })
        .collect()
}

fn noise(decay: f32) -> Vec<f32> {
    let mut state = 1u32;
    tone(0.0, decay)
        .iter()
        .enumerate()
        .map(|(i, _)| {
            state = state.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
            let v = state as f32 / u32::MAX as f32 - 0.5;
            v * (-(i as f32) / RATE as f32 * decay).exp()
        })
        .collect()
}

#[test]
fn finds_the_nearest_sound_and_leaves_out_the_query_and_its_copies() {
    let lib = Folder::new("nearest");
    let kick = lib.add("a/kick.wav", &tone(60.0, 12.0));
    lib.add("b/kick again.wav", &tone(60.0, 12.0));
    lib.add("b/kick near.wav", &tone(63.0, 13.0));
    lib.add("b/hat.wav", &noise(60.0));
    let (_, report) = lib.index();
    assert_eq!((report.files, report.sounds), (4, 3));
    for method in SearchMethod::ALL {
        let found = lib.find(whole(&kick), method, MatchPart::All);
        assert_eq!(found, ["kick near.wav", "hat.wav"], "{method:?}");
    }
}

#[test]
fn indexing_again_does_only_new_work_and_follows_the_files() {
    let lib = Folder::new("incremental");
    let kick = lib.add("kick.wav", &tone(60.0, 12.0));
    lib.add("hat.wav", &noise(60.0));
    assert_eq!(lib.index().1.analyzed, 2);
    assert_eq!(lib.index().1.analyzed, 0);

    // A move and a copy need no analysis. A deletion leaves the results.
    let moved = lib.0.join("moved.wav");
    std::fs::rename(lib.0.join("hat.wav"), &moved).unwrap();
    std::fs::copy(&moved, lib.0.join("moved copy.wav")).unwrap();
    lib.add("tom.wav", &tone(120.0, 9.0));
    let report = lib.index().1;
    assert_eq!((report.analyzed, report.sounds), (1, 3));
    let mut found = lib.find(whole(&kick), SearchMethod::Compact, MatchPart::All);
    assert_eq!(found.remove(0), "tom.wav");
    assert_eq!(found.len(), 1);
    std::fs::remove_file(lib.0.join("tom.wav")).unwrap();
    assert_eq!(lib.index().1.sounds, 2);
    let found = lib.find(whole(&kick), SearchMethod::Compact, MatchPart::All);
    assert_eq!(found.len(), 1);
}

#[test]
fn an_interrupted_run_keeps_the_library_usable() {
    let lib = Folder::new("cancel");
    lib.add("kick.wav", &tone(60.0, 12.0));
    let cancelled = index(&lib.0, &mut |_| {}, &|| true);
    assert!(matches!(cancelled, Err(SimilarityError::Cancelled)));
    assert_eq!(lib.index().1.sounds, 1);
}

#[test]
fn what_cannot_be_searched_is_reported_every_time() {
    let lib = Folder::new("skipped");
    lib.add("kick.wav", &tone(60.0, 12.0));
    lib.add("silence.wav", &[0.0; 1000]);
    lib.add("loop.wav", &vec![0.5; 5 * RATE as usize]);
    std::fs::write(lib.0.join("broken.flac"), b"nope").unwrap();
    for _ in 0..2 {
        let report = lib.index().1;
        assert_eq!((report.files, report.sounds), (4, 1));
        assert_eq!(
            (report.skipped["silent"], report.skipped["too_long"]),
            (1, 1)
        );
        let [(path, why)] = &report.failed[..] else {
            panic!("{:?}", report.failed)
        };
        assert_eq!(file_name(path), "broken.flac");
        assert!(!why.contains("broken"), "{why}");
    }
}

#[test]
fn a_selection_is_searched_to_the_exact_frame() {
    let lib = Folder::new("selection");
    lib.add("kick.wav", &tone(60.0, 12.0));
    lib.add("hat.wav", &noise(60.0));
    lib.index();
    // A "song" with a hat at 3 s, outside the library.
    let outside = Folder::new("selection-song");
    let mut song = vec![0.0; 6 * RATE as usize];
    song[..RATE as usize / 2].copy_from_slice(&tone(60.0, 12.0));
    let at = 3 * RATE as usize;
    song[at..at + RATE as usize / 2].copy_from_slice(&noise(60.0));
    let path = outside.add("song.wav", &song);

    let cut = decode_exact(&path, 3.0, 0.25).unwrap();
    assert_eq!(cut.interleaved.len(), RATE as usize / 4);
    assert!((cut.interleaved[0] - song[at]).abs() < 1e-3);
    let hat = Query {
        path: path.clone(),
        selection: Some((3.0, 0.5)),
    };
    for method in SearchMethod::ALL {
        assert_eq!(lib.find(hat.clone(), method, MatchPart::All)[0], "hat.wav");
    }
    let linda = Analyzer::new();
    let refused = |selection| {
        let query = Query {
            path: path.clone(),
            selection,
        };
        match query.prepare(&linda) {
            Err(SimilarityError::Query(why)) => why,
            _ => panic!("{selection:?} was accepted"),
        }
    };
    assert!(refused(Some((2.0, 0.5))).contains("silence"));
    assert!(refused(Some((-1.0, 0.5))).contains("positive"));
    assert!(refused(Some((1.0, f64::NAN))).contains("positive"));
    refused(Some((60.0, 0.5)));
    let mut busy = song;
    busy.iter_mut().for_each(|v| *v += 0.1);
    let busy = outside.add("busy.wav", &busy);
    assert!(whole(&busy)
        .prepare(&linda)
        .is_err_and(|e| e.to_string().contains("longer than 4")));
}

#[test]
fn one_part_can_be_matched_and_auditory_refuses() {
    let lib = Folder::new("part");
    let (a, b) = (tone(60.0, 4.0), noise(6.0));
    let split = RATE as usize / 20;
    let graft = |attack: &[f32], body: &[f32]| [&attack[..split], &body[split..]].concat();
    lib.add("tone.wav", &a);
    lib.add("noise.wav", &b);
    let query = lib.add("query.wav", &graft(&b, &a));
    lib.index();
    let find = |part| {
        lib.find(whole(&query), SearchMethod::Compact, part)
            .remove(0)
    };
    assert_eq!(find(MatchPart::Attack), "noise.wav");
    assert_eq!(find(MatchPart::Tail), "tone.wav");

    let mut sounds = SoundIndex::open(&lib.0).unwrap();
    let query = whole(&query).prepare(&Analyzer::new()).unwrap();
    let auditory = SearchMethod::Auditory;
    assert!(sounds
        .search(&query, auditory, MatchPart::Attack, None, 5)
        .is_err());
}

#[test]
fn instrument_filter_uses_names_and_corrections() {
    let lib = Folder::new("instrument");
    let query = lib.add("query.wav", &tone(60.0, 12.0));
    lib.add("Kicks/Boom.wav", &tone(64.0, 12.0));
    lib.add("mystery.wav", &tone(61.0, 12.0));
    lib.index();
    let find = || {
        let mut sounds = SoundIndex::open(&lib.0).unwrap();
        let query = whole(&query).prepare(&Analyzer::new()).unwrap();
        let found = sounds
            .search(
                &query,
                SearchMethod::Compact,
                MatchPart::All,
                Some("kick"),
                5,
            )
            .unwrap();
        found.iter().map(|m| file_name(&m.path)).collect::<Vec<_>>()
    };
    assert_eq!(find(), ["Boom.wav"]);
    let library = Library::open(&lib.0).unwrap();
    let kick = Fact::Text("kick".into());
    library
        .set_override(&lib.0.join("mystery.wav"), "instrument", &kick)
        .unwrap();
    assert_eq!(find(), ["mystery.wav", "Boom.wav"]);
}

#[test]
fn cases_are_kept_and_replayed_after_the_query_moves() {
    let lib = Folder::new("cases");
    let query = lib.add("query.wav", &tone(60.0, 12.0));
    lib.add("near.wav", &tone(62.0, 12.0));
    lib.add("far.wav", &noise(60.0));
    lib.index();
    let linda = Analyzer::new();
    let mut sounds = SoundIndex::open(&lib.0).unwrap();
    let prepared = whole(&query).prepare(&linda).unwrap();
    let found = sounds
        .search(&prepared, SearchMethod::Compact, MatchPart::All, None, 5)
        .unwrap();
    let case = Case {
        query: whole(&query),
        query_content: Some(content_hash(&query).unwrap()),
        method: SearchMethod::Compact,
        part: MatchPart::All,
        instrument: None,
        note: "a tone should find a tone".into(),
        good: vec![Label::from(&found[0])],
        bad: vec![Label::from(&found[1])],
        saved_unix: 0,
    };
    let mut cases = Cases::load(&lib.0).unwrap();
    cases.cases.push(case.clone());
    cases.save(&lib.0).unwrap();

    std::fs::rename(&query, lib.0.join("renamed.wav")).unwrap();
    lib.index();
    let cases = Cases::load(&lib.0).unwrap();
    assert_eq!(cases.cases, [case]);
    let mut sounds = SoundIndex::open(&lib.0).unwrap();
    let replayed = replay(&mut sounds, &linda, &cases.cases[0]).unwrap();
    assert_eq!(replayed.len(), SearchMethod::ALL.len());
    for r in replayed {
        assert_eq!((r.good, r.bad), (vec![Some(1)], vec![Some(2)]));
    }
}

#[test]
fn searching_before_indexing_says_so() {
    let lib = Folder::new("unindexed");
    assert!(matches!(
        SoundIndex::open(&lib.0),
        Err(SimilarityError::NotIndexed(_))
    ));
}

#[test]
fn parallel_keeps_order_for_any_size() {
    for n in [0, 1, 7, 8, 9, 1000] {
        assert_eq!(
            parallel(n, |i| i * 2),
            (0..n).map(|i| i * 2).collect::<Vec<_>>()
        );
    }
}

/// Run a browser until `done`, as a client woken by its workers would.
fn until(b: &mut crate::SampleBrowser, done: impl Fn(&crate::SampleBrowser) -> bool) {
    let deadline = Instant::now() + Duration::from_secs(20);
    while !done(b) {
        assert!(Instant::now() < deadline, "the workers never finished");
        b.poll();
        std::thread::sleep(Duration::from_millis(5));
    }
}

fn searched(b: &crate::SampleBrowser) -> bool {
    b.similar()
        .is_some_and(|s| s.status != crate::SimilarStatus::Searching)
}

fn listed(b: &crate::SampleBrowser) -> Vec<String> {
    b.rows().iter().map(|e| e.name.clone()).collect()
}

#[test]
fn a_browser_indexes_searches_and_returns_to_the_folder() {
    let folder = Folder::new("browser");
    folder.add("low/kick.wav", &tone(60.0, 9.0));
    folder.add("low/kick two.wav", &tone(64.0, 9.0));
    folder.add("high/hat.wav", &noise(40.0));
    // The reference comes from somewhere else, as a dropped file would.
    let outside = Folder::new("browser-reference");
    let reference = outside.add("mine.wav", &tone(61.0, 9.0));

    let config = crate::PunksConfig::default();
    let mut b = crate::SampleBrowser::without_audio(&config, std::sync::Arc::new(|| {})).unwrap();
    b.find_similar(&reference, MatchPart::All);
    assert!(b.similar().is_none(), "there is no folder to search");
    assert!(b.last_error().is_some());

    b.open_directory(&folder.0).unwrap();
    let before = listed(&b);
    b.find_similar(&reference, MatchPart::All);
    until(&mut b, searched);
    assert_eq!(
        b.similar().unwrap().status,
        crate::SimilarStatus::NotIndexed
    );
    assert!(listed(&b).is_empty(), "it has a place of its own");
    assert!(b.similar().unwrap().reference_peaks.is_some());
    b.close_similar();
    assert_eq!(listed(&b), before);
    b.find_similar(&reference, MatchPart::All);
    assert_eq!(b.similar_rows().unwrap().len(), 0, "it is open at once");
    assert_eq!(b.rows().len(), 0);

    // Indexing answers the search that was waiting for it.
    b.index_sounds();
    until(&mut b, |b| !b.rows().is_empty());
    assert_eq!(b.index_report().unwrap().1.sounds, 3);
    let found = listed(&b);
    assert_eq!(found.len(), 3);
    assert!(found[0].starts_with("kick") && found[1].starts_with("kick"));
    assert_eq!(found[2], "hat.wav");
    assert_eq!(b.similar_rows().unwrap()[0].folder, "low");
    assert!(b.similar().unwrap().reference_peaks.is_some());

    assert_eq!(b.selected_row(), Some(0), "the closest is chosen");
    b.select_row(1);
    assert_eq!(b.selected_row(), Some(1));
    b.find_similar(&reference, MatchPart::Attack);
    assert_eq!(
        listed(&b),
        found,
        "results stay up while the next search runs"
    );
    until(&mut b, searched);
    let chosen = b.selected_row().unwrap();
    assert_eq!(
        listed(&b)[chosen],
        found[1],
        "another part keeps the choice"
    );

    b.close_similar();
    assert_eq!(listed(&b), before);
}

#[test]
fn a_reference_that_is_too_long_says_so_and_the_folder_is_behind_it() {
    let folder = Folder::new("browser-long");
    folder.add("kick.wav", &tone(60.0, 9.0));
    folder.index();
    let mut long = tone(60.0, 0.0);
    for _ in 0..4 {
        long.extend(long.clone());
    }
    let outside = Folder::new("browser-long-reference");
    let reference = outside.add("song.wav", &long);
    let config = crate::PunksConfig::default();
    let mut b = crate::SampleBrowser::without_audio(&config, std::sync::Arc::new(|| {})).unwrap();
    b.open_directory(&folder.0).unwrap();
    b.find_similar(&reference, MatchPart::All);
    until(&mut b, searched);
    let crate::SimilarStatus::Failed(why) = &b.similar().unwrap().status else {
        panic!("expected a refusal");
    };
    assert!(why.starts_with("Longer than 4 seconds"), "{why}");
    assert!(b.similar().unwrap().reference_peaks.is_some());
    b.close_similar();
    assert_eq!(listed(&b), ["kick.wav"]);
}

#[test]
fn an_answer_that_nobody_waits_for_changes_nothing() {
    let folder = Folder::new("browser-obsolete");
    let kick = folder.add("kick.wav", &tone(60.0, 9.0));
    let hat = folder.add("hat.wav", &noise(40.0));
    folder.add("tom.wav", &tone(90.0, 9.0));
    folder.index();
    let config = crate::PunksConfig::default();
    let mut b = crate::SampleBrowser::without_audio(&config, std::sync::Arc::new(|| {})).unwrap();
    b.open_directory(&folder.0).unwrap();
    // Asked again and again before anything is answered, and turned back once.
    for _ in 0..5 {
        b.find_similar(&kick, MatchPart::All);
        b.close_similar();
        b.find_similar(&kick, MatchPart::All);
        b.find_similar(&hat, MatchPart::All);
    }
    until(&mut b, searched);
    assert_eq!(b.similar().unwrap().reference, hat);
    assert!(!listed(&b).contains(&"hat.wav".to_string()));
    b.find_similar(&kick, MatchPart::All);
    b.close_similar();
    std::thread::sleep(Duration::from_millis(100));
    b.poll();
    assert!(b.similar().is_none(), "a dismissed search stays dismissed");
    assert_eq!(listed(&b).len(), 3);
}

#[test]
fn measurements_that_an_index_lacks_are_counted_and_arrive() {
    let folder = Folder::new("browser-measuring");
    let kick = folder.add("kick.wav", &tone(60.0, 9.0));
    for i in 0..20 {
        folder.add(&format!("{i}.wav"), &tone(70.0 + i as f32, 9.0));
    }
    folder.index();
    let mut sounds = SoundIndex::open(&folder.0).unwrap();
    let query = whole(&kick).prepare(&Analyzer::new()).unwrap();
    let found = sounds
        .search(&query, SearchMethod::Compact, MatchPart::All, None, 200)
        .unwrap();
    let mut shapes = vec![None; found.len()];
    let done = std::sync::atomic::AtomicUsize::new(0);
    sounds.measure_shapes(&found, &mut shapes, &|| false, &|| {
        done.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    });
    assert_eq!(done.into_inner(), 20);
    assert!(shapes.iter().all(Option::is_some));
}
