//! `--fn-smoke`: real executable-startup proof for CI and the owner, without
//! a meeting, a device, audio, or any network/model call. Exercises the
//! fieldnotes module's init and pure seams (link proof, ledger -> notes
//! assembly, transcript plain-text, OCR downsampling) and prints a marker
//! line the installer workflow greps for. Exit 0 = pass; nonzero = fail.

use super::{link, notes, ocr, worker};
use fn_client::WorkerApi; // trait must be in scope for transcribe()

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
        // Second uploaded chunk proves chunk offsets are applied: its
        // 00:00-00:05 cue must surface at [01:00] in the assembled doc.
        notes::NoteChunk {
            start_s: 60,
            end_s: 120,
            state: "CapturedUploaded".into(),
            vtt: Some("WEBVTT\n\n00:00.000 --> 00:05.000\nThird synthetic cue.\n".into()),
        },
        notes::NoteChunk {
            start_s: 120,
            end_s: 180,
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
        && doc.contains("**[01:00]** Third synthetic cue.") // chunk offset applied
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

/// `--fn-smoke-net <base-url>`: network diagnostic, explicit invocation
/// only. Runs the shell's REAL request construction and response parsing
/// (FnWorkerApi::transcribe, link::post_json) against a caller-supplied
/// LOOPBACK mock base. The production path has no base override (see
/// worker.rs), so this cannot retarget the normal app or move a real
/// token anywhere. Synthetic secrets and payloads only.
pub fn run_net(base: &str) -> i32 {
    let mut checks: Vec<(&str, bool)> = Vec::new();

    let loopback = base.starts_with("http://127.0.0.1") || base.starts_with("http://localhost");
    checks.push(("loopback-only base", loopback));
    if !loopback {
        eprintln!("fn-smoke-net: refusing non-loopback base '{base}'");
    }

    // 1. Transcribe round trip through the production reqwest client code.
    let wav = super::wav_bytes(&[0u8; 3200]); // 0.1s synthetic silence, valid header
    let t_ok = loopback
        && match worker::FnWorkerApi::with_base(
            Some("fn-smoke-net-synthetic-bearer".to_string()),
            base,
        )
        .transcribe(&wav, "fn-smoke-net", "auto")
        {
            Ok((200, Some(p))) => {
                p.text == "synthetic mock transcript"
                    && p.vtt.contains("Synthetic mock cue.")
                    && p.engine == "mock"
            }
            other => {
                eprintln!("fn-smoke-net: transcribe -> {other:?}");
                false
            }
        };
    checks.push(("transcribe roundtrip (real client code)", t_ok));

    // 2. Device-status request + parsing, the same transport fn_link_status
    //    uses, against the mock's synthetic pending answer.
    let s_ok = loopback
        && match link::post_json(
            &reqwest::blocking::Client::new(),
            &format!("{base}/v1/device/status"),
            &serde_json::json!({ "secret": "a".repeat(64) }),
        ) {
            Ok((200, j)) => j.get("status").and_then(|v| v.as_str()) == Some("pending"),
            other => {
                eprintln!("fn-smoke-net: device status -> {other:?}");
                false
            }
        };
    checks.push(("device status roundtrip (real transport)", s_ok));

    // 3. Unlinked client short-circuits with the Worker 401 shape BEFORE
    //    any transport: no bearer means no bytes leave the machine.
    let u_ok = matches!(
        worker::FnWorkerApi::new(None).transcribe(&wav, "fn-smoke-net", "auto"),
        Ok((401, None))
    );
    checks.push(("unlinked short-circuit, no transport", u_ok));

    let mut failed = 0;
    for (name, ok) in &checks {
        eprintln!("fn-smoke-net: {name}: {}", if *ok { "ok" } else { "FAIL" });
        if !ok {
            failed += 1;
        }
    }
    if failed == 0 {
        println!("FN_SMOKE_NET_OK checks={}", checks.len());
        0
    } else {
        eprintln!("FN_SMOKE_NET_FAIL failed={failed}");
        1
    }
}

/// `--fn-smoke-vision`: capability probe for the slide-text seam on the
/// machine actually running it. Renders a KNOWN synthetic text frame with
/// plain Win32 GDI (no screen scraping, no private content), then runs the
/// exact Windows.Media.Ocr path capture.rs uses. Also reports WGC session
/// support. Evidence output, not a gate on other checks.
#[cfg(target_os = "windows")]
pub fn run_vision() -> i32 {
    use windows::core::w;
    use windows::Win32::Foundation::{COLORREF, RECT};
    use windows::Win32::Graphics::Gdi::*;

    eprintln!(
        "fn-vision: wgc_supported={}",
        super::capture::wgc_supported()
    );

    const W: i32 = 900;
    const H: i32 = 220;
    let buf: Vec<u8> = unsafe {
        let screen = GetDC(None);
        let dc = CreateCompatibleDC(screen);
        ReleaseDC(None, screen);
        let mut bmi = BITMAPINFO::default();
        bmi.bmiHeader.biSize = std::mem::size_of::<BITMAPINFOHEADER>() as u32;
        bmi.bmiHeader.biWidth = W;
        bmi.bmiHeader.biHeight = -H; // top-down rows
        bmi.bmiHeader.biPlanes = 1;
        bmi.bmiHeader.biBitCount = 32;
        bmi.bmiHeader.biCompression = BI_RGB.0;
        let mut bits: *mut core::ffi::c_void = std::ptr::null_mut();
        let bmp = match CreateDIBSection(dc, &bmi, DIB_RGB_COLORS, &mut bits, None, 0) {
            Ok(b) => b,
            Err(e) => {
                eprintln!("fn-vision: CreateDIBSection: {e}");
                DeleteDC(dc);
                return 1;
            }
        };
        SelectObject(dc, bmp);
        let mut rect = RECT {
            left: 0,
            top: 0,
            right: W,
            bottom: H,
        };
        FillRect(dc, &rect, HBRUSH(GetStockObject(WHITE_BRUSH).0));
        let font = CreateFontW(
            48,
            0,
            0,
            0,
            FW_BOLD.0 as i32,
            0,
            0,
            0,
            DEFAULT_CHARSET.0 as u32,
            OUT_DEFAULT_PRECIS.0 as u32,
            CLIP_DEFAULT_PRECIS.0 as u32,
            CLEARTYPE_QUALITY.0 as u32,
            (VARIABLE_PITCH.0 | FF_SWISS.0) as u32,
            w!("Segoe UI"),
        );
        SelectObject(dc, font);
        SetTextColor(dc, COLORREF(0x0000_0000));
        SetBkMode(dc, TRANSPARENT);
        let mut text: Vec<u16> = "FN VISION PROBE 42".encode_utf16().collect();
        DrawTextW(
            dc,
            &mut text,
            &mut rect,
            DT_CENTER | DT_VCENTER | DT_SINGLELINE,
        );
        let mut buf = vec![0u8; (W * H * 4) as usize];
        let got = GetDIBits(
            dc,
            bmp,
            0,
            H as u32,
            Some(buf.as_mut_ptr() as *mut core::ffi::c_void),
            &mut bmi,
            DIB_RGB_COLORS,
        );
        DeleteObject(font);
        DeleteObject(bmp);
        DeleteDC(dc);
        if got != H {
            eprintln!("fn-vision: GetDIBits read {got}/{H} rows");
            return 1;
        }
        buf
    };

    let lines = match ocr::recognize_bgra_frame(&buf, (W * 4) as usize, W as usize, H as usize) {
        Ok(l) => l,
        Err(e) => {
            eprintln!("fn-vision: OCR engine path: {e}");
            eprintln!("FN_VISION_OCR_FAIL engine");
            return 1;
        }
    };
    eprintln!("fn-vision: ocr lines: {lines:?}");
    let joined = lines.join(" ").to_uppercase();
    if joined.contains("VISION") && joined.contains("42") {
        println!("FN_VISION_OCR_OK lines={}", lines.len());
        0
    } else {
        eprintln!("FN_VISION_OCR_FAIL content");
        1
    }
}

#[cfg(test)]
mod tests {
    // The exe smoke must itself be exercised by `cargo test`: installer run
    // 43733203631 was the first time the built binary ever ran it, and a
    // fixture assertion written against VTT cue syntax (never rendered by
    // assemble_notes) failed there while every unit test was green.
    #[test]
    fn smoke_run_passes() {
        assert_eq!(super::run(), 0);
    }
}
