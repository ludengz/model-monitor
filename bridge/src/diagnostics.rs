//! The diagnostic log: bounded, redacted, and quiet about a failure that repeats.

use std::collections::HashMap;
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::{Arc, LazyLock, Mutex, PoisonError};

use regex_lite::{Captures, Regex};
use serde_json::{Map, Value};

use crate::clock::Clock;
use crate::error::BridgeError;
use crate::js;
use crate::storage::blocking;

const MAX_LOG_BYTES: u64 = 256 * 1024;
const MAX_MESSAGE: usize = 500;
/// An identical failure is written at most this often.
const REPEAT_INTERVAL_MS: i64 = 60 * 60_000;

pub fn home() -> Option<PathBuf> {
    std::env::home_dir().filter(|path| !path.as_os_str().is_empty())
}

/// A message on one line, of bounded length, without the home folder's path.
fn shorten(message: &str, home: Option<&Path>) -> String {
    let mut text = if message.is_empty() { "Unknown error".to_owned() } else { message.to_owned() };
    if let Some(home) = home.and_then(Path::to_str).filter(|home| !home.is_empty()) {
        text = text.replace(home, "%USERPROFILE%").replace(&home.replace('\\', "/"), "%USERPROFILE%");
    }
    let mut line = String::with_capacity(text.len());
    let mut broken = false;
    for character in text.chars() {
        let breaks = matches!(character, '\r' | '\n');
        if !breaks {
            line.push(character);
        } else if !broken {
            line.push(' ');
        }
        broken = breaks;
    }
    js::prefix(&line, MAX_MESSAGE).to_owned()
}

struct Patterns {
    authorization: Regex,
    bearer: Regex,
    named_secret: Regex,
    token_prefix: Regex,
    web_token: Regex,
    quoted_path: Regex,
    path_start: Regex,
    path_end: Regex,
}

static PATTERNS: LazyLock<Patterns> = LazyLock::new(|| {
    let regex = |pattern: &str| Regex::new(pattern).expect("a fixed pattern");
    Patterns {
        authorization: regex(r"(?i)(authorization\s*[:=]?\s*bearer\s+)[^\s,;]+"),
        bearer: regex(r"(?i)\bbearer\s+[^\s,;]+"),
        named_secret: regex(
            r#"(?i)(["']?(?:access[_-]?token|refresh[_-]?token|id[_-]?token|api[_-]?key|password|secret|token)["']?\s*[:=]\s*)["']?[^"',;\s}\]]+["']?"#,
        ),
        token_prefix: regex(r"(?:AKIA|ghp_|github_pat_|sk-ant-|sk-proj-|xox[baprs]-)[A-Za-z0-9_-]{8,}"),
        web_token: regex(r"\beyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\b"),
        quoted_path: regex(r#""(?:[A-Za-z]:[\\/]|\\\\)[^"'`\r\n]+"|'(?:[A-Za-z]:[\\/]|\\\\)[^"'`\r\n]+'"#),
        path_start: regex(r"(?i)\b[a-z]:[\\/]|\\\\"),
        path_end: regex(r#"(?i)[,;"'`\r\n\x{2028}\x{2029}]|\s+(?:and|at|because|from|in|on|to|while|with)\b"#),
    }
});

/// A message for the log or stderr: known kinds of secrets and absolute Windows paths
/// are replaced.
pub fn redact(message: &str, home: Option<&Path>) -> String {
    let text = shorten(message, home);
    let text = PATTERNS.authorization.replace_all(&text, "${1}[REDACTED]");
    let text = PATTERNS.bearer.replace_all(&text, "Bearer [REDACTED]");
    let text = PATTERNS.named_secret.replace_all(&text, |found: &Captures| format!("{}\"[REDACTED]\"", &found[1]));
    let text = PATTERNS.token_prefix.replace_all(&text, "[REDACTED]");
    let text = PATTERNS.web_token.replace_all(&text, "[REDACTED]");
    let text = PATTERNS.quoted_path.replace_all(&text, "%REDACTED_PATH%");
    js::prefix(&redact_paths(&text), MAX_MESSAGE).to_owned()
}

/// A path may hold spaces, so it runs on until punctuation or a word that carries a
/// sentence on.
fn redact_paths(text: &str) -> String {
    let mut result = String::with_capacity(text.len());
    let mut from = 0;
    while let Some(start) = PATTERNS.path_start.find_at(text, from) {
        let end = PATTERNS.path_end.find_at(text, start.end()).map_or(text.len(), |end| end.start());
        if end == start.end() {
            // Nothing after the drive or the slashes. The next one may start inside them.
            let next = start.start() + 1;
            result.push_str(&text[from..next]);
            from = next;
            continue;
        }
        result.push_str(&text[from..start.start()]);
        result.push_str("%REDACTED_PATH%");
        from = end;
    }
    result.push_str(&text[from..]);
    result
}

/// The last failure written for one event and provider.
struct Repeat {
    signature: (Option<Value>, Option<u16>, String),
    logged_at: i64,
    skipped: u64,
}

struct Inner {
    path: PathBuf,
    max_bytes: u64,
    home: Option<PathBuf>,
    clock: Clock,
    /// Events and providers are fixed sets, so this stays small.
    repeats: Mutex<HashMap<(&'static str, Option<&'static str>), Repeat>>,
}

#[derive(Clone)]
pub struct Log(Arc<Inner>);

impl Log {
    pub fn new(path: PathBuf, clock: Clock) -> Self {
        Self::bounded(path, clock, MAX_LOG_BYTES)
    }

    fn bounded(path: PathBuf, clock: Clock, max_bytes: u64) -> Self {
        Self(Arc::new(Inner { path, max_bytes, home: home(), clock, repeats: Mutex::default() }))
    }

    /// Writes a failure, unless it is the one written last for this event and provider
    /// less than an hour ago. The next line then says how many were left out.
    pub async fn failure(&self, event: &'static str, provider: Option<&'static str>, error: &BridgeError) {
        let (log, error) = (self.clone(), error.clone());
        blocking(move || log.write_failure(event, provider, &error)).await;
    }

    /// A provider that answers again ends its run of failures: what was left out since
    /// the last line is written, and its next failure is written afresh.
    pub async fn recovered(&self, provider: &'static str) {
        let log = self.clone();
        // Nothing to write is the usual case, on every poll.
        if log.repeats().contains_key(&("provider_refresh_failed", Some(provider))) {
            blocking(move || log.write_recovery(provider)).await;
        }
    }

    fn repeats(&self) -> std::sync::MutexGuard<'_, HashMap<(&'static str, Option<&'static str>), Repeat>> {
        self.0.repeats.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn write_failure(&self, event: &'static str, provider: Option<&'static str>, error: &BridgeError) {
        let now = self.0.clock.now_ms();
        let signature = (error.logged_code(), error.http_status, redact(&error.message, self.0.home.as_deref()));
        let mut repeats = self.repeats();
        let mut skipped = 0;
        if let Some(last) = repeats.get_mut(&(event, provider)) {
            if last.signature == signature && now - last.logged_at < REPEAT_INTERVAL_MS {
                last.skipped += 1;
                return;
            }
            skipped = last.skipped;
        }
        // A line that could not be written is not remembered, so the next one is tried.
        if self.write(event, provider, error, skipped, now).is_ok() {
            repeats.insert((event, provider), Repeat { signature, logged_at: now, skipped: 0 });
        }
    }

    fn write_recovery(&self, provider: &'static str) {
        let Some(last) = self.repeats().remove(&("provider_refresh_failed", Some(provider))) else { return };
        if last.skipped > 0 {
            let now = self.0.clock.now_ms();
            let _ = self.write("provider_recovered", Some(provider), &BridgeError::new("Provider answered again"), last.skipped, now);
        }
    }

    fn write(&self, event: &str, provider: Option<&str>, error: &BridgeError, repeated: u64, now: i64) -> std::io::Result<()> {
        let home = self.0.home.as_deref();
        let mut record = Map::new();
        let mut field = |name: &str, value: Option<Value>| {
            if let Some(value) = value {
                record.insert(name.to_owned(), value);
            }
        };
        field("timestamp", Some(js::iso(now).into()));
        field("event", Some(event.into()));
        field("provider", provider.map(Value::from));
        field("repeated", (repeated > 0).then(|| repeated.into()));
        field("errorCode", error.logged_code());
        field("httpStatus", error.http_status.map(Value::from));
        field("requestId", error.request_id.as_deref().map(|id| redact(id, home).into()));
        field("codexStderrBytes", error.stderr.map(|size| size.bytes.into()));
        field("codexStderrTruncated", error.stderr.map(|size| size.truncated.into()));
        field("message", Some(redact(&error.message, home).into()));
        self.append(format!("{}\n", Value::Object(record)).as_bytes())
    }

    /// Appends a line. A full log becomes the one backup, `bridge.log.1`.
    fn append(&self, line: &[u8]) -> std::io::Result<()> {
        let path = &self.0.path;
        let length = line.len() as u64;
        if length > self.0.max_bytes {
            return Err(std::io::ErrorKind::FileTooLarge.into());
        }
        if let Some(folder) = path.parent() {
            fs::create_dir_all(folder)?;
        }
        if fs::metadata(path).is_ok_and(|log| log.len() + length > self.0.max_bytes) {
            let mut backup = path.as_os_str().to_owned();
            backup.push(".1");
            fs::rename(path, backup)?;
        }
        fs::OpenOptions::new().create(true).append(true).open(path)?.write_all(line)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::storage::tests::Folder;
    use std::sync::atomic::{AtomicI64, Ordering};

    fn records(path: &Path) -> Vec<Value> {
        fs::read_to_string(path).unwrap_or_default().lines().map(|line| serde_json::from_str(line).unwrap()).collect()
    }

    #[test]
    fn secrets_and_paths_are_redacted() {
        let message = concat!(
            r#"Authorization: Bearer secret-token-123456 {"accessToken":"oauth-secret","refresh_token":"refresh-secret","#,
            r#""id_token":"id-secret","api_key":"api-secret"} url=https://example.test/?access_token=query-secret "#,
            r"at D:\Program Files\Claude\credentials.json and \\server\private share\credentials.json and ",
            r"C:\Users\test\.claude\credentials.json"
        );
        let redacted = redact(message, Some(Path::new(concat!(r"C:\Users", r"\test"))));
        for secret in [
            "secret-token",
            "oauth-secret",
            "refresh-secret",
            "id-secret",
            "api-secret",
            "query-secret",
            "Program Files",
            "private share",
            r"Users\test",
        ] {
            assert!(!redacted.contains(secret), "{secret} in {redacted}");
        }
        assert!(redacted.contains("REDACTED"));
    }

    #[test]
    fn the_home_folder_is_named_not_shown() {
        let home = Some(Path::new("/Users/example"));
        assert_eq!(redact("open '/Users/example/.claude/x'\r\n\nagain", home), "open '%USERPROFILE%/.claude/x' again");
        assert_eq!(redact("", home), "Unknown error");
        assert_eq!(redact(&"x".repeat(900), None).len(), 500);
    }

    #[test]
    fn the_log_is_bounded_with_one_backup() {
        let folder = Folder::new("log-bounds");
        let path = folder.0.join("bridge.log");
        let now = Arc::new(AtomicI64::new(0));
        let log = Log::bounded(path.clone(), Clock::Held(now.clone()), 512);
        for index in 0..12 {
            now.store(index * 1000, Ordering::Relaxed);
            log.write_failure("provider_refresh_failed", Some("claude"), &BridgeError::new(format!("failure {index}")));
        }
        assert_eq!(folder.names(), ["bridge.log", "bridge.log.1"]);
        for name in folder.names() {
            let file = folder.0.join(name);
            assert!(fs::metadata(&file).unwrap().len() <= 512);
            assert!(!records(&file).is_empty());
        }
    }

    #[test]
    fn a_failure_that_repeats_is_written_once_an_hour_with_a_count() {
        let folder = Folder::new("log-repeats");
        let path = folder.0.join("bridge.log");
        let now = Arc::new(AtomicI64::new(0));
        let log = Log::new(path.clone(), Clock::Held(now.clone()));
        let fail = |minute: i64, provider, message: &str| {
            now.store(minute * 60_000, Ordering::Relaxed);
            log.write_failure("provider_refresh_failed", Some(provider), &BridgeError::new(message));
        };
        (0..30).for_each(|minute| fail(minute, "kimi", "down"));
        assert_eq!(records(&path).len(), 1);
        fail(30, "claude", "offline");
        fail(31, "kimi", "rejected");
        fail(60, "kimi", "rejected");
        fail(91, "kimi", "rejected");
        log.write_recovery("kimi");
        fail(92, "kimi", "rejected");
        fail(93, "kimi", "rejected");
        log.write_recovery("kimi");
        log.write_recovery("codex");
        let seen: Vec<_> = records(&path)
            .iter()
            .map(|line| {
                (line["event"].as_str().unwrap().to_owned(), line["provider"].as_str().unwrap().to_owned(), line["repeated"].as_u64())
            })
            .collect();
        let failed = |provider: &str, repeated| ("provider_refresh_failed".to_owned(), provider.to_owned(), repeated);
        assert_eq!(
            seen,
            [
                failed("kimi", None),
                failed("claude", None),
                failed("kimi", Some(29)),
                failed("kimi", Some(1)),
                failed("kimi", None),
                ("provider_recovered".to_owned(), "kimi".to_owned(), Some(1)),
            ]
        );
    }
}
