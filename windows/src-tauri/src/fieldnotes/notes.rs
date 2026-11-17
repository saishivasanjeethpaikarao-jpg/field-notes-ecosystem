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
    let meetings = meetings_dir(&app)?;
    let docs = dirs::document_dir().ok_or("Documents folder not found")?;
    let dest = export_notes_core(&meetings, &docs, &meeting_id)?;
    Ok(dest.to_string_lossy().to_string())
}

/// Export with explicit folders, so fixture tests can cover the real
/// read/write path without a Tauri runtime.
fn export_notes_core(
    meetings: &std::path::Path,
    docs: &std::path::Path,
    meeting_id: &str,
) -> Result<std::path::PathBuf, String> {
    let src = meetings.join(format!("{}.md", safe_id(meeting_id)));
    let text = std::fs::read_to_string(&src).map_err(|_| "no notes stored for this meeting".to_string())?;
    let dest = docs.join(format!("Field Notes - {}.md", safe_id(meeting_id)));
    std::fs::write(&dest, text).map_err(|e| format!("export: {e}"))?;
    Ok(dest)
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
    apply_draft_core(&meetings_dir(&app)?, &meeting_id, &section_markdown)
}

/// Draft-append with an explicit folder, fixture-testable like export.
fn apply_draft_core(
    meetings: &std::path::Path,
    meeting_id: &str,
    section_markdown: &str,
) -> Result<(), String> {
    if section_markdown.len() > 18_000 {
        return Err("draft section too large".into());
    }
    let path = meetings.join(format!("{}.md", safe_id(meeting_id)));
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
/// RFC 5545 folding: physical lines at most 75 octets, continuations start
/// with one space. The continuation space occupies one of the 75 octets, so
/// after the first wrap the content limit drops to 74. (CI run 44081275872
/// caught the previous version double-counting the space: 76-octet lines.)
fn ics_fold(line: &str) -> String {
    let mut out = String::new();
    let mut current = String::new();
    let mut limit = 75usize;
    for c in line.chars() {
        let w = c.len_utf8();
        if current.len() + w > limit {
            out.push_str(&current);
            out.push_str("\r\n ");
            current.clear();
            limit = 74;
        }
        current.push(c);
    }
    out.push_str(&current);
    out
}

/// Strictly parses "YYYYMMDDTHHMMSSZ" into (y, mo, d, h, mi, s), rejecting
/// impossible dates (Feb 30, hour 24, ...). No fallback value exists: the
/// caller must supply a real, owner-confirmed start.
pub(crate) fn parse_ics_utc(stamp: &str) -> Option<(i64, i64, i64, i64, i64, i64)> {
    const DIM: [i64; 12] = [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
    let b = stamp.as_bytes();
    if b.len() != 16 || b[8] != b'T' || b[15] != b'Z' {
        return None;
    }
    if !b
        .iter()
        .enumerate()
        .all(|(i, c)| i == 8 || i == 15 || c.is_ascii_digit())
    {
        return None;
    }
    let n = |a: usize, z: usize| stamp[a..z].parse::<i64>().ok();
    let (y, mo, d, h, mi, sec) = (n(0, 4)?, n(4, 6)?, n(6, 8)?, n(9, 11)?, n(11, 13)?, n(13, 15)?);
    if !(1..=12).contains(&mo) || h > 23 || mi > 59 || sec > 59 {
        return None;
    }
    let leap = (y % 4 == 0 && y % 100 != 0) || y % 400 == 0;
    let dim = if mo == 2 && leap { 29 } else { DIM[(mo - 1) as usize] };
    if !(1..=dim).contains(&d) {
        return None;
    }
    Some((y, mo, d, h, mi, sec))
}

/// Days since 1970-01-01 to (year, month, day) - Howard Hinnant's algorithm.
fn civil_from_days(z: i64) -> (i64, i64, i64) {
    let z = z + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    (if m <= 2 { y + 1 } else { y }, m, d)
}

/// (year, month, day) to days since 1970-01-01 - Hinnant's inverse.
fn days_from_civil(y: i64, m: i64, d: i64) -> i64 {
    let y = if m <= 2 { y - 1 } else { y };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = y - era * 400;
    let doy = (153 * (if m > 2 { m - 3 } else { m + 9 }) + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

/// Seconds-since-epoch to YYYYMMDDTHHMMSSZ (UTC), no external crates.
fn unix_to_ics(secs: u64) -> String {
    let days = (secs / 86_400) as i64;
    let rem = secs % 86_400;
    let (h, mi, s) = (rem / 3600, (rem % 3600) / 60, rem % 60);
    let (y, m, d) = civil_from_days(days);
    format!("{:04}{:02}{:02}T{:02}{:02}{:02}Z", y, m, d, h, mi, s)
}

/// Civil start (y, mo, d, h, mi) plus a duration in minutes, rollover-safe
/// across midnight, month, year and leap day via day arithmetic.
pub(crate) fn add_minutes(start: (i64, i64, i64, i64, i64), add: u32) -> (i64, i64, i64, i64, i64) {
    let (y, mo, d, h, mi) = start;
    let total = h * 60 + mi + add as i64;
    let (days, rem) = (total / 1440, total % 1440);
    let (ny, nmo, nd) = civil_from_days(days_from_civil(y, mo, d) + days);
    (ny, nmo, nd, rem / 60, rem % 60)
}

/// The start stamp embedded in a shell-generated meeting id. Provenance:
/// verified in windows/out/app.js currentMeetingId() - the shell builds the
/// id from `new Date().toISOString()` at capture start, so the stamp is a
/// genuine UTC start recorded by this app on this laptop, not a guess.
/// It is still only a suggestion; the owner confirms it in the dialog.
fn recorded_start_utc(meeting_id: &str) -> Option<String> {
    let (_, ymd, hm) = split_id_time(meeting_id)?;
    Some(format!("{}T{}00Z", ymd.replace('-', ""), hm))
}

/// Reads the recorded "Duration: M:SS" line from stored notes (written by
/// assemble_notes from real chunk timestamps). Whole minutes; the owner can
/// adjust it in the dialog.
fn parse_stored_duration(notes: &str) -> Option<u32> {
    for line in notes.lines() {
        if let Some(rest) = line.strip_prefix("Duration: ") {
            let (m, sec) = rest.trim().split_once(':')?;
            let m: u32 = m.trim().parse().ok()?;
            let sec: u32 = sec.trim().parse().ok()?;
            if sec > 59 {
                return None;
            }
            return Some(m);
        }
    }
    None
}

/// Suggested calendar details for the confirmation dialog. Every field is
/// a suggestion the owner can change; nothing here creates anything.
#[derive(Clone, Serialize)]
pub struct CalendarPrefill {
    pub title: String,
    pub recorded_start_utc: Option<String>,
    pub duration_minutes: Option<u32>,
}

/// Suggestions for the Add to Calendar dialog: title from the id slug,
/// start from the stamp the app recorded at capture start (None for older
/// records without one), duration from the stored notes (None when the
/// stored document has no parseable Duration line).
#[tauri::command]
pub fn fn_calendar_prefill(app: AppHandle, meeting_id: String) -> Result<CalendarPrefill, String> {
    let src = meetings_dir(&app)?.join(format!("{}.md", safe_id(&meeting_id)));
    let text = std::fs::read_to_string(&src)
        .map_err(|_| "no notes stored for this meeting".to_string())?;
    Ok(CalendarPrefill {
        title: display_title(&meeting_id),
        recorded_start_utc: recorded_start_utc(&meeting_id),
        duration_minutes: parse_stored_duration(&text),
    })
}

/// What actually happened after creating the calendar file, so the frontend
/// never claims an editor opened when none did.
#[derive(Clone, Serialize)]
pub struct CalendarOutcome {
    pub path: String,
    /// Only means the OS accepted the file-open request; it does not prove
    /// a calendar editor actually appeared, so the UI says "passed to",
    /// never "opened".
    pub launched: bool,
}

/// Writes a calendar file from the owner-confirmed dialog values and tries
/// to open it with the laptop's default handler for .ics files. No times or
/// durations are invented: start must be a real date the owner confirmed
/// (prefilled from the recorded start when one exists), and the duration is
/// the owner's value (prefilled from the stored recording length). `launched`
/// reports whether an application accepted the file; on machines with no
/// calendar app associated the file is still written and the UI says so.
/// Same consent shape as the phone's INSERT-intent handoff: explicit tap,
/// local file, confirm in the calendar app. This is not Google Calendar
/// sync - it hands a file to whatever calendar app the laptop has.
#[tauri::command]
pub fn fn_create_calendar_event(
    app: AppHandle,
    meeting_id: String,
    title: String,
    start_utc: String,
    duration_minutes: u32,
) -> Result<CalendarOutcome, String> {
    let (y, mo, d, h, mi, _) = parse_ics_utc(&start_utc)
        .ok_or_else(|| "start must be a real date and time".to_string())?;
    if !(1..=1_440).contains(&duration_minutes) {
        return Err("duration must be between 1 minute and 24 hours".into());
    }
    let title = if title.trim().is_empty() {
        display_title(&meeting_id)
    } else {
        title.trim().to_string()
    };
    let src = meetings_dir(&app)?.join(format!("{}.md", safe_id(&meeting_id)));
    let text = std::fs::read_to_string(&src)
        .map_err(|_| "no notes stored for this meeting".to_string())?;
    let docs = dirs::document_dir().ok_or("Documents folder not found")?;
    let dest = docs.join(format!("Field Notes - {}.ics", safe_id(&meeting_id)));
    let dtstamp = {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);
        unix_to_ics(now)
    };
    std::fs::write(
        &dest,
        build_ics(&meeting_id, &title, (y, mo, d, h, mi), duration_minutes, &text, &dtstamp),
    )
    .map_err(|e| format!("calendar file: {e}"))?;
    let launched = open::that_detached(&dest).is_ok();
    Ok(CalendarOutcome {
        path: dest.to_string_lossy().to_string(),
        launched,
    })
}

/// Builds a VEVENT from owner-confirmed details. No field is invented here:
/// start and duration come from the confirmed dialog values, and the
/// description mirrors the Android app's calendar text (short pointer, not
/// the full transcript).
pub fn build_ics(
    uid: &str,
    title: &str,
    start: (i64, i64, i64, i64, i64),
    duration_minutes: u32,
    notes: &str,
    dtstamp_utc: &str,
) -> String {
    let (y, mo, d, h, mi) = start;
    let (ey, emo, ed, eh, emi) = add_minutes(start, duration_minutes);
    let _ = notes; // kept in the signature for a future short-summary line
    let desc = format!(
        "Recorded with Field Notes ({duration_minutes} min). Full notes are saved in the app under Past meetings."
    );
    let mut body = String::new();
    body.push_str("BEGIN:VCALENDAR\r\nVERSION:2.0\r\nPRODID:-//Field Notes//Meeting//EN\r\n");
    body.push_str("BEGIN:VEVENT\r\n");
    body.push_str(&ics_fold(&format!("UID:{}@fieldnotes", ics_escape(uid))));
    body.push_str("\r\n");
    body.push_str(&format!(
        "DTSTAMP:{dtstamp_utc}\r\nDTSTART:{y:04}{mo:02}{d:02}T{h:02}{mi:02}00Z\r\nDTEND:{ey:04}{emo:02}{ed:02}T{eh:02}{emi:02}00Z\r\n"
    ));
    body.push_str(&ics_fold(&format!("SUMMARY:{}", ics_escape(title))));
    body.push_str("\r\n");
    body.push_str(&ics_fold(&format!("DESCRIPTION:{}", ics_escape(&desc))));
    body.push_str("\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n");
    body
}

#[cfg(test)]
mod calendar_tests {
    use super::*;

    fn temp_dir(tag: &str) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!("fn-test-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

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
    fn recorded_start_comes_from_verified_shell_stamp() {
        assert_eq!(
            recorded_start_utc("weekly-review-2026-11-161830"),
            Some("20261116T183000Z".to_string())
        );
        assert_eq!(recorded_start_utc("old-meeting-without-stamp"), None);
    }

    #[test]
    fn stored_duration_parses_whole_minutes() {
        assert_eq!(parse_stored_duration("header\nDuration: 42:07\nrest"), Some(42));
        assert_eq!(parse_stored_duration("Duration: 0:45"), Some(0));
        assert_eq!(parse_stored_duration("Duration: 9:99"), None);
        assert_eq!(parse_stored_duration("no duration here"), None);
        assert_eq!(parse_stored_duration("Duration: abc"), None);
    }

    #[test]
    fn parse_ics_utc_accepts_only_real_dates() {
        assert_eq!(
            parse_ics_utc("20261116T183000Z"),
            Some((2026, 11, 16, 18, 30, 0))
        );
        assert!(parse_ics_utc("20280229T235900Z").is_some(), "leap day is real");
        assert_eq!(parse_ics_utc("20260230T000000Z"), None, "Feb 30 rejected");
        assert_eq!(parse_ics_utc("20261116T243000Z"), None, "hour 24 rejected");
        assert_eq!(parse_ics_utc("20261316T183000Z"), None, "month 13 rejected");
        assert_eq!(parse_ics_utc("20261116T1830Z"), None, "wrong length rejected");
        assert_eq!(parse_ics_utc("20261116T183000"), None, "missing Z rejected");
    }

    #[test]
    fn ics_escapes_text_chars() {
        assert_eq!(ics_escape("a;b,c\\d\ne\rf"), "a\\;b\\,c\\\\d\\nef");
    }

    #[test]
    fn ics_event_uses_confirmed_start_and_duration() {
        let ics = build_ics(
            "weekly-review-2026-11-161830",
            "Weekly Review",
            (2026, 11, 16, 18, 30),
            42,
            "notes",
            "20261117T000000Z",
        );
        assert!(ics.contains("DTSTART:20261116T183000Z"));
        assert!(ics.contains("DTEND:20261116T191200Z"), "real 42-minute duration, not an invented hour");
        assert!(ics.contains("SUMMARY:Weekly Review"));
        assert!(ics.contains("UID:weekly-review-2026-11-161830@fieldnotes"));
        assert!(ics.contains("Recorded with Field Notes (42 min)"));
        assert!(ics.starts_with("BEGIN:VCALENDAR\r\n"));
        assert!(ics.ends_with("END:VCALENDAR\r\n"));
    }

    #[test]
    fn ics_duration_rolls_over_midnight_year_and_leap_day() {
        let ics = build_ics("n-2026-12-312330", "N", (2026, 12, 31, 23, 30), 90, "x", "20270101T000000Z");
        assert!(ics.contains("DTEND:20270101T010000Z"));
        let leap = build_ics("n-2028-02-282330", "N", (2028, 2, 28, 23, 30), 60, "x", "20280229T000000Z");
        assert!(leap.contains("DTEND:20280229T003000Z"));
        let non_leap = build_ics("n-2027-02-282330", "N", (2027, 2, 28, 23, 30), 60, "x", "20270301T000000Z");
        assert!(non_leap.contains("DTEND:20270301T003000Z"));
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

    #[test]
    fn civil_day_conversion_round_trips() {
        for (y, m, d) in [(1970, 1, 1), (2026, 11, 17), (2028, 2, 29), (2000, 2, 29), (1900, 3, 1)] {
            assert_eq!(civil_from_days(days_from_civil(y, m, d)), (y, m, d));
        }
        assert_eq!(days_from_civil(1970, 1, 1), 0);
    }

    #[test]
    fn export_core_writes_exact_notes_copy() {
        let meetings = temp_dir("export-m");
        let docs = temp_dir("export-d");
        std::fs::write(meetings.join("vet-visit-2026-11-140900.md"), "stored notes body").unwrap();
        let dest = export_notes_core(&meetings, &docs, "vet-visit-2026-11-140900").unwrap();
        assert!(dest.ends_with("Field Notes - vet-visit-2026-11-140900.md"));
        assert_eq!(std::fs::read_to_string(&dest).unwrap(), "stored notes body");
        assert!(export_notes_core(&meetings, &docs, "missing-2026-11-140900").is_err());
        let _ = std::fs::remove_dir_all(&meetings);
        let _ = std::fs::remove_dir_all(&docs);
    }

    #[test]
    fn apply_draft_core_appends_and_enforces_size_cap() {
        let meetings = temp_dir("draft-m");
        std::fs::write(meetings.join("m-2026-11-161830.md"), "original notes").unwrap();
        apply_draft_core(&meetings, "m-2026-11-161830", "Reviewed section.").unwrap();
        let doc = std::fs::read_to_string(meetings.join("m-2026-11-161830.md")).unwrap();
        assert!(doc.starts_with("original notes"));
        assert!(doc.contains("## AI notes draft (reviewed before saving)"));
        assert!(doc.contains("Reviewed section."));
        let oversized = "x".repeat(18_001);
        assert!(apply_draft_core(&meetings, "m-2026-11-161830", &oversized).is_err());
        assert!(apply_draft_core(&meetings, "missing-2026-11-161830", "x").is_err());
        let _ = std::fs::remove_dir_all(&meetings);
    }
}
