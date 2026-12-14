use punks_audio::decode_file;
use std::path::Path;

#[test]
fn decodes_supported_sample_formats() {
    for extension in ["wav", "flac", "mp3", "ogg"] {
        let path = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("tests/fixtures")
            .join(format!("tone.{extension}"));
        let decoded = decode_file(&path).unwrap_or_else(|error| {
            panic!(
                "failed to decode {extension} fixture {}: {error}",
                path.display()
            )
        });

        assert_eq!(decoded.sample_rate, 48_000, "{extension}");
        assert!(decoded.channels > 0, "{extension}");
        assert!(decoded.interleaved.len() >= 12_000, "{extension}");
        assert!(
            (0.25..=1.0).contains(&decoded.source_duration.as_secs_f64()),
            "{extension}"
        );
        assert!(!decoded.truncated, "{extension}");
    }
}

#[test]
fn corrupt_audio_reports_a_decode_error() {
    let path = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures")
        .join("corrupt.wav");
    assert!(decode_file(&path).is_err());
}

/// Sample packs hold AIFF in both byte orders. Written by hand, as no fixture is
/// needed for a header and a ramp.
#[test]
fn decodes_big_and_little_endian_aiff() {
    let ramp: Vec<i16> = (0..9600).map(|i| (i * 3) as i16).collect();
    // 44,100 Hz as the 80-bit float the format requires.
    let rate = [0x40, 0x0e, 0xac, 0x44, 0, 0, 0, 0, 0, 0];
    for (form, codec) in [(b"AIFF", None), (b"AIFC", Some(b"sowt"))] {
        let mut common = Vec::new();
        common.extend(2u16.to_be_bytes());
        common.extend((ramp.len() as u32 / 2).to_be_bytes());
        common.extend(16u16.to_be_bytes());
        common.extend(rate);
        if let Some(codec) = codec {
            common.extend(codec);
            common.extend([0, 0]); // An empty name, padded.
        }
        let sound: Vec<u8> = ramp
            .iter()
            .flat_map(|v| match codec {
                Some(_) => v.to_le_bytes(),
                None => v.to_be_bytes(),
            })
            .collect();
        let mut body = form.to_vec();
        let mut chunk = |id: &[u8; 4], data: &[u8]| {
            body.extend(id);
            body.extend((data.len() as u32).to_be_bytes());
            body.extend(data);
        };
        chunk(b"COMM", &common);
        chunk(b"SSND", &[&[0; 8], &sound[..]].concat());
        let mut file = b"FORM".to_vec();
        file.extend((body.len() as u32).to_be_bytes());
        file.extend(body);

        let name = format!("punks-{}-{}.aif", codec.is_some(), std::process::id());
        let path = std::env::temp_dir().join(name);
        std::fs::write(&path, file).unwrap();
        let decoded = decode_file(&path);
        std::fs::remove_file(&path).unwrap();
        let decoded = decoded.unwrap_or_else(|e| panic!("{codec:?}: {e}"));
        assert_eq!((decoded.sample_rate, decoded.channels), (44_100, 2));
        assert_eq!(decoded.interleaved.len(), ramp.len());
        for (got, want) in decoded.interleaved.iter().zip(&ramp) {
            assert!((got - *want as f32 / 32768.0).abs() < 1e-4, "{codec:?}");
        }
    }
}
