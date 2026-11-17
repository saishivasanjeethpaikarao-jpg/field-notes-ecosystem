//! Google Calendar connect for the Windows shell (owner-reviewed adds only).
//!
//! Mirrors the Android app (field_notes/lib/google_calendar.dart): events go
//! to a SEPARATE "Field Notes" calendar in the owner's Google account, and
//! only after the owner reviews the exact title/date/time/length in the
//! app's dialog. Off by default; the .ics file handoff stays as the
//! no-account fallback. The owner's other calendars are never touched
//! (the OAuth scope is calendar.events, and every call targets only the
//! Field Notes calendar id this module creates).
//!
//! OAuth reuses the Field Notes Windows Desktop client (same client as the
//! identity-only device link in link.rs) with the calendar.app.created scope
//! (the least scope that can create and use an app-owned calendar; verified
//! against the official Google API reference on 2026-11-17). It cannot read
//! or list the owner's other calendars at all;
//! Google's own consent screen is the per-account gate, shown every connect
//! (prompt=consent). The refresh token lives in Windows Credential Manager
//! via the keyring crate - never in files, logs, or this source. It is
//! never sent anywhere except Google's token endpoint.
//!
//! STATUS (2026-11-17): pure functions unit-tested; OAuth/API calls are
//! static-reviewed only and need the authorized compile/test milestone for
//! their first real run. Per the owner-approved scope, no person's actual
//! calendar may be connected just to test this.

use sha2::Digest;
use tauri::{AppHandle, Emitter};

use super::link;
use super::notes;

/// Least scope that supports an app-owned calendar only, verified
/// 2026-11-17 against the official API reference:
/// - calendars.insert requires calendar | calendar.app.created | calendar.calendars
///   (calendar.events is NOT accepted - creating a calendar is impossible under it)
/// - events.insert accepts calendar.app.created
/// - calendarList.list requires calendar.readonly | calendar, so name-based
///   discovery is impossible under the least scope - which also means this
///   module can never select an unrelated existing calendar by name. The id
///   of the calendar THIS install created is stored in Credential Manager.
/// - calendar.app.created per the auth page: "Make secondary Google
///   calendars, and see, create, change, and delete events on them."
/// Sources (fetched 2026-11-17):
///   https://developers.google.com/calendar/api/v3/reference/calendars/insert
///   https://developers.google.com/calendar/api/v3/reference/calendarList/list
///   https://developers.google.com/calendar/api/v3/reference/events/insert
///   https://developers.google.com/calendar/api/auth
const GCAL_SCOPE: &str =
    "openid email https://www.googleapis.com/auth/calendar.app.created";
const CAL_API: &str = "https://www.googleapis.com/calendar/v3";
const USERINFO: &str = "https://openidconnect.googleapis.com/v1/userinfo";
const REVOKE: &str = "https://oauth2.googleapis.com/revoke";
/// Calendar title, identical to the Android app's separate calendar.
const CALENDAR_NAME: &str = "Field Notes";
/// Windows Credential Manager target for the refresh token and the
/// connected-account display email.
const KEYRING_SERVICE: &str = "in.arena.fieldnotes";
const KEY_REFRESH: &str = "gcal-refresh-token";
const KEY_EMAIL: &str = "gcal-email";
/// Id of the secondary calendar created by THIS install. Never the name:
/// name-only matching could select an unrelated existing calendar.
const KEY_CAL_ID: &str = "gcal-calendar-id";

#[derive(Clone, serde::Serialize)]
pub struct GcalStatus {
    pub connected: bool,
    pub email: Option<String>,
}

#[derive(Clone, serde::Serialize)]
pub struct GcalAddResult {
    pub event_link: String,
    pub calendar: String,
    /// True when Google reported the identical event already exists (409 on
    /// the deterministic id): a duplicate click or a retry after an
    /// ambiguous outcome, NOT a new event.
    pub already_saved: bool,
}

// ---------- secure token storage (Windows Credential Manager) ----------

#[cfg(windows)]
fn store_secret(key: &str, value: &str) -> Result<(), String> {
    let entry = keyring::Entry::new(KEYRING_SERVICE, key)
        .map_err(|e| format!("credential store: {e}"))?;
    entry
        .set_password(value)
        .map_err(|e| format!("credential store: {e}"))
}

#[cfg(windows)]
fn read_secret(key: &str) -> Result<Option<String>, String> {
    let entry = keyring::Entry::new(KEYRING_SERVICE, key)
        .map_err(|e| format!("credential store: {e}"))?;
    match entry.get_password() {
        Ok(v) if !v.trim().is_empty() => Ok(Some(v)),
        Ok(_) => Ok(None),
        Err(keyring::Error::NoEntry) => Ok(None),
        Err(e) => Err(format!("credential store: {e}")),
    }
}

#[cfg(windows)]
fn delete_secret(key: &str) {
    if let Ok(entry) = keyring::Entry::new(KEYRING_SERVICE, key) {
        let _ = entry.delete_credential();
    }
}

#[cfg(not(windows))]
fn store_secret(_key: &str, _value: &str) -> Result<(), String> {
    Err("secure token storage is only available on Windows".into())
}

#[cfg(not(windows))]
fn read_secret(_key: &str) -> Result<Option<String>, String> {
    Err("secure token storage is only available on Windows".into())
}

#[cfg(not(windows))]
fn delete_secret(_key: &str) {}

// ---------- commands ----------

/// Whether a Google account is connected for Calendar. Reads only the
/// credential store; no network call, so the About page can poll freely.
#[tauri::command]
pub fn fn_gcal_status() -> Result<GcalStatus, String> {
    let token = read_secret(KEY_REFRESH)?;
    let email = read_secret(KEY_EMAIL).unwrap_or(None);
    Ok(GcalStatus {
        connected: token.is_some(),
        email,
    })
}

/// Connect Google Calendar: opens the browser at Google's consent screen
/// (calendar.events scope), then stores the refresh token in Windows
/// Credential Manager. Progress arrives as `fn-gcal` events:
/// {stage: browser-opened | signed-in | done | error, email?}.
#[tauri::command]
pub fn fn_gcal_connect(app: AppHandle) -> Result<(), String> {
    let app2 = app.clone();
    std::thread::spawn(move || run_connect_flow(app2));
    Ok(())
}

/// Disconnect: delete the stored token and best-effort revoke it at Google.
/// The Field Notes calendar and its events stay in the owner's account;
/// only this install's access is removed.
#[tauri::command]
pub fn fn_gcal_disconnect() -> Result<(), String> {
    if let Ok(Some(token)) = read_secret(KEY_REFRESH) {
        let client = reqwest::blocking::Client::new();
        let _ = client
            .post(REVOKE)
            .form(&[("token", token.as_str())])
            .timeout(std::time::Duration::from_secs(15))
            .send();
    }
    delete_secret(KEY_REFRESH);
    delete_secret(KEY_EMAIL);
    Ok(())
}

/// Add the owner-reviewed event to the Field Notes Google Calendar. The
/// dialog's confirmed values are the only input; nothing is invented here.
/// Idempotent: the event id is a deterministic hash of the reviewed values,
/// so a duplicate click or a retry after an ambiguous transport failure
/// returns already_saved instead of creating a second event.
#[tauri::command]
pub fn fn_gcal_add_event(
    title: String,
    start_utc: String,
    duration_minutes: u32,
) -> Result<GcalAddResult, String> {
    let start = notes::parse_ics_utc(&start_utc)
        .ok_or_else(|| "start must be a real date and time".to_string())?;
    if !(1..=1_440).contains(&duration_minutes) {
        return Err("duration must be between 1 minute and 24 hours".into());
    }
    let title = title.trim().to_string();
    if title.is_empty() {
        return Err("title must not be empty".into());
    }
    let client = reqwest::blocking::Client::new();
    let access = fresh_access_token(&client)?;
    let mut cal_id = ensure_field_notes_calendar(&client, &access)?;
    let mut body = event_body(&title, start, duration_minutes);
    body["id"] = serde_json::Value::String(event_id_for(&title, start, duration_minutes));
    let (mut status, mut json) = post_google_json(
        &client,
        &format!("{CAL_API}/calendars/{}/events", link::urlencode(&cal_id)),
        &access,
        &body,
    )?;
    if status == 404 {
        // The app-created calendar was deleted in Google. Make a fresh one
        // and retry the identical insert once (same id, still idempotent).
        cal_id = create_field_notes_calendar(&client, &access)?;
        let retry = post_google_json(
            &client,
            &format!("{CAL_API}/calendars/{}/events", link::urlencode(&cal_id)),
            &access,
            &body,
        )?;
        status = retry.0;
        json = retry.1;
    }
    insert_outcome(status, &json)
}

// ---------- OAuth connect flow (loopback + PKCE, same pattern as link.rs) ----------

fn emit_gcal(app: &AppHandle, stage: &str, email: Option<&str>, reason: Option<&str>) {
    let _ = app.emit(
        "fn-gcal",
        serde_json::json!({ "stage": stage, "email": email, "reason": reason }),
    );
}

fn run_connect_flow(app: AppHandle) {
    if let Err(e) = run_connect_flow_inner(&app) {
        emit_gcal(&app, "error", None, Some(&e));
    }
}

fn run_connect_flow_inner(app: &AppHandle) -> Result<(), String> {
    let listener = std::net::TcpListener::bind("127.0.0.1:0")
        .map_err(|e| format!("loopback listener: {e}"))?;
    let port = listener
        .local_addr()
        .map_err(|e| format!("listener addr: {e}"))?
        .port();
    let redirect_uri = format!("http://127.0.0.1:{port}");

    let mut vbytes = [0u8; 48];
    {
        use rand::RngCore;
        rand::rngs::OsRng.fill_bytes(&mut vbytes);
    }
    let code_verifier = link::b64url_nopad(&vbytes);
    let code_challenge =
        link::b64url_nopad(&sha2::Sha256::digest(code_verifier.as_bytes()));

    let auth_url = build_auth_url(&redirect_uri, &code_challenge);
    open::that_detached(&auth_url).map_err(|e| format!("could not open the browser: {e}"))?;
    emit_gcal(app, "browser-opened", None, None);

    let code = link::wait_for_code(&listener)?;
    emit_gcal(app, "signed-in", None, None);

    let client = reqwest::blocking::Client::new();
    let token_resp = client
        .post(link::TOKEN_ENDPOINT)
        .form(&[
            ("client_id", link::DESKTOP_CLIENT_ID),
            ("client_secret", link::DESKTOP_CLIENT_SECRET),
            ("code", code.as_str()),
            ("grant_type", "authorization_code"),
            ("redirect_uri", redirect_uri.as_str()),
            ("code_verifier", code_verifier.as_str()),
        ])
        .timeout(std::time::Duration::from_secs(20))
        .send()
        .map_err(|e| format!("token exchange transport: {e}"))?;
    let token_json: serde_json::Value = token_resp
        .json()
        .map_err(|e| format!("token exchange parse: {e}"))?;
    let refresh = token_json
        .get("refresh_token")
        .and_then(|v| v.as_str())
        .ok_or_else(|| {
            let desc = token_json
                .get("error_description")
                .or_else(|| token_json.get("error"))
                .and_then(|v| v.as_str())
                .unwrap_or("Google did not return a reusable token");
            format!("Google Calendar connect failed: {desc}")
        })?;

    // Display which account was connected (verified by Google over TLS).
    let access = token_json
        .get("access_token")
        .and_then(|v| v.as_str())
        .ok_or("Google did not return an access token".to_string())?;
    let email = fetch_email(&client, access).unwrap_or(None);

    store_secret(KEY_REFRESH, refresh)?;
    if let Some(e) = &email {
        let _ = store_secret(KEY_EMAIL, e);
    }
    emit_gcal(app, "done", email.as_deref(), None);
    Ok(())
}

/// The consent URL. prompt=consent + access_type=offline are required for
/// Google to return a refresh token on every connect, including reconnects.
fn build_auth_url(redirect_uri: &str, code_challenge: &str) -> String {
    format!(
        "{}?client_id={}&redirect_uri={}&response_type=code&scope={}&code_challenge={}&code_challenge_method=S256&access_type=offline&prompt=consent",
        link::AUTH_ENDPOINT,
        link::urlencode(link::DESKTOP_CLIENT_ID),
        link::urlencode(redirect_uri),
        link::urlencode(GCAL_SCOPE),
        link::urlencode(code_challenge),
    )
}

fn fetch_email(client: &reqwest::blocking::Client, access: &str) -> Result<Option<String>, String> {
    let resp = client
        .get(USERINFO)
        .bearer_auth(access)
        .timeout(std::time::Duration::from_secs(15))
        .send()
        .map_err(|e| format!("userinfo: {e}"))?;
    let json: serde_json::Value = resp.json().unwrap_or(serde_json::json!({}));
    Ok(json
        .get("email")
        .and_then(|v| v.as_str())
        .map(|s| s.to_string()))
}

/// Exchange the stored refresh token for a short-lived access token. A
/// revoked/expired grant deletes the stored token so the UI falls back to
/// not-connected instead of failing repeatedly.
fn fresh_access_token(client: &reqwest::blocking::Client) -> Result<String, String> {
    let refresh = read_secret(KEY_REFRESH)?
        .ok_or("Google Calendar is not connected. Connect it from About this laptop.".to_string())?;
    let resp = client
        .post(link::TOKEN_ENDPOINT)
        .form(&[
            ("client_id", link::DESKTOP_CLIENT_ID),
            ("client_secret", link::DESKTOP_CLIENT_SECRET),
            ("refresh_token", refresh.as_str()),
            ("grant_type", "refresh_token"),
        ])
        .timeout(std::time::Duration::from_secs(20))
        .send()
        .map_err(|e| format!("token refresh transport: {e}"))?;
    let json: serde_json::Value = resp.json().unwrap_or(serde_json::json!({}));
    if let Some(access) = json.get("access_token").and_then(|v| v.as_str()) {
        return Ok(access.to_string());
    }
    let err = json
        .get("error")
        .and_then(|v| v.as_str())
        .unwrap_or("unknown");
    if err == "invalid_grant" {
        delete_secret(KEY_REFRESH);
        delete_secret(KEY_EMAIL);
        return Err("Google Calendar access was revoked. Connect again from About this laptop.".into());
    }
    Err(format!("Google token refresh failed: {err}"))
}

// ---------- Calendar API ----------

fn get_json(
    client: &reqwest::blocking::Client,
    url: &str,
    access: &str,
) -> Result<(u16, serde_json::Value), String> {
    let resp = client
        .get(url)
        .bearer_auth(access)
        .timeout(std::time::Duration::from_secs(20))
        .send()
        .map_err(|e| format!("transport: {e}"))?;
    let status = resp.status().as_u16();
    let json = resp.json::<serde_json::Value>().unwrap_or(serde_json::json!({}));
    Ok((status, json))
}

fn post_google_json(
    client: &reqwest::blocking::Client,
    url: &str,
    access: &str,
    body: &serde_json::Value,
) -> Result<(u16, serde_json::Value), String> {
    let resp = client
        .post(url)
        .bearer_auth(access)
        .json(body)
        .timeout(std::time::Duration::from_secs(20))
        .send()
        .map_err(|e| format!("transport: {e}"))?;
    let status = resp.status().as_u16();
    let json = resp.json::<serde_json::Value>().unwrap_or(serde_json::json!({}));
    Ok((status, json))
}

/// The id of the Field Notes calendar created by this install: the stored
/// id when present, otherwise a new secondary calendar whose id is stored.
/// Discovery by name is deliberately impossible (the least scope cannot
/// list calendars), so an unrelated existing calendar can never be picked.
fn ensure_field_notes_calendar(
    client: &reqwest::blocking::Client,
    access: &str,
) -> Result<String, String> {
    if let Some(id) = read_secret(KEY_CAL_ID)? {
        return Ok(id);
    }
    create_field_notes_calendar(client, access)
}

/// Create the secondary Field Notes calendar (calendars.insert; under the
/// calendar.app.created scope this is the only kind of calendar the app can
/// make) and store its id in Windows Credential Manager.
fn create_field_notes_calendar(
    client: &reqwest::blocking::Client,
    access: &str,
) -> Result<String, String> {
    let body = serde_json::json!({
        "summary": CALENDAR_NAME,
        "description": "Events reviewed and added from the Field Notes Windows app.",
    });
    let (status, json) = post_google_json(
        client,
        &format!("{CAL_API}/calendars"),
        access,
        &body,
    )?;
    if status == 200 || status == 201 {
        let id = json
            .get("id")
            .and_then(|v| v.as_str())
            .ok_or_else(|| "Google created the calendar without an id".to_string())?
            .to_string();
        store_secret(KEY_CAL_ID, &id)?;
        Ok(id)
    } else if status == 401 {
        Err("Google Calendar access expired. Connect again from About this laptop.".into())
    } else if status == 403 {
        Err("Google did not allow creating the Field Notes calendar. Reconnect and approve the calendar permission.".into())
    } else {
        Err(format!("could not create the Field Notes calendar (Google answered {status})"))
    }
}

/// Deterministic event id for idempotent inserts. Google requires
/// lowercase a-v and 0-9 (base32hex), at least 5 chars; lowercase hex is a
/// subset, so the sha256 of the reviewed values qualifies. Identical
/// reviewed values produce the identical id, so Google answers a repeat
/// insert with 409 instead of creating a duplicate - this is what makes a
/// double click and a retry after an ambiguous transport failure safe.
fn event_id_for(title: &str, start: (i64, i64, i64, i64, i64, i64), duration_minutes: u32) -> String {
    let (y, mo, d, h, mi, _) = start;
    let material = format!("fieldnotes|{title}|{y:04}-{mo:02}-{d:02}T{h:02}:{mi:02}Z|{duration_minutes}");
    let digest = sha2::Sha256::digest(material.as_bytes());
    let hex: String = digest.iter().map(|b| format!("{b:02x}")).collect();
    format!("fn{}", &hex[..30])
}

/// Map an events.insert response to an outcome. Pure: unit-tested for every
/// branch. 404 is handled by the caller (calendar recreate + one retry) and
/// never reaches this function.
fn insert_outcome(status: u16, json: &serde_json::Value) -> Result<GcalAddResult, String> {
    match status {
        200 | 201 => Ok(GcalAddResult {
            event_link: json
                .get("htmlLink")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string(),
            calendar: CALENDAR_NAME.to_string(),
            already_saved: false,
        }),
        409 => Ok(GcalAddResult {
            event_link: String::new(),
            calendar: CALENDAR_NAME.to_string(),
            already_saved: true,
        }),
        401 => Err("Google Calendar access expired. Connect again from About this laptop.".into()),
        403 => Err(
            "Google did not allow the calendar change. Reconnect and approve the calendar permission."
                .into(),
        ),
        other => Err(format!("Google Calendar answered {other}; the event was not saved. Retrying the same event will not duplicate it.")),
    }
}

/// The events.insert body for an owner-reviewed event, UTC times, mirroring
/// the Android NoteCalendarEvent (title + short pointer description, real
/// duration). Pure: unit-tested.
fn event_body(
    title: &str,
    start: (i64, i64, i64, i64, i64, i64),
    duration_minutes: u32,
) -> serde_json::Value {
    let (y, mo, d, h, mi, _) = start;
    let (ey, emo, ed, eh, emi) =
        notes::add_minutes((y, mo, d, h, mi), duration_minutes);
    serde_json::json!({
        "summary": title,
        "description": format!(
            "Recorded with Field Notes ({duration_minutes} min). Full notes are saved in the app under Past meetings."
        ),
        "start": {
            "dateTime": format!("{y:04}-{mo:02}-{d:02}T{h:02}:{mi:02}:00Z"),
            "timeZone": "UTC",
        },
        "end": {
            "dateTime": format!("{ey:04}-{emo:02}-{ed:02}T{eh:02}:{emi:02}:00Z"),
            "timeZone": "UTC",
        },
    })
}

#[cfg(test)]
mod gcal_tests {
    use super::*;

    #[test]
    fn auth_url_requests_offline_calendar_scope_with_pkce() {
        let url = build_auth_url("http://127.0.0.1:9999", "challenge123");
        assert!(url.starts_with(link::AUTH_ENDPOINT));
        assert!(url.contains("access_type=offline"));
        assert!(url.contains("prompt=consent"));
        assert!(url.contains("code_challenge=challenge123"));
        assert!(url.contains("code_challenge_method=S256"));
        assert!(url.contains("calendar.app.created"));
        assert!(!url.contains("calendar.events%20"), "must not request the broader events scope");
        assert!(url.contains("redirect_uri=http%3A%2F%2F127.0.0.1%3A9999"));
    }

    #[test]
    fn event_id_is_deterministic_and_google_legal() {
        let a = event_id_for("Weekly Review", (2026, 11, 16, 18, 30, 0), 42);
        let b = event_id_for("Weekly Review", (2026, 11, 16, 18, 30, 0), 42);
        assert_eq!(a, b, "same reviewed values must give the same id (duplicate-click safety)");
        assert!(a.len() >= 5 && a.len() <= 1024);
        assert!(a.chars().all(|c| c.is_ascii_digit() || ('a'..='v').contains(&c)),
            "Google requires base32hex (a-v, 0-9): {a}");
        // Any change to the reviewed values changes the id.
        assert_ne!(a, event_id_for("Weekly Review", (2026, 11, 16, 18, 31, 0), 42));
        assert_ne!(a, event_id_for("Weekly Review", (2026, 11, 16, 18, 30, 0), 43));
        assert_ne!(a, event_id_for("Weekly review", (2026, 11, 16, 18, 30, 0), 42));
    }

    #[test]
    fn insert_outcome_maps_every_branch() {
        let ok = serde_json::json!({"htmlLink": "https://calendar.google.com/event?eid=x"});
        let r = insert_outcome(200, &ok).unwrap();
        assert!(!r.already_saved && r.event_link.contains("eid=x") && r.calendar == "Field Notes");
        let r = insert_outcome(201, &serde_json::json!({})).unwrap();
        assert!(!r.already_saved && r.event_link.is_empty());
        // 409: identical event already exists - retry/duplicate click is NOT an error.
        let r = insert_outcome(409, &serde_json::json!({})).unwrap();
        assert!(r.already_saved);
        assert!(insert_outcome(401, &serde_json::json!({})).unwrap_err().contains("Connect again"));
        assert!(insert_outcome(403, &serde_json::json!({})).unwrap_err().contains("permission"));
        let e = insert_outcome(500, &serde_json::json!({})).unwrap_err();
        assert!(e.contains("500") && e.contains("will not duplicate"));
    }

    #[test]
    fn event_body_uses_reviewed_values_and_real_duration() {    #[test]
    fn event_body_uses_reviewed_values_and_real_duration() {
        let body = event_body("Weekly Review", (2026, 11, 16, 18, 30, 0), 42);
        assert_eq!(body["summary"], "Weekly Review");
        assert_eq!(body["start"]["dateTime"], "2026-11-16T18:30:00Z");
        assert_eq!(body["end"]["dateTime"], "2026-11-16T19:12:00Z");
        assert_eq!(body["start"]["timeZone"], "UTC");
        assert!(body["description"]
            .as_str()
            .unwrap()
            .contains("Recorded with Field Notes (42 min)"));
    }

    #[test]
    fn event_body_rolls_over_midnight() {
        let body = event_body("N", (2026, 12, 31, 23, 30, 0), 90);
        assert_eq!(body["end"]["dateTime"], "2027-01-01T01:00:00Z");
    }
}
