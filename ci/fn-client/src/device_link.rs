//! Device link for Field Notes Windows: Google sign-in -> /v1/device/request.
//!
//! Mirrors the verified Worker contract (worker.js @ f5c3ab7/f0713cd):
//! - POST /v1/device/request verifies the Google idToken against
//!   GOOGLE_AUDIENCES / GOOGLE_AUTHORIZED_PARTIES plus a nonce derived from
//!   a per-device secret, and the Google account must be on the family
//!   allowlist (owner-managed via /manage).
//! - Device states observed in source: pending -> approved (allowlist),
//!   revoked (allowlist | signout). A pending or revoked record can be
//!   upgraded by a new approved request.
//! - GET /v1/device/status reports the current state;
//!   POST /v1/device/disconnect revokes (sign-out).
//!
//! LOCAL SCAFFOLD - dependency-free; hashing and HTTP are injected traits so
//! the CI crate stays std-only. Unit tests run on the next authorized CI.
//! BLOCKED INPUT: no Desktop-app OAuth client exists yet (see
//! windows-protocol.md v4); the idToken below comes from that future client.

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DeviceState {
    /// Request sent, owner allowlist decision pending.
    Pending,
    /// Allowlisted: bearer token usable for /v1/* calls.
    Approved,
    /// Revoked by the owner (allowlist) or by sign-out. A new approved
    /// request can upgrade from here.
    Revoked,
    /// Local state before any request, or after local wipe.
    Unlinked,
}

/// SHA-256 (or better) of the per-device secret, injected so this crate
/// stays dependency-free; the production crate uses ring/sha2.
pub trait Hasher {
    fn hex_digest(&self, data: &[u8]) -> String;
}

/// Minimal HTTP surface for the three device endpoints.
pub trait DeviceApi {
    /// (status code, body json-ish string). Bodies stay opaque here; the
    /// production crate parses them with serde.
    fn post(&self, path: &str, bearer: Option<&str>, body: &str) -> Result<(u16, String), String>;
    fn get(&self, path: &str, bearer: Option<&str>) -> Result<(u16, String), String>;
}

pub struct DeviceLink<'a, A: DeviceApi, H: Hasher> {
    pub api: &'a A,
    pub hasher: &'a H,
    pub state: DeviceState,
    /// Per-device random secret, generated at first launch, stored in the
    /// OS keychain in the real app. Never leaves the device except as a
    /// hash nonce.
    device_secret: [u8; 32],
    /// Device bearer returned by the Worker once approved.
    bearer: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum LinkError {
    /// 401: the Google account is not on the family allowlist (or token
    /// rejected). Surfaced honestly; retrying with the same account is
    /// pointless until the owner adds it.
    NotAllowed,
    Transport(String),
}

impl<'a, A: DeviceApi, H: Hasher> DeviceLink<'a, A, H> {
    pub fn new(api: &'a A, hasher: &'a H, device_secret: [u8; 32]) -> Self {
        DeviceLink { api, hasher, state: DeviceState::Unlinked, device_secret, bearer: None }
    }

    /// Build the exact request body for /v1/device/request. The id_token
    /// comes from the Google OIDC loopback flow (Desktop-app client); the
    /// nonce binds this device secret so a copied token alone cannot link.
    pub fn request_body(&self, google_id_token: &str) -> String {
        let nonce = self.hasher.hex_digest(&self.device_secret);
        format!(
            "{{\"id_token\":\"{}\",\"nonce\":\"{}\",\"platform\":\"windows\"}}",
            google_id_token, nonce
        )
    }

    /// POST /v1/device/request. 200/201 -> Pending (allowlist decides) or
    /// Approved if already allowlisted (body carries the bearer); 401 ->
    /// NotAllowed.
    pub fn request(&mut self, google_id_token: &str) -> Result<DeviceState, LinkError> {
        let body = self.request_body(google_id_token);
        match self.api.post("/v1/device/request", None, &body) {
            Ok((code, resp)) if code == 200 || code == 201 => {
                // Approved responses carry the device bearer; pending do not.
                if let Some(tok) = extract_json_string(&resp, "device_token") {
                    self.bearer = Some(tok);
                    self.state = DeviceState::Approved;
                } else {
                    self.state = DeviceState::Pending;
                }
                Ok(self.state)
            }
            Ok((401, _)) => {
                self.state = DeviceState::Unlinked;
                Err(LinkError::NotAllowed)
            }
            Ok((code, resp)) => Err(LinkError::Transport(format!("unexpected {code}: {resp}"))),
            Err(e) => Err(LinkError::Transport(e)),
        }
    }

    /// Sign out: revoke server-side (best effort) then wipe local credentials.
    pub fn disconnect(&mut self) {
        if let Some(tok) = self.bearer.take() {
            let _ = self.api.post("/v1/device/disconnect", Some(&tok), "{}");
        }
        self.state = DeviceState::Unlinked;
    }

    /// Bearer for /v1/transcribe etc.; None unless Approved.
    pub fn bearer(&self) -> Option<&str> {
        self.bearer.as_deref()
    }
}

/// Tiny helper: pull "key":"value" out of a flat JSON object without serde.
fn extract_json_string(body: &str, key: &str) -> Option<String> {
    let pat = format!("\"{key}\":\"");
    let start = body.find(&pat)? + pat.len();
    let end = body[start..].find('"')? + start;
    Some(body[start..end].to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::RefCell;

    struct TestHasher;
    impl Hasher for TestHasher {
        fn hex_digest(&self, data: &[u8]) -> String {
            data.iter().map(|b| format!("{b:02x}")).collect()
        }
    }

    struct MockApi {
        next: RefCell<(u16, String)>,
        pub last_path: RefCell<String>,
        pub last_bearer: RefCell<Option<String>>,
        pub last_body: RefCell<String>,
    }
    impl MockApi {
        fn new(code: u16, body: &str) -> Self {
            MockApi {
                next: RefCell::new((code, body.to_string())),
                last_path: RefCell::new(String::new()),
                last_bearer: RefCell::new(None),
                last_body: RefCell::new(String::new()),
            }
        }
    }
    impl DeviceApi for MockApi {
        fn post(&self, path: &str, bearer: Option<&str>, body: &str) -> Result<(u16, String), String> {
            *self.last_path.borrow_mut() = path.to_string();
            *self.last_bearer.borrow_mut() = bearer.map(|s| s.to_string());
            *self.last_body.borrow_mut() = body.to_string();
            Ok(self.next.borrow().clone())
        }
        fn get(&self, path: &str, _bearer: Option<&str>) -> Result<(u16, String), String> {
            *self.last_path.borrow_mut() = path.to_string();
            Ok((200, "{}".into()))
        }
    }

    fn secret() -> [u8; 32] {
        [7u8; 32]
    }

    #[test]
    fn approved_response_captures_bearer() {
        let api = MockApi::new(200, r#"{"state":"approved","device_token":"dtok-1"}"#);
        let mut dl = DeviceLink::new(&api, &TestHasher, secret());
        assert_eq!(dl.request("google-id-token").unwrap(), DeviceState::Approved);
        assert_eq!(dl.bearer(), Some("dtok-1"));
        assert_eq!(*api.last_path.borrow(), "/v1/device/request");
        // nonce is the hex of the device secret, never the secret itself
        assert!(api.last_body.borrow().contains(&TestHasher.hex_digest(&secret())));
        assert!(api.last_body.borrow().contains("\"id_token\":\"google-id-token\""));
    }

    #[test]
    fn pending_response_has_no_bearer() {
        let api = MockApi::new(200, r#"{"state":"pending"}"#);
        let mut dl = DeviceLink::new(&api, &TestHasher, secret());
        assert_eq!(dl.request("tok").unwrap(), DeviceState::Pending);
        assert_eq!(dl.bearer(), None);
    }

    #[test]
    fn not_allowlisted_is_honest_error() {
        let api = MockApi::new(401, r#"{"error":"not_allowlisted"}"#);
        let mut dl = DeviceLink::new(&api, &TestHasher, secret());
        assert_eq!(dl.request("tok"), Err(LinkError::NotAllowed));
        assert_eq!(dl.state, DeviceState::Unlinked);
    }

    #[test]
    fn disconnect_revokes_and_wipes() {
        let api = MockApi::new(200, r#"{"state":"approved","device_token":"dtok-1"}"#);
        let mut dl = DeviceLink::new(&api, &TestHasher, secret());
        dl.request("tok").unwrap();
        dl.disconnect();
        assert_eq!(dl.bearer(), None);
        assert_eq!(dl.state, DeviceState::Unlinked);
        assert_eq!(*api.last_path.borrow(), "/v1/device/disconnect");
        assert_eq!(api.last_bearer.borrow().as_deref(), Some("dtok-1"));
    }
}
