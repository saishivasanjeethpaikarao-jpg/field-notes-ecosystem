//! Meeting notes assembly, review, persistence and export.
//!
//! What a "note" is here (reconciled with the family service, 2026-11-15):
//! the verified Worker returns per-chunk transcripts (text/speakers/vtt).
//! Its generative summaries are SUSPENDED after a real wrong-language
//! incident (worker.js:603), so no AI summary is claimed - the notes are the
//! stitched transcript itself, interleaved with selected-window slide-change
//! markers and an honest coverage section. Audio is never persisted; the
//! transcript text is (same as the Android app).
//!
//! STATUS: pure functions unit-tested; file I/O static-reviewed only.

use serde::{Deserialize, Serialize};
use tauri::{AppHandle, Manager, State};

use super::FnState;

fn safe_id(meeting_id: &str) -> String {
    meeting_id
        .chars()
        .map(|c| if c.is_alphanumeric() || c == '-' || c == '_' { c } else { '_' })
        .collect()
}

fn meetings_dir(app: &AppHandle) -> Result<std::path::PathBuf, String> {
    let dir = app
        .path()
        .app_data_dir()
        .map_err(|e| format!("app_data_dir: {e}"))?
        .join("meetings");
    std::fs::create_dir_all(&dir).map_err(|e| format!("mkdir: {e}"))?;
    Ok(dir)
}

/// Assemble the notes document from the finished ledger snapshot plus the
/// selected-window marker file (when slide timestamping ran) and persist it
/// under app_data_dir/meetings/. Called at session end, after every chunk
/// reached a terminal ledger state.
pub fn build_and_store(
    app: &AppHandle,
    meeting_id: &str,
    language: &str,
    snap: &super::LedgerSnapshot,
) -> Result<std::path::PathBuf, String> {
    let chunks: Vec<NoteChunk> = snap
        .rows
        .iter()
        .map(|r| NoteChunk {
            start_s: r.start_s,
            end_s: r.end_s,
            state: r.state.clone(),
            vtt: r.vtt.clone(),
        })
        .collect();
    let markers = read_markers(app, meeting_id);
    let doc = assemble_notes(meeting_id, language, &chunks, &markers);
    let dir = meetings_dir(app)?;
    let path = dir.join(format!("{}.md", safe_id(meeting_id)));
    std::fs::write(&path, doc).map_err(|e| format!("write notes: {e}"))?;
    // Plain stitched transcript, the exact input an on-demand AI draft is
    // built from. Text only, never audio.
    let plain = transcript_plain(&chunks);
    std::fs::write(dir.join(format!("{}.transcript.txt", safe_id(meeting_id))), plain)
        .map_err(|e| format!("write transcript: {e}"))?;
    Ok(path)
}

/// Plain transcript text in time order (the /v1/notes/draft input shape).
pub fn transcript_plain(chunks: &[NoteChunk]) -> String {
    let mut out = String::new();
    for c in chunks {
        if let Some(vtt) = &c.vtt {
            let shifted = offset_vtt(vtt, c.start_s);
            for line in shifted.lines() {
                let t = line.trim();
                if t.is_empty()
                    || t.starts_with("WEBVTT")
                    || t.starts_with("NOTE")
                    || t.contains(" --> ")
                    || t.chars().all(|ch| ch.is_ascii_digit())
                {
                    continue;
                }
                out.push_str(t);
                out.push(' ');
            }
        }
    }
    out.trim().to_string()
}

/// Slide-change markers persisted by capture.rs (same field names).
fn read_markers(app: &AppHandle, meeting_id: &str) -> Vec<NoteMarker> {
    let Ok(dir) = app.path().app_data_dir() else { return Vec::new() };
    let path = dir.join(format!("slide-markers-{}.json", safe_id(meeting_id)));
    let Ok(text) = std::fs::read_to_string(path) else { return Vec::new() };
    serde_json::from_str(&text).unwrap_or_default()
}

#[derive(Clone, serde::Serialize)]
pub struct MeetingInfo {
    pub id: String,
    pub modified_ms: u64,
}

/// Meetings with stored notes, newest first (persistence across restarts).
#[tauri::command]
pub fn fn_list_meetings(app: AppHandle) -> Result<Vec<MeetingInfo>, String> {
    let dir = meetings_dir(&app)?;
    let mut out = Vec::new();
    if let Ok(entries) = std::fs::read_dir(&dir) {
        for e in entries.flatten() {
            let name = e.file_name().to_string_lossy().to_string();
            if let Some(id) = name.strip_suffix(".md") {
                let modified_ms = e
                    .metadata()
                    .and_then(|m| m.modified())
                    .ok()
                    .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                    .map(|d| d.as_millis() as u64)
                    .unwrap_or(0);
                out.push(MeetingInfo { id: id.to_string(), modified_ms });
            }
        }
    }
    out.sort_by(|a, b| b.modified_ms.cmp(&a.modified_ms));
    Ok(out)
}

/// The stored notes document for review in the app.
#[tauri::command]
pub fn fn_get_notes(app: AppHandle, meeting_id: String) -> Result<String, String> {
    let path = meetings_dir(&app)?.join(format!("{}.md", safe_id(&meeting_id)));
    std::fs::read_to_string(&path).map_err(|_| "no notes stored for this meeting".to_string())
}

/// Export a copy to the user's Documents folder. Returns the saved path.
#[tauri::command]
pub fn fn_export_notes(app: AppHandle, meeting_id: String) -> Result<String, String> {
    let src = meetings_dir(&app)?.join(format!("{}.md", safe_id(&meeting_id)));
    let text = std::fs::read_to_string(&src).map_err(|_| "no notes stored for this meeting".to_string())?;
    let docs = dirs::document_dir().ok_or("Documents folder not found")?;
    let dest = docs.join(format!("Field Notes - {}.md", safe_id(&meeting_id)));
    std::fs::write(&dest, text).map_err(|e| format!("export: {e}"))?;
    Ok(dest.to_string_lossy().to_string())
}

#[derive(Clone, Serialize, Deserialize)]
pub struct NoteChunk {
    pub start_s: u32,
    pub end_s: u32,
    pub state: String,
    pub vtt: Option<String>,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct NoteMarker {
    pub t_offset_s: f64,
    pub thumb_hash: String,
    /// On-device OCR lines read at this change (None = OCR off/unavailable).
    #[serde(default)]
    pub text: Option<Vec<String>>,
}

fn fmt_ts(seconds: f64) -> String {
    let s = seconds.max(0.0);
    let h = (s / 3600.0).floor() as u32;
    let m = ((s % 3600.0) / 60.0).floor() as u32;
    let sec = s % 60.0;
    format!("{h:02}:{m:02}:{sec:06.3}")
}

fn parse_ts(ts: &str) -> Option<f64> {
    // WebVTT: [HH:]MM:SS.mmm
    let parts: Vec<&str> = ts.trim().split(':').collect();
    let (h, m, s) = match parts.as_slice() {
        [m, s] => (0.0, m.parse::<f64>().ok()?, s.parse::<f64>().ok()?),
        [h, m, s] => (h.parse::<f64>().ok()?, m.parse::<f64>().ok()?, s.parse::<f64>().ok()?),
        _ => return None,
    };
    Some(h * 3600.0 + m * 60.0 + s)
}

/// Shift every cue timestamp in a chunk's VTT by the chunk's meeting offset.
/// Unparseable lines pass through unchanged (never drop content silently).
pub fn offset_vtt(vtt: &str, offset_s: u32) -> String {
    let mut out = String::with_capacity(vtt.len() + 64);
    for line in vtt.lines() {
        if let Some((start, rest)) = line.split_once(" --> ") {
            let end = rest.split_whitespace().next().unwrap_or("");
            if let (Some(s), Some(e)) = (parse_ts(start), parse_ts(end)) {
                out.push_str(&fmt_ts(s + offset_s as f64));
                out.push_str(" --> ");
                out.push_str(&fmt_ts(e + offset_s as f64));
                out.push('\n');
                continue;
            }
        }
        out.push_str(line);
        out.push('\n');
    }
    out
}

/// Assemble the meeting notes document (Markdown). Deterministic, no
/// inference: transcript cues in time order, slide markers at their offsets,
/// coverage gaps named honestly.
pub fn assemble_notes(
    meeting_id: &str,
    language: &str,
    chunks: &[NoteChunk],
    markers: &[NoteMarker],
) -> String {
    let mut doc = String::new();
    doc.push_str(&format!("# Field Notes - {meeting_id}\n\n"));
    doc.push_str(&format!("Language: {language}\n"));
    let total = chunks.iter().map(|c| c.end_s).max().unwrap_or(0);
    doc.push_str(&format!("Duration: {}:{:02}\n\n", total / 60, total % 60));
    doc.push_str("AI notes: drafted only on demand, from this transcript, with source quotes \
                  for review. Automatic summaries stay suspended on the family service.\n");
    doc.push_str("No audio is saved on this laptop.\n\n");

    doc.push_str("## Transcript\n\n");
    // Merge cues and slide markers in time order.
    let mut entries: Vec<(f64, String)> = Vec::new();
    for c in chunks {
        if let Some(vtt) = &c.vtt {
            let shifted = offset_vtt(vtt, c.start_s);
            let mut cue_start: Option<f64> = None;
            let mut text_lines: Vec<String> = Vec::new();
            let mut flush = |entries: &mut Vec<(f64, String)>, cue_start: Option<f64>, text_lines: &mut Vec<String>| {
                if !text_lines.is_empty() {
                    entries.push((cue_start.unwrap_or(0.0), text_lines.join(" ")));
                    text_lines.clear();
                }
            };
            for line in shifted.lines() {
                if line.is_empty() || line.starts_with("WEBVTT") || line.starts_with("NOTE") {
                    flush(&mut entries, cue_start, &mut text_lines);
                    cue_start = None;
                    continue;
                }
                if line.contains(" --> ") {
                    flush(&mut entries, cue_start, &mut text_lines);
                    cue_start = line.split(" --> ").next().and_then(parse_ts);
                    continue;
                }
                if line.trim().chars().all(|c| c.is_ascii_digit()) && cue_start.is_none() {
                    continue; // bare cue number
                }
                text_lines.push(line.trim().to_string());
            }
            flush(&mut entries, cue_start, &mut text_lines);
        }
    }
    for m in markers {
        let mut label = "*[slide changed]*".to_string();
        if let Some(lines) = &m.text {
            if !lines.is_empty() {
                label.push_str("\n");
                for line in lines {
                    label.push_str(&format!("> {line}\n"));
                }
            }
        }
        entries.push((m.t_offset_s, label));
    }
    entries.sort_by(|a, b| a.0.partial_cmp(&b.0).unwrap_or(std::cmp::Ordering::Equal));
    for (t, text) in &entries {
        let mm = (*t / 60.0).floor() as u32;
        let ss = (*t % 60.0).floor() as u32;
        doc.push_str(&format!("**[{mm:02}:{ss:02}]** {text}\n\n"));
    }
    if entries.is_empty() {
        doc.push_str("(no transcript captured)\n\n");
    }

    doc.push_str("## Coverage\n\n");
    let gaps: Vec<&NoteChunk> = chunks.iter().filter(|c| c.state != "CapturedUploaded").collect();
    if gaps.is_empty() {
        doc.push_str("Full coverage: every captured part was transcribed.\n");
    } else {
        for g in gaps {
            let reason = match g.state.as_str() {
                "CapturedDiscardedLimit" => "free daily allowance spent",
                "CaptureStoppedLimit" => "capture stopped - free daily allowance spent",
                "CapturedDiscardedFailure" => "could not be sent",
                "Capturing" => "interrupted before upload",
                other => other,
            };
            doc.push_str(&format!(
                "- {}:{:02} - {}:{:02}: {reason}\n",
                g.start_s / 60, g.start_s % 60, g.end_s / 60, g.end_s % 60
            ));
        }
    }
    doc
}

/* ---------- On-demand AI notes draft (reviewed family-service path) ---------- */

/// Same explicit-consent token the reviewed Worker route requires
/// (worker/src/notes_draft.js). It is a protocol token, not a secret: the
/// consent itself is the owner's explicit tap on "Draft notes with AI".
const NOTES_CONSENT: &str = "notes-text-cloudflare-2026-11-14-v1";
const NOTES_PATH: &str = "/v1/notes/draft";

#[derive(Clone, Serialize, Deserialize)]
pub struct DraftItem {
    pub text: String,
    pub source_ids: Vec<String>,
    pub quotes: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub status: Option<String>,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct DraftNotes {
    pub title: String,
    pub findings: Vec<DraftItem>,
    pub observations: Vec<DraftItem>,
    pub follow_ups: Vec<DraftItem>,
    pub uncertainties: Vec<DraftItem>,
}

#[derive(Deserialize)]
struct DraftWireOk {
    draft: DraftNotes,
}

#[derive(Deserialize)]
struct DraftWireErr {
    error: Option<String>,
}

/// On-demand, owner-initiated AI draft from the finished meeting transcript.
/// Uses the reviewed Worker route: quote-verified output, idempotency key,
/// neuron-budgeted, NO automatic retry. Text only - no audio ever leaves for
/// drafting. The draft is shown for review; nothing is saved until the owner
/// accepts it (fn_apply_draft).
#[tauri::command]
pub fn fn_draft_notes(
    state: State<'_, FnState>,
    app: AppHandle,
    meeting_id: String,
) -> Result<DraftNotes, String> {
    let Some(token) = state.bearer() else {
        return Err("This install is not linked to the family service yet.".into());
    };
    let path = meetings_dir(&app)?.join(format!("{}.transcript.txt", safe_id(&meeting_id)));
    let text = std::fs::read_to_string(&path)
        .map_err(|_| "No finished transcript for this meeting yet. Stop the meeting first.".to_string())?;
    if text.trim().is_empty() {
        return Err("This meeting has no transcript text to draft from.".into());
    }
    let resp = reqwest::blocking::Client::new()
        .post(format!("{}{NOTES_PATH}", super::worker::WORKER_BASE))
        .bearer_auth(token)
        .header("X-Notes-Consent", NOTES_CONSENT)
        .json(&serde_json::json!({ "text": text }))
        .send()
        .map_err(|e| format!("draft request could not be sent: {e}"))?;
    let status = resp.status().as_u16();
    match status {
        200 => {
            let ok = resp
                .json::<DraftWireOk>()
                .map_err(|e| format!("draft response could not be read: {e}"))?;
            Ok(ok.draft)
        }
        401 => Err("This install is no longer linked. Link it again from the start screen.".into()),
        413 => Err("This transcript is too large for the free draft. The stitched transcript above is complete and can be reviewed directly.".into()),
        429 => Err("The free daily notes allowance is spent. The stitched transcript above is still complete.".into()),
        202 => Err(resp.json::<DraftWireErr>().ok().and_then(|e| e.error).unwrap_or_else(|| "An earlier draft attempt left no usable result; no automatic repeat was made.".into())),
        502 => Err("No usable source-checked draft this time. The transcript above is unchanged; you can write notes from it.".into()),
        other => Err(format!("draft service answered {other}; the transcript above is unchanged")),
    }
}

/// Append an owner-reviewed draft section to the saved meeting notes. The
/// frontend renders the review UI; this stores only what the owner accepted.
#[tauri::command]
pub fn fn_apply_draft(
    app: AppHandle,
    meeting_id: String,
    section_markdown: String,
) -> Result<(), String> {
    if section_markdown.len() > 18_000 {
        return Err("draft section too large".into());
    }
    let path = meetings_dir(&app)?.join(format!("{}.md", safe_id(&meeting_id)));
    let mut doc = std::fs::read_to_string(&path)
        .map_err(|_| "No saved notes for this meeting.".to_string())?;
    doc.push_str("\n\n## AI notes draft (reviewed before saving)\n\n");
    doc.push_str(section_markdown.trim());
    doc.push('\n');
    std::fs::write(&path, doc).map_err(|e| format!("save draft: {e}"))?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn offsets_cue_timestamps() {
        let vtt = "WEBVTT\n\n00:00:01.000 --> 00:00:04.500\nHello there.\n\n00:00:05.000 --> 00:00:08.000\nSecond cue.\n";
        let out = offset_vtt(vtt, 600);
        assert!(out.contains("00:10:01.000 --> 00:10:04.500"), "{out}");
        assert!(out.contains("00:10:05.000 --> 00:10:08.000"), "{out}");
        assert!(out.contains("Hello there."));
    }

    #[test]
    fn keeps_unparseable_lines() {
        let vtt = "WEBVTT\n\nweird line\n";
        assert!(offset_vtt(vtt, 60).contains("weird line"));
    }

    #[test]
    fn assembles_transcript_markers_and_gaps() {
        let chunks = vec![
            NoteChunk {
                start_s: 0,
                end_s: 600,
                state: "CapturedUploaded".into(),
                vtt: Some("WEBVTT\n\n00:00:01.000 --> 00:00:03.000\nFirst words.\n".into()),
            },
            NoteChunk {
                start_s: 600,
                end_s: 1200,
                state: "CapturedDiscardedLimit".into(),
                vtt: None,
            },
        ];
        let markers = vec![NoteMarker {
            t_offset_s: 62.0,
            thumb_hash: "abc".into(),
            text: Some(vec!["PADDY WEEK 6".into()]),
        }];
        let doc = assemble_notes("team-sync", "en", &chunks, &markers);
        assert!(doc.contains("# Field Notes - team-sync"));
        assert!(doc.contains("**[00:01]** First words."), "{doc}");
        assert!(doc.contains("**[01:02]** *[slide changed]*"), "{doc}");
        assert!(doc.contains("> PADDY WEEK 6"), "{doc}");
        assert!(doc.contains("10:00 - 20:00: free daily allowance spent"), "{doc}");
        assert!(doc.contains("summaries stay suspended"), "{doc}");
        // Markers are interleaved in time order: slide at 1:02 after first cue.
        let cue_pos = doc.find("First words.").unwrap();
        let slide_pos = doc.find("[slide changed]").unwrap();
        assert!(cue_pos < slide_pos);
    }

    #[test]
    fn full_coverage_says_so() {
        let chunks = vec![NoteChunk {
            start_s: 0,
            end_s: 60,
            state: "CapturedUploaded".into(),
            vtt: None,
        }];
        let doc = assemble_notes("m", "en", &chunks, &[]);
        assert!(doc.contains("Full coverage"));
    }
}

/// Human-readable title for a meeting id such as
/// "weekly-review-2026-11-161830" ("Weekly review"). Ids that do not carry
/// the shell's "-YYYY-MM-DDHHMM" start-time suffix are returned unchanged,
/// so notes recorded by older builds keep their stored identity.
pub fn display_title(meeting_id: &str) -> String {
    let Some((stem, _, _)) = split_id_time(meeting_id) else {
        return meeting_id.to_string();
    };
    let words: Vec<String> = stem
        .split('-')
        .filter(|w| !w.is_empty())
        .map(|w| {
            let mut chars = w.chars();
            match chars.next() {
                Some(first) => first.to_uppercase().collect::<String>() + chars.as_str(),
                None => String::new(),
            }
        })
        .collect();
    if words.is_empty() {
        meeting_id.to_string()
    } else {
        words.join(" ")
    }
}

/// Splits "<slug>-YYYY-MM-DDHHMM" into (slug, ymd, hm). The shell stamps
/// ids from `Date.toISOString()`, so ymd/hm are UTC. The stamp is the last
/// 14 chars shaped 0000-00-000000, preceded by a dash.
fn split_id_time(id: &str) -> Option<(&str, &str, &str)> {
    let b = id.as_bytes();
    if b.len() < 15 {
        return None;
    }
    let stamp_start = b.len() - 14;
    if b[stamp_start - 1] != b'-' {
        return None;
    }
    let sb = &b[stamp_start..];
    if sb[4] != b'-' || sb[7] != b'-' {
        return None;
    }
    if !sb
        .iter()
        .enumerate()
        .all(|(i, c)| i == 4 || i == 7 || c.is_ascii_digit())
    {
        return None;
    }
    // Stamp bytes validated ASCII above, so these slice boundaries are safe.
    let stamp = &id[stamp_start..];
    let stem = &id[..stamp_start - 1];
    if stem.is_empty() {
        return None;
    }
    Some((stem, &stamp[0..10], &stamp[10..14]))
}

/// RFC 5545 TEXT escaping.
fn ics_escape(text: &str) -> String {
    let mut out = String::with_capacity(text.len() + 16);
    for c in text.chars() {
        match c {
            '\\' => out.push_str("\\\\"),
            ';' => out.push_str("\\;"),
            ',' => out.push_str("\\,"),
            '\n' => out.push_str("\\n"),
            '\r' => {}
            _ => out.push(c),
        }
    }
    out
}

/// Folds a content line at 75 octets (CRLF + single space continuation).
fn ics_fold(line: &str) -> String {
    let mut out = String::new();
    let mut current = String::new();
    for c in line.chars() {
        let w = c.len_utf8();
        if current.len() + w > 75 {
            out.push_str(&current);
            out.push_str("\r\n ");
            current = String::from(" ");
        }
        current.push(c);
    }
    out.push_str(&current);
    out
}

/// Builds a VEVENT for a meeting. The id's UTC start stamp becomes DTSTART;
/// the calendar app shows a prefilled editor and the person confirms there,
/// so a one-hour placeholder length is used and can be adjusted before saving.
pub fn build_ics(meeting_id: &str, notes: &str, dtstamp_utc: &str) -> String {
    let title = display_title(meeting_id);
    let (dtstart, dtend) = match split_id_time(meeting_id) {
        Some((_, ymd, hm)) => {
            let y: i64 = ymd[0..4].parse().unwrap_or(1970);
            let mo: i64 = ymd[5..7].parse().unwrap_or(1);
            let d: i64 = ymd[8..10].parse().unwrap_or(1);
            let h: i64 = hm[0..2].parse().unwrap_or(0);
            let mi: i64 = hm[2..4].parse().unwrap_or(0);
            let (ey, emo, ed, eh, emi) = add_one_hour(y, mo, d, h, mi);
            (
                format!("{:04}{:02}{:02}T{:02}{:02}00Z", y, mo, d, h, mi),
                format!("{:04}{:02}{:02}T{:02}{:02}00Z", ey, emo, ed, eh, emi),
            )
        }
        None => (dtstamp_utc.to_string(), dtstamp_utc.to_string()),
    };
    let mut body = String::new();
    body.push_str("BEGIN:VCALENDAR\r\nVERSION:2.0\r\nPRODID:-//Field Notes//Meeting//EN\r\n");
    body.push_str("BEGIN:VEVENT\r\n");
    body.push_str(&ics_fold(&format!("UID:{}@fieldnotes", ics_escape(meeting_id))));
    body.push_str("\r\n");
    body.push_str(&format!("DTSTAMP:{dtstamp_utc}\r\nDTSTART:{dtstart}\r\nDTEND:{dtend}\r\n"));
    body.push_str(&ics_fold(&format!("SUMMARY:{}", ics_escape(&title))));
    body.push_str("\r\n");
    body.push_str(&ics_fold(&format!("DESCRIPTION:{}", ics_escape(notes))));
    body.push_str("\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n");
    body
}

/// Leap-year aware +1h for the placeholder event length.
fn add_one_hour(y: i64, mo: i64, d: i64, h: i64, mi: i64) -> (i64, i64, i64, i64, i64) {
    const DIM: [i64; 12] = [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
    let leap = (y % 4 == 0 && y % 100 != 0) || y % 400 == 0;
    let mut (y, mo, d, h) = (y, mo, d, h + 1);
    if h >= 24 {
        h = 0;
        d += 1;
        let dim = if mo == 2 && leap { 29 } else { DIM[(mo - 1) as usize] };
        if d > dim {
            d = 1;
            mo += 1;
            if mo > 12 {
                mo = 1;
                y += 1;
            }
        }
    }
    (y, mo, d, h, mi)
}

/// Writes a calendar file for the meeting and opens it with the laptop's
/// calendar app, which shows a prefilled event; nothing is saved to any
/// calendar until the person confirms it there. Same consent shape as the
/// phone's INSERT-intent handoff: explicit tap, local file, confirm in the
/// calendar app.
#[tauri::command]
pub fn fn_create_calendar_event(app: AppHandle, meeting_id: String) -> Result<String, String> {
    let src = meetings_dir(&app)?.join(format!("{}.md", safe_id(&meeting_id)));
    let text =
        std::fs::read_to_string(&src).map_err(|_| "no notes stored for this meeting".to_string())?;
    let docs = dirs::document_dir().ok_or("Documents folder not found")?;
    let dest = docs.join(format!("Field Notes - {}.ics", safe_id(&meeting_id)));
    let dtstamp = {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);
        unix_to_ics(now)
    };
    std::fs::write(&dest, build_ics(&meeting_id, &text, &dtstamp))
        .map_err(|e| format!("calendar file: {e}"))?;
    open::that_detached(&dest).map_err(|e| format!("could not open the calendar app: {e}"))?;
    Ok(dest.to_string_lossy().to_string())
}

/// Seconds-since-epoch to YYYYMMDDTHHMMSSZ (UTC), no external crates.
fn unix_to_ics(secs: u64) -> String {
    let days = (secs / 86_400) as i64;
    let rem = secs % 86_400;
    let (h, mi, s) = (rem / 3600, (rem % 3600) / 60, rem % 60);
    // Civil-from-days (Howard Hinnant's algorithm).
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = if m <= 2 { y + 1 } else { y };
    format!("{:04}{:02}{:02}T{:02}{:02}{:02}Z", y, m, d, h, mi, s)
}

#[cfg(test)]
mod calendar_tests {
    use super::*;

    #[test]
    fn display_title_humanizes_shell_ids() {
        assert_eq!(display_title("weekly-review-2026-11-161830"), "Weekly Review");
        assert_eq!(display_title("meeting-2026-01-010900"), "Meeting");
        assert_eq!(display_title("vet-visit-2026-11-140900"), "Vet Visit");
    }

    #[test]
    fn display_title_keeps_unknown_ids_unchanged() {
        assert_eq!(display_title("old-meeting-without-stamp"), "old-meeting-without-stamp");
        assert_eq!(display_title("2026-11-161830"), "2026-11-161830");
        assert_eq!(display_title(""), "");
    }

    #[test]
    fn ics_escapes_text_chars() {
        assert_eq!(ics_escape("a;b,c\\d\ne\rf"), "a\\;b\\,c\\\\d\\nef");
    }

    #[test]
    fn ics_event_uses_id_start_utc_and_one_hour() {
        let ics = build_ics("weekly-review-2026-11-161830", "Groundnut notes.", "20261117T000000Z");
        assert!(ics.contains("DTSTART:20261116T183000Z"));
        assert!(ics.contains("DTEND:20261116T193000Z"));
        assert!(ics.contains("SUMMARY:Weekly Review"));
        assert!(ics.contains("UID:weekly-review-2026-11-161830@fieldnotes"));
        assert!(ics.contains("DESCRIPTION:Groundnut notes."));
        assert!(ics.starts_with("BEGIN:VCALENDAR\r\n"));
        assert!(ics.ends_with("END:VCALENDAR\r\n"));
    }

    #[test]
    fn ics_midnight_rolls_to_next_day_and_year() {
        let ics = build_ics("n-2026-12-312330", "x", "20261117T000000Z");
        assert!(ics.contains("DTSTART:20261231T233000Z"));
        assert!(ics.contains("DTEND:20270101T003000Z"));
        let leap = build_ics("n-2028-02-282330", "x", "20261117T000000Z");
        assert!(leap.contains("DTEND:20280229T003000Z"));
    }

    #[test]
    fn ics_fold_wraps_long_lines_under_75_octets() {
        let long = "DESCRIPTION:".to_string() + &"a".repeat(200);
        let folded = ics_fold(&long);
        for line in folded.split("\r\n") {
            assert!(line.len() <= 75, "line too long: {}", line.len());
        }
        assert!(folded.contains("\r\n "));
    }

    #[test]
    fn unix_to_ics_matches_known_epoch() {
        assert_eq!(unix_to_ics(0), "19700101T000000Z");
        // 2026-11-17 00:00:00 UTC = 1794873600
        assert_eq!(unix_to_ics(1_794_873_600), "20261117T000000Z");
    }
}
