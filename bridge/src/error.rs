//! The one error type of the bridge. It carries what a diagnostic line may hold: never a
//! response body, a credential, or what the Codex CLI wrote to stderr.

use std::borrow::Cow;
use std::io;
use std::path::Path;

use serde_json::Value;

#[derive(Clone, Debug, PartialEq)]
pub struct BridgeError {
    pub message: String,
    /// Names the kind of failure in the log.
    pub code: Option<Cow<'static, str>>,
    pub http_status: Option<u16>,
    pub request_id: Option<String>,
    /// How much the Codex CLI wrote to stderr, and whether only its end was counted.
    pub stderr: Option<StderrSize>,
    /// Likely to be over soon, so worth asking again before the normal interval.
    pub transient: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct StderrSize {
    pub bytes: usize,
    pub truncated: bool,
}

pub const ALREADY_RUNNING: &str = "bridge_already_running";
/// The number JavaScript gives a timed-out request, kept so that logs read the same.
const TIMEOUT_CODE: &str = "23";

impl BridgeError {
    pub fn new(message: impl Into<String>) -> Self {
        Self { message: message.into(), code: None, http_status: None, request_id: None, stderr: None, transient: false }
    }

    pub fn coded(code: impl Into<Cow<'static, str>>, message: impl Into<String>) -> Self {
        Self { code: Some(code.into()), ..Self::new(message) }
    }

    pub fn timeout() -> Self {
        Self { transient: true, ..Self::coded(TIMEOUT_CODE, "The operation was aborted due to timeout") }
    }

    /// A file that could not be used, worded as Node.js words it.
    pub fn file(error: &io::Error, action: &str, path: &Path) -> Self {
        let (code, reason) = match error.kind() {
            io::ErrorKind::NotFound => ("ENOENT", "no such file or directory"),
            io::ErrorKind::PermissionDenied => ("EACCES", "permission denied"),
            io::ErrorKind::IsADirectory => ("EISDIR", "illegal operation on a directory"),
            io::ErrorKind::StorageFull => ("ENOSPC", "no space left on device"),
            io::ErrorKind::ReadOnlyFilesystem => ("EROFS", "read-only file system"),
            _ => return Self::new(format!("{error}, {action} '{}'", path.display())),
        };
        Self::coded(code, format!("{code}: {reason}, {action} '{}'", path.display()))
    }

    pub fn is(&self, code: &str) -> bool {
        self.code.as_deref() == Some(code)
    }

    pub fn is_already_running(&self) -> bool {
        self.is(ALREADY_RUNNING)
    }

    /// The code as the log writes it.
    pub fn logged_code(&self) -> Option<Value> {
        self.code.as_deref().map(|code| if code == TIMEOUT_CODE { Value::from(23) } else { Value::from(code) })
    }
}

impl std::fmt::Display for BridgeError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(&self.message)
    }
}

impl std::error::Error for BridgeError {}
