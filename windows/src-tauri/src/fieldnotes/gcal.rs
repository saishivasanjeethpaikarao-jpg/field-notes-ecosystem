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
//! identity-only device link in link.rs) with the calendar.events scope;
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

const GCAL_SCOPE: &str =
    "openid email https://www.googleapis.com/auth/calendar.events";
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

#[derive(Clone, serde::Serialize)]
pub struct GcalStatus {
    pub connected: bool,
    pub email: Option<String>,
}

#[derive(Clone, serde::Serialize)]
pub struct GcalAddResult {
    pub event_link: String,
    pub calendar: String,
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
    let cal_id = ensure_field_notes_calendar(&client, &access)?;
    let body = event_body(&title, start, duration_minutes);
    let (status, json) = post_google_json(
        &client,
        &format!("{CAL_API}/calendars/{}/events", link::urlencode(&cal_id)),
        &access,
        &body,
    )?;
    match status {
        200 | 201 => {
            let link_out = json
                .get("htmlLink")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            Ok(GcalAddResult {
                event_link: link_out,
                calendar: CALENDAR_NAME.to_string(),
            })
        }
        401 => Err("Google Calendar access expired. Connect again from About this laptop.".into()),
        403 => Err(
            "Google did not allow the calendar change. Reconnect and approve the calendar permission."
                .into(),
        ),
        404 => Err("The Field Notes calendar was not found in this Google account. Disconnect and connect again to recreate it.".into()),
        other => Err(format!("Google Calendar answered {other}; the event was not saved")),
    }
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

/// Find the separate Field Notes calendar's id, creating it when absent.
/// Only this calendar is ever read or written.
fn ensure_field_notes_calendar(
    client: &reqwest::blocking::Client,
    access: &str,
) -> Result<String, String> {
    let (status, json) = get_json(
        client,
        &format!("{CAL_API}/users/me/calendarList?maxResults=250"),
        access,
    )?;
    if status == 200 {
        if let Some(id) = pick_field_notes_calendar(&json) {
            return Ok(id);
        }
    } else if status == 401 {
        return Err("Google Calendar access expired. Connect again from About this laptop.".into());
    } else {
        return Err(format!("Google Calendar list answered {status}"));
    }
    let body = serde_json::json!({
        "summary": CALENDAR_NAME,
        "description": "Events reviewed and added from the Field Notes app.",
    });
    let (status, json) = post_google_json(
        client,
        &format!("{CAL_API}/calendars"),
        access,
        &body,
    )?;
    if status == 200 || status == 201 {
        json.get("id")
            .and_then(|v| v.as_str())
            .map(|s| s.to_string())
            .ok_or_else(|| "Google created the calendar without an id".to_string())
    } else {
        Err(format!("could not create the Field Notes calendar (Google answered {status})"))
    }
}

/// The id of the calendar titled "Field Notes" in a calendarList response,
/// or None. Pure: unit-tested.
fn pick_field_notes_calendar(list: &serde_json::Value) -> Option<String> {
    list.get("items")?
        .as_array()?
        .iter()
        .find(|c| c.get("summary").and_then(|v| v.as_str()) == Some(CALENDAR_NAME))
        .and_then(|c| c.get("id"))
        .and_then(|v| v.as_str())
        .map(|s| s.to_string())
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
        assert!(url.contains("calendar.events"));
        assert!(url.contains("redirect_uri=http%3A%2F%2F127.0.0.1%3A9999"));
    }

    #[test]
    fn picks_only_the_field_notes_calendar() {
        let list = serde_json::json!({
            "items": [
                {"id": "primary", "summary": "Personal"},
                {"id": "abc123@group.calendar.google.com", "summary": "Field Notes"},
                {"id": "other", "summary": "Field Notes Extra"},
            ]
        });
        assert_eq!(
            pick_field_notes_calendar(&list),
            Some("abc123@group.calendar.google.com".to_string())
        );
        let empty = serde_json::json!({"items": [{"id": "primary", "summary": "Personal"}]});
        assert_eq!(pick_field_notes_calendar(&empty), None);
        assert_eq!(pick_field_notes_calendar(&serde_json::json!({})), None);
    }

    #[test]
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
