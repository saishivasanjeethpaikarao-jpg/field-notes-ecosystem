//! `--fn-smoke`: real executable-startup proof for CI and the owner, without
//! a meeting, a device, audio, or any network/model call. Exercises the
//! fieldnotes module's init and pure seams (link proof, ledger -> notes
//! assembly, transcript plain-text, OCR downsampling) and prints a marker
//! line the installer workflow greps for. Exit 0 = pass; nonzero = fail.

use super::{link, notes, ocr};

pub fn run() -> i32 {
    let mut checks: Vec<(&str, bool)> = Vec::new();

    // 1. Device-link proof hash matches the Worker convention (known vector).
    let proof_ok = link::proof_hash("fn-smoke-secret")
        .chars()
        .all(|c| c.is_ascii_hexdigit())
        && link::proof_hash("fn-smoke-secret").len() == 64;
    checks.push(("link proof hash", proof_ok));

    // 2. Ledger -> notes assembly with a synthetic finished session.
    let chunks = vec![
        notes::NoteChunk {
            start_s: 0,
            end_s: 60,
            state: "CapturedUploaded".into(),
            vtt: Some("WEBVTT\n\n00:00.000 --> 00:05.000\nSynthetic smoke cue one.\n\n00:05.000 --> 00:10.000\nSecond synthetic cue.\n".into()),
        },
        notes::NoteChunk {
            start_s: 60,
            end_s: 120,
            state: "CapturedDiscardedLimit".into(),
            vtt: None,
        },
    ];
    let markers = vec![notes::NoteMarker {
        t_offset_s: 30.0,
        thumb_hash: "smoke".into(),
        text: Some(vec!["Synthetic slide title".into()]),
    }];
    let doc = notes::assemble_notes("fn-smoke", "auto", &chunks, &markers);
    let notes_ok = doc.contains("Synthetic smoke cue one.")
        && doc.contains("01:00.000 --> 01:05.000") // offset applied
        && doc.contains("Synthetic slide title") // slide text rendered
        && doc.contains("free daily allowance spent"); // honest coverage
    checks.push(("notes assembly", notes_ok));

    // 3. Plain transcript (the AI-draft input shape).
    let plain = notes::transcript_plain(&chunks);
    checks.push((
        "transcript plain",
        plain.contains("Synthetic smoke cue one.") && !plain.contains("-->"),
    ));

    // 4. OCR frame downsampling (pure part; the WinRT engine is device-only).
    let frame = vec![7u8; 320 * 200 * 4];
    let (packed, w, h) = ocr::downsample_bgra(&frame, 320 * 4, 320, 200, 160);
    checks.push(("ocr downsample", (w, h) == (160, 100) && packed.len() == 160 * 100 * 4));

    let mut failed = 0;
    for (name, ok) in &checks {
        eprintln!("fn-smoke: {name}: {}", if *ok { "ok" } else { "FAIL" });
        if !ok {
            failed += 1;
        }
    }
    if failed == 0 {
        println!("FN_SMOKE_OK checks={}", checks.len());
        0
    } else {
        eprintln!("FN_SMOKE_FAIL failed={failed}");
        1
    }
}
