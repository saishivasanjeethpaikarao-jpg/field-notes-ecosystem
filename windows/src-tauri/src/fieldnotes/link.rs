//! Device link + Google sign-in for the Windows shell.
//!
//! Mirrors the Android protocol (field_notes/lib/device_connection.dart +
//! google_calendar.dart) against the family Worker:
//!   1. This install holds a random 64-hex secret; the service stores
//!      sha256("Bearer " + secret). The secret IS the transcribe bearer.
//!   2. Google sign-in uses the Field Notes Windows Desktop OAuth client
//!      (loopback 127.0.0.1 redirect, PKCE) with nonce = that hash, so the
//!      Worker can verify the signed identity echoes this install's proof.
//!   3. POST /v1/device/request {secret, label, idToken}: approved at once
//!      when the Google account is on the owner-managed allowlist, else
//!      pending for the owner (or not-on-family-list).
//!   4. /v1/device/status {secret} reports approved/pending/revoked.
//!
//! Identity only: the OAuth scope is `openid email`. No Calendar, no Drive,
//! no extra scopes. The ID token is sent only to the family Worker with the
//! access request and is never stored or logged.
//!
//! STATUS (2026-11-15): static-reviewed only; never run at runtime. The
//! loopback listener, token exchange and Worker calls need the authorized
//! compile/test milestone for their first real check.

use super::FnState;
use rand::RngCore;
use sha2::{Digest, Sha256};
use std::io::{Read, Write};
use std::net::TcpListener;
use tauri::{AppHandle, Emitter, Manager, State};

/// Field Notes Windows Desktop OAuth client (Google Auth Platform, project
/// field-notes-514607, created 2026-11-15 under the user's scoped approval).
/// The backend accepts this client in GOOGLE_AUDIENCES +
/// GOOGLE_AUTHORIZED_PARTIES (worker/wrangler.toml).
pub const DESKTOP_CLIENT_ID: &str =
    "177490111819-9k0jlij2fmk7b379nc9itihrljr4tji4.apps.googleusercontent.com";

/// Installed-app client secret. Google treats Desktop-app client secrets as
/// public by design: every shipped binary carries it and Google does not
/// rely on its secrecy for installed apps (PKCE is the real protection of
/// the code exchange). This is NOT a server credential.
pub(crate) const DESKTOP_CLIENT_SECRET: &str = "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";

pub(crate) const AUTH_ENDPOINT: &str = "https://accounts.google.com/o/oauth2/v2/auth";
pub(crate) const TOKEN_ENDPOINT: &str = "https://oauth2.googleapis.com/token";
/// Identity only - no other Google data.
const SCOPE: &str = "openid email";
const DEVICE_LABEL: &str = "Field Notes Windows";
/// How long the loopback listener waits for the user to finish sign-in.
const LISTEN_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(300);

fn sha256_hex(bytes: &[u8]) -> String {
    let digest = Sha256::digest(bytes);
    digest.iter().map(|b| format!("{b:02x}")).collect()
}

pub(crate) fn b64url_nopad(bytes: &[u8]) -> String {
    const T: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    let mut out = String::with_capacity(bytes.len() * 4 / 3 + 2);
    for chunk in bytes.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = *chunk.get(1).unwrap_or(&0) as u32;
        let b2 = *chunk.get(2).unwrap_or(&0) as u32;
        let n = (b0 << 16) | (b1 << 8) | b2;
        out.push(T[(n >> 18) as usize & 63] as char);
        out.push(T[(n >> 12) as usize & 63] as char);
        if chunk.len() > 1 {
            out.push(T[(n >> 6) as usize & 63] as char);
        }
        if chunk.len() > 2 {
            out.push(T[n as usize & 63] as char);
        }
    }
    out
}

pub(crate) fn urlencode(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                out.push(b as char)
            }
            _ => out.push_str(&format!("%{b:02X}")),
        }
    }
    out
}

/// Load this install's device secret, or create and persist it on first use.
/// Stored under app_data_dir (plain file; it is a bearer-equivalent proof,
/// same protection level as the Android secure-storage entry).
pub fn load_or_create_secret(app: &AppHandle) -> Result<String, String> {
    let dir = app
        .path()
        .app_data_dir()
        .map_err(|e| format!("app_data_dir: {e}"))?;
    std::fs::create_dir_all(&dir).map_err(|e| format!("mkdir: {e}"))?;
    let path = dir.join("device-secret");
    if let Ok(saved) = std::fs::read_to_string(&path) {
        let saved = saved.trim().to_string();
        if saved.len() == 64 && saved.chars().all(|c| c.is_ascii_hexdigit()) {
            return Ok(saved);
        }
    }
    let mut bytes = [0u8; 32];
    rand::rngs::OsRng.fill_bytes(&mut bytes);
    let secret = bytes.iter().map(|b| format!("{b:02x}")).collect::<String>();
    std::fs::write(&path, &secret).map_err(|e| format!("write device-secret: {e}"))?;
    Ok(secret)
}

fn delete_secret(app: &AppHandle) {
    if let Ok(dir) = app.path().app_data_dir() {
        let _ = std::fs::remove_file(dir.join("device-secret"));
    }
}

/// sha256("Bearer " + secret): stored by the service, echoed as the Google
/// nonce during link sign-in.
pub fn proof_hash(secret: &str) -> String {
    sha256_hex(format!("Bearer {secret}").as_bytes())
}

/// pub(crate) so --fn-smoke-net can run this exact transport/parsing code
/// against a local mock with a synthetic secret. Diagnostic mode only.
pub(crate) fn post_json(
    client: &reqwest::blocking::Client,
    url: &str,
    body: &serde_json::Value,
) -> Result<(u16, serde_json::Value), String> {
    let resp = client
        .post(url)
        .json(body)
        .timeout(std::time::Duration::from_secs(20))
        .send()
        .map_err(|e| format!("transport: {e}"))?;
    let status = resp.status().as_u16();
    let json = resp.json::<serde_json::Value>().unwrap_or(serde_json::json!({}));
    Ok((status, json))
}

fn worker_url(path: &str) -> String {
    format!("{}{path}", super::worker::WORKER_BASE)
}

#[derive(Clone, serde::Serialize)]
pub struct LinkStatus {
    /// True only when the service says this install is approved; the bearer
    /// is then set and fn_start_capture can run.
    pub linked: bool,
    /// Raw service state: approved | pending | revoked | rejected |
    /// not-requested | not-linked (no local secret yet) | error.
    pub state: String,
    /// Service reason when given (not-on-family-list, identity-invalid,
    /// identity-unavailable).
    pub reason: Option<String>,
}

/// Check this install's link state with the service. When approved, arms
/// the bearer so capture can start. No secret exists yet -> not-linked.
#[tauri::command]
pub fn fn_link_status(app: AppHandle, state: State<'_, FnState>) -> Result<LinkStatus, String> {
    let dir = app
        .path()
        .app_data_dir()
        .map_err(|e| format!("app_data_dir: {e}"))?;
    let secret = match std::fs::read_to_string(dir.join("device-secret")) {
        Ok(s) if s.trim().len() == 64 => s.trim().to_string(),
        _ => {
            return Ok(LinkStatus {
                linked: false,
                state: "not-linked".into(),
                reason: None,
            })
        }
    };
    let client = reqwest::blocking::Client::new();
    let (code, json) = post_json(
        &client,
        &worker_url("/v1/device/status"),
        &serde_json::json!({ "secret": secret }),
    )?;
    if code != 200 {
        return Ok(LinkStatus {
            linked: false,
            state: "error".into(),
            reason: Some(format!("service status {code}")),
        });
    }
    let svc_state = json
        .get("status")
        .and_then(|v| v.as_str())
        .unwrap_or("error")
        .to_string();
    let linked = svc_state == "approved";
    if linked {
        state.set_bearer(secret);
    }
    Ok(LinkStatus {
        linked,
        state: svc_state,
        reason: json
            .get("reason")
            .and_then(|v| v.as_str())
            .map(|s| s.to_string()),
    })
}

/// Begin the Google link: opens the system browser for sign-in (identity
/// only), then sends the service access request. Returns immediately;
/// progress arrives as `fn-link` events: {stage, status?, reason?} with
/// stage = browser-opened | signed-in | done | error. On status approved the
/// bearer is armed.
#[tauri::command]
pub fn fn_begin_google_link(app: AppHandle) -> Result<(), String> {
    let app2 = app.clone();
    std::thread::spawn(move || run_link_flow(app2));
    Ok(())
}

/// Unlink: revoke this install on the service, delete the local secret,
/// clear the bearer. Capture can never start again until a fresh link.
#[tauri::command]
pub fn fn_unlink_device(app: AppHandle, state: State<'_, FnState>) -> Result<(), String> {
    if let Ok(secret) = load_or_create_secret(&app) {
        let client = reqwest::blocking::Client::new();
        let _ = post_json(
            &client,
            &worker_url("/v1/device/disconnect"),
            &serde_json::json!({ "secret": secret }),
        );
    }
    delete_secret(&app);
    state.clear_bearer();
    Ok(())
}

fn emit_link(app: &AppHandle, stage: &str, status: Option<&str>, reason: Option<&str>) {
    let _ = app.emit(
        "fn-link",
        serde_json::json!({ "stage": stage, "status": status, "reason": reason }),
    );
}

fn run_link_flow(app: AppHandle) {
    if let Err(e) = run_link_flow_inner(&app) {
        emit_link(&app, "error", None, Some(&e));
    }
}

fn run_link_flow_inner(app: &AppHandle) -> Result<(), String> {
    let secret = load_or_create_secret(app)?;
    let nonce = proof_hash(&secret);

    // Loopback redirect on a random local port (Desktop client convention).
    let listener =
        TcpListener::bind("127.0.0.1:0").map_err(|e| format!("loopback listener: {e}"))?;
    listener
        .set_nonblocking(false)
        .map_err(|e| format!("listener: {e}"))?;
    let port = listener
        .local_addr()
        .map_err(|e| format!("listener addr: {e}"))?
        .port();
    let redirect_uri = format!("http://127.0.0.1:{port}");

    // PKCE.
    let mut vbytes = [0u8; 48];
    rand::rngs::OsRng.fill_bytes(&mut vbytes);
    let code_verifier = b64url_nopad(&vbytes);
    let code_challenge = b64url_nopad(&Sha256::digest(code_verifier.as_bytes()));

    let auth_url = format!(
        "{AUTH_ENDPOINT}?client_id={}&redirect_uri={}&response_type=code&scope={}&nonce={}&code_challenge={}&code_challenge_method=S256&access_type=online",
        urlencode(DESKTOP_CLIENT_ID),
        urlencode(&redirect_uri),
        urlencode(SCOPE),
        urlencode(&nonce),
        urlencode(&code_challenge),
    );
    open::that_detached(&auth_url).map_err(|e| format!("could not open the browser: {e}"))?;
    emit_link(app, "browser-opened", None, None);

    let code = wait_for_code(&listener)?;
    emit_link(app, "signed-in", None, None);

    let client = reqwest::blocking::Client::new();
    let token_resp = client
        .post(TOKEN_ENDPOINT)
        .form(&[
            ("client_id", DESKTOP_CLIENT_ID),
            ("client_secret", DESKTOP_CLIENT_SECRET),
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
    let id_token = token_json
        .get("id_token")
        .and_then(|v| v.as_str())
        .ok_or_else(|| {
            let desc = token_json
                .get("error_description")
                .or_else(|| token_json.get("error"))
                .and_then(|v| v.as_str())
                .unwrap_or("no id_token in response");
            format!("Google sign-in did not return identity proof: {desc}")
        })?;

    // Access request with verified identity. The service approves at once
    // when the Google account is on the owner allowlist; otherwise the
    // request waits for the owner (or reports not-on-family-list).
    let (code, json) = post_json(
        &client,
        &worker_url("/v1/device/request"),
        &serde_json::json!({
            "secret": secret,
            "label": DEVICE_LABEL,
            "idToken": id_token,
        }),
    )?;
    if code != 200 {
        return Err(format!("service refused the access request (status {code})"));
    }
    let status = json
        .get("status")
        .and_then(|v| v.as_str())
        .unwrap_or("error")
        .to_string();
    let reason = json
        .get("reason")
        .and_then(|v| v.as_str())
        .map(|s| s.to_string());
    if status == "approved" {
        if let Some(state) = app.try_state::<FnState>() {
            state.set_bearer(secret);
        }
    }
    emit_link(&app, "done", Some(&status), reason.as_deref());
    Ok(())
}

/// Block until the browser redirects to the loopback listener (or timeout).
/// Answers the browser with a minimal "return to the app" page.
pub(crate) fn wait_for_code(listener: &TcpListener) -> Result<String, String> {
    let deadline = std::time::Instant::now() + LISTEN_TIMEOUT;
    loop {
        if std::time::Instant::now() > deadline {
            return Err("sign-in timed out - no response from the browser".into());
        }
        match listener.accept() {
            Ok((mut stream, _)) => {
                let _ = stream.set_read_timeout(Some(std::time::Duration::from_secs(5)));
                let mut buf = [0u8; 4096];
                let n = stream.read(&mut buf).map_err(|e| format!("loopback read: {e}"))?;
                let req = String::from_utf8_lossy(&buf[..n]);
                let line = req.lines().next().unwrap_or("");
                let target = line.split_whitespace().nth(1).unwrap_or("");
                let query = target.split_once('?').map(|(_, q)| q).unwrap_or("");
                let mut code = None;
                let mut error = None;
                for pair in query.split('&') {
                    if let Some((k, v)) = pair.split_once('=') {
                        match k {
                            "code" => code = Some(v.to_string()),
                            "error" => error = Some(v.to_string()),
                            _ => {}
                        }
                    }
                }
                let body = "<!doctype html><meta charset=utf-8><title>Field Notes</title>\
                    <body style=\"font-family:system-ui;margin:4em;text-align:center\">\
                    <h2>Sign-in received</h2><p>You can return to Field Notes now.</p></body>";
                let _ = stream.write_all(
                    format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        body.len(),
                        body
                    )
                    .as_bytes(),
                );
                if let Some(e) = error {
                    return Err(format!("Google sign-in was not completed: {e}"));
                }
                if let Some(c) = code {
                    return Ok(c);
                }
                // A request without a code (favicon, probe): keep waiting.
            }
            Err(e) => return Err(format!("loopback listener: {e}")),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn proof_hash_matches_worker_convention() {
        // sha256("Bearer " + secret), same as worker.js sha256Hex('Bearer ' + body.secret).
        let secret = "00".repeat(32);
        assert_eq!(
            proof_hash(&secret),
            "1063203d85c91593e6009aa2d08b902350fd2af44e3c6f7a970ec2756b3f0371"
        );
    }

    #[test]
    fn b64url_is_unpadded_and_url_safe() {
        assert_eq!(b64url_nopad(b"foobar"), "Zm9vYmFy");
        assert_eq!(b64url_nopad(&[0xfb, 0xff, 0xfe]), "-__-");
    }

    #[test]
    fn urlencode_leaves_unreserved_and_escapes_rest() {
        assert_eq!(urlencode("aZ09-_.~"), "aZ09-_.~");
        assert_eq!(urlencode("a b&c="), "a%20b%26c%3D");
    }
}
