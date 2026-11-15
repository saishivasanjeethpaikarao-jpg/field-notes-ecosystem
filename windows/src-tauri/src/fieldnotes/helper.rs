//! fn-audio-helper sidecar management.
//!
//! The helper (ci/helper/windows-system-audio-helper.c, MIT, adapted from
//! OpenWhispr's in-repo C source) is the ONLY capture path for meeting audio
//! in v1: WASAPI process-tree loopback. PCM s16 mono comes back on stdout,
//! JSON events on stderr. The helper self-terminates when its stdin closes
//! (parent-death detection), so a shell crash never leaves capture running.
//!
//! NOT VERIFIED at runtime yet: this module is integration preparation and
//! has only been checked by the compiler in CI (cargo check), never run on a
//! real Windows session.

use std::io::{BufRead, BufReader, Read};
use std::process::{Child, ChildStdout, Command, Stdio};

/// Result of `fn-audio-helper probe`. Mirrors the helper's JSON contract.
#[derive(serde::Deserialize, serde::Serialize, Clone, Debug)]
pub struct ProbeResult {
    pub ok: bool,
    #[serde(rename = "supportsSystemAudio", default)]
    pub supports_system_audio: bool,
    #[serde(rename = "supportsNativeCapture", default)]
    pub supports_native_capture: bool,
    #[serde(default)]
    pub error: Option<String>,
}

/// One JSON event line from the helper's stderr.
#[derive(serde::Deserialize, Clone, Debug)]
pub struct HelperEvent {
    #[serde(rename = "type")]
    pub kind: String,
    #[serde(default)]
    pub code: Option<String>,
    #[serde(default)]
    pub message: Option<String>,
}

/// Locate the staged sidecar next to the running executable.
/// Name matches tauri.conf.json externalBin ("binaries/fn-audio-helper"):
/// Tauri appends the target triple at bundle time.
pub fn sidecar_path() -> Option<std::path::PathBuf> {
    let exe_dir = std::env::current_exe().ok()?.parent()?.to_path_buf();
    for name in [
        "fn-audio-helper-x86_64-pc-windows-msvc.exe",
        "fn-audio-helper.exe",
    ] {
        let p = exe_dir.join(name);
        if p.exists() {
            return Some(p);
        }
    }
    // Dev layout: CI stages it under windows/src-tauri/binaries/.
    let dev = exe_dir
        .join("binaries")
        .join("fn-audio-helper-x86_64-pc-windows-msvc.exe");
    dev.exists().then_some(dev)
}

/// One process holding an audio session on the default render endpoint.
#[derive(serde::Deserialize, serde::Serialize, Clone, Debug)]
pub struct AudioSessionInfo {
    pub pid: u32,
    pub name: String,
    /// "active" | "inactive" | "expired"
    pub state: String,
}

#[derive(serde::Deserialize)]
struct SessionListWire {
    ok: bool,
    #[serde(default)]
    sessions: Vec<AudioSessionInfo>,
    #[serde(default)]
    error: Option<String>,
}

/// Processes currently holding audio sessions (the process picker's data).
/// pid 0 / synthetic system sessions are filtered out; inactive sessions are
/// kept so the UI can show recently-playing apps, marked as inactive.
pub fn list_sessions() -> Result<Vec<AudioSessionInfo>, String> {
    let path = sidecar_path().ok_or("fn-audio-helper sidecar not found")?;
    let out = Command::new(path)
        .arg("list-sessions")
        .output()
        .map_err(|e| format!("list-sessions spawn failed: {e}"))?;
    let wire: SessionListWire = serde_json::from_slice(&out.stdout)
        .map_err(|e| format!("list-sessions returned unparseable output: {e}"))?;
    if !wire.ok {
        return Err(wire.error.unwrap_or_else(|| "list-sessions failed".into()));
    }
    Ok(wire.sessions.into_iter().filter(|s| s.pid != 0).collect())
}

pub fn probe() -> Result<ProbeResult, String> {
    let path = sidecar_path().ok_or("fn-audio-helper sidecar not found")?;
    let out = Command::new(path)
        .arg("probe")
        .output()
        .map_err(|e| format!("probe spawn failed: {e}"))?;
    serde_json::from_slice(&out.stdout)
        .map_err(|e| format!("probe returned unparseable output: {e}"))
}

/// Capture scope for `start`. Wording honesty rule: ExcludeSelf captures
/// ALL system sound except Field Notes itself - the UI must say exactly
/// that, never "meeting only". IncludeProcess captures only the chosen
/// app's process tree (the scope the user actually wants for meetings).
#[derive(Clone, Debug)]
pub enum CaptureTarget {
    /// --exclude-pid <self>: whole system except this app. Wider scope,
    /// requires its own explicit consent naming what is captured.
    ExcludeSelf,
    /// --include-pid N: only that process tree (e.g. the browser running
    /// the meeting). Requires the user to have picked the app in the UI.
    IncludeProcess(u32),
}

pub struct HelperSession {
    child: Child,
    pcm: ChildStdout,
    events: BufReader<std::process::ChildStderr>,
}

impl HelperSession {
    pub fn start(target: &CaptureTarget, sample_rate: u32) -> Result<Self, String> {
        let path = sidecar_path().ok_or("fn-audio-helper sidecar not found")?;
        let mut cmd = Command::new(path);
        cmd.arg("start").arg("--sample-rate").arg(sample_rate.to_string());
        match target {
            CaptureTarget::ExcludeSelf => {
                cmd.arg("--exclude-pid")
                    .arg(std::process::id().to_string());
            }
            CaptureTarget::IncludeProcess(pid) => {
                cmd.arg("--include-pid").arg(pid.to_string());
            }
        }
        // stdin is piped and NEVER written to: closing it (drop) or our own
        // exit makes the helper's stdin monitor stop capture.
        let mut child = cmd
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|e| format!("helper spawn failed: {e}"))?;
        let pcm = child.stdout.take().ok_or("helper stdout missing")?;
        let events = BufReader::new(child.stderr.take().ok_or("helper stderr missing")?);
        Ok(HelperSession { child, pcm, events })
    }

    /// Read exactly `buf.len()` PCM bytes; Ok(false) on clean EOF.
    pub fn read_pcm(&mut self, buf: &mut [u8]) -> Result<bool, String> {
        match self.pcm.read_exact(buf) {
            Ok(()) => Ok(true),
            Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => Ok(false),
            Err(e) => Err(format!("pcm read failed: {e}")),
        }
    }

    /// Next helper event (blocking on one stderr line).
    pub fn next_event(&mut self) -> Option<HelperEvent> {
        let mut line = String::new();
        match self.events.read_line(&mut line) {
            Ok(0) | Err(_) => None,
            Ok(_) => serde_json::from_str(line.trim()).ok(),
        }
    }

    /// Stop capture: dropping stdin signals the helper; then reap it.
    pub fn stop(mut self) {
        drop(self.child.stdin.take());
        let _ = self.child.wait();
    }
}
