//! Codex, through the `codex app-server` of the user's own CLI. Signing in stays within
//! that process; the bridge asks it for the limits over JSON lines on its stdin and
//! stdout.

use std::ffi::{OsStr, OsString};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use serde_json::{Map, Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::process::{Child, ChildStdin, ChildStdout, Command};
use tokio::time::{Instant, timeout, timeout_at};

use super::{FIVE_HOUR_MINUTES, WEEK_MINUTES};
use crate::cli::Environment;
use crate::error::{BridgeError, StderrSize};
use crate::{js, process};

const MAX_RECORD_BYTES: usize = 1024 * 1024;
/// How much of stderr is counted, in UTF-16 units.
const MAX_STDERR_UNITS: usize = 4_096;
/// A UTF-16 unit takes at most three bytes of UTF-8.
const STDERR_TAIL_BYTES: usize = (MAX_STDERR_UNITS + 1) * 3;
/// How long the last output of a program that has ended is waited for.
const LAST_OUTPUT: Duration = Duration::from_millis(100);
/// How long a program that has closed its output is given to end, so that the log can
/// say how it ended.
const EXIT_STATUS: Duration = Duration::from_secs(1);
const MAX_CREDITS: f64 = 1e12;

/// How to start the app-server.
#[derive(Clone, Debug, PartialEq)]
pub struct Launch {
    pub program: OsString,
    pub arguments: Vec<OsString>,
}

impl Launch {
    /// `CODEX_COMMAND` if it is set, else on Windows what npm installed, else `codex` on
    /// the PATH.
    pub fn resolve(environment: Environment, windows: bool, exists: &dyn Fn(&Path) -> bool) -> Self {
        let launch = |program: &OsStr, leading: &[&OsStr]| Self {
            program: program.to_owned(),
            arguments: leading.iter().copied().chain(["app-server", "--stdio"].map(OsStr::new)).map(OsStr::to_owned).collect(),
        };
        let variable = |name: &str| environment(name).filter(|value| !value.is_empty());
        let node = || find_node(environment, windows, exists);
        if let Some(configured) = variable("CODEX_COMMAND") {
            return match Path::new(&configured).extension().map(|extension| extension.to_string_lossy().to_lowercase()).as_deref() {
                Some("ps1") => launch(
                    "pwsh.exe".as_ref(),
                    &["-NoLogo", "-NoProfile", "-File"].map(OsStr::new).into_iter().chain([configured.as_os_str()]).collect::<Vec<_>>(),
                ),
                Some("js") => launch(&node(), &[&configured]),
                // A .cmd or .bat file is run through cmd.exe by the standard library,
                // which also quotes for it.
                _ => launch(&configured, &[]),
            };
        }
        if windows && let Some(app_data) = variable("APPDATA") {
            let modules = Path::new(&app_data).join("npm").join("node_modules");
            if let Some(native) = npm_executable(&modules).into_iter().find(|path| exists(path)) {
                return launch(native.as_os_str(), &[]);
            }
            let script = modules.join("@openai").join("codex").join("bin").join("codex.js");
            if exists(&script) {
                return launch(&node(), &[script.as_os_str()]);
            }
        }
        launch(if windows { "codex.exe" } else { "codex" }.as_ref(), &[])
    }
}

/// Where the npm package keeps the program that its `codex.js` would start through
/// Node.js. Starting it directly leaves Node.js out.
fn npm_executable(modules: &Path) -> Vec<PathBuf> {
    const TARGETS: [(&str, &str); 2] = [("codex-win32-x64", "x86_64-pc-windows-msvc"), ("codex-win32-arm64", "aarch64-pc-windows-msvc")];
    let scope = modules.join("@openai");
    let package = scope.join("codex");
    let mut candidates = Vec::new();
    for (name, target) in TARGETS {
        for root in [package.join("node_modules").join("@openai").join(name), scope.join(name), package.clone()] {
            let vendor = root.join("vendor").join(target);
            candidates.push(vendor.join("bin").join("codex.exe"));
            candidates.push(vendor.join("codex").join("codex.exe"));
        }
    }
    candidates
}

/// Node.js, for a Codex that is a script: an older npm package, or `CODEX_COMMAND`.
fn find_node(environment: Environment, windows: bool, exists: &dyn Fn(&Path) -> bool) -> OsString {
    if windows {
        let on_path = environment("PATH")
            .and_then(|path| std::env::split_paths(&path).map(|folder| folder.join("node.exe")).find(|node| exists(node)));
        let installed = ["ProgramW6432", "ProgramFiles"]
            .iter()
            .filter_map(|name| environment(name))
            .map(|folder| Path::new(&folder).join("nodejs").join("node.exe"));
        return on_path
            .or_else(|| installed.into_iter().find(|node| exists(node)))
            .map_or_else(|| "node.exe".into(), PathBuf::into_os_string);
    }
    "node".into()
}

/// The end of stderr, held only to be measured.
#[derive(Default)]
struct StderrTail {
    bytes: Vec<u8>,
    dropped: bool,
}

impl StderrTail {
    fn push(&mut self, chunk: &[u8]) {
        self.bytes.extend_from_slice(chunk);
        if let Some(excess) = self.bytes.len().checked_sub(STDERR_TAIL_BYTES).filter(|excess| *excess > 0) {
            self.bytes.drain(..excess);
            self.dropped = true;
        }
    }

    fn size(&self) -> Option<StderrSize> {
        let text = String::from_utf8_lossy(&self.bytes);
        let (mut units, mut bytes) = (0, 0);
        for character in text.chars().rev() {
            units += character.len_utf16();
            if units > MAX_STDERR_UNITS {
                break;
            }
            bytes += character.len_utf8();
        }
        (bytes > 0).then_some(StderrSize { bytes, truncated: self.dropped || units > MAX_STDERR_UNITS })
    }
}

/// The records on stdout: one JSON value per line, of bounded length.
struct Records {
    stdout: ChildStdout,
    buffer: Vec<u8>,
    /// How much of the buffer is known to hold no line break.
    searched: usize,
}

impl Records {
    /// The next record, or `None` at the end of the output. Safe to cancel.
    async fn next(&mut self) -> Result<Option<Value>, BridgeError> {
        loop {
            while let Some(length) = self.buffer[self.searched..].iter().position(|byte| *byte == b'\n') {
                let length = self.searched + length;
                self.searched = 0;
                if length > MAX_RECORD_BYTES {
                    break;
                }
                let record = serde_json::from_slice(&self.buffer[..length]);
                self.buffer.drain(..=length);
                // Lines that are not JSON are somebody's chatter.
                if let Ok(record) = record {
                    return Ok(Some(record));
                }
            }
            self.searched = self.buffer.len();
            if self.buffer.len() > MAX_RECORD_BYTES {
                self.buffer = Vec::new();
                self.searched = 0;
                return Err(BridgeError::coded("codex_jsonl_too_large", "Codex app-server emitted an oversized JSONL record"));
            }
            if self.stdout.read_buf(&mut self.buffer).await.unwrap_or(0) == 0 {
                return Ok(None);
            }
        }
    }
}

/// A running app-server. Requests go one at a time.
pub struct AppServer {
    child: Child,
    pid: u32,
    stdin: ChildStdin,
    records: Records,
    stderr: Arc<Mutex<StderrTail>>,
    timeout: Duration,
    next_id: u64,
}

impl AppServer {
    /// Starts the app-server. It is of use after [`AppServer::introduce`], and has to be
    /// ended with [`AppServer::close`] either way.
    pub fn start(launch: &Launch, timeout: Duration) -> Result<Self, BridgeError> {
        let mut command = Command::new(&launch.program);
        command.args(&launch.arguments).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped()).kill_on_drop(true);
        process::hide_window(&mut command);
        process::lead_group(&mut command);
        let mut child = command.spawn().map_err(|error| spawn_error(&launch.program, &error))?;
        let (Some(pid), Some(stdin), Some(stdout), Some(mut errors)) =
            (child.id(), child.stdin.take(), child.stdout.take(), child.stderr.take())
        else {
            return Err(BridgeError::new("Codex app-server has no standard streams"));
        };
        let stderr = Arc::<Mutex<StderrTail>>::default();
        let tail = stderr.clone();
        // Read all the time, because a full pipe would stop the app-server. It ends with
        // the pipe.
        tokio::spawn(async move {
            let mut chunk = vec![0; 1024];
            while let Ok(length @ 1..) = errors.read(&mut chunk).await {
                tail.lock().unwrap_or_else(PoisonError::into_inner).push(&chunk[..length]);
            }
        });
        let records = Records { stdout, buffer: Vec::new(), searched: 0 };
        Ok(Self { child, pid, stdin, records, stderr, timeout, next_id: 1 })
    }

    /// Says who is asking, which comes before any other request.
    pub async fn introduce(&mut self) -> Result<(), BridgeError> {
        let client = json!({ "name": "claude_usage_hwinfo_bridge", "title": "Claude Usage HWiNFO Bridge", "version": "1.0.0" });
        let greeting = async {
            self.request("initialize", Some(json!({ "clientInfo": client }))).await?;
            self.send(&json!({ "method": "initialized", "params": {} })).await
        };
        greeting.await.map_err(|error| self.with_diagnostics(error))
    }

    pub async fn read_rate_limits(&mut self) -> Result<Value, BridgeError> {
        let result = self.request("account/rateLimits/read", None).await;
        result.map_err(|error| self.with_diagnostics(error))
    }

    async fn send(&mut self, message: &Value) -> Result<(), BridgeError> {
        let line = format!("{message}\n");
        let sent = self.stdin.write_all(line.as_bytes()).await;
        if sent.is_err() {
            return Err(self.ended().await);
        }
        Ok(())
    }

    async fn request(&mut self, method: &str, params: Option<Value>) -> Result<Value, BridgeError> {
        let deadline = Instant::now() + self.timeout;
        let id = self.next_id;
        self.next_id += 1;
        let mut message = json!({ "id": id, "method": method });
        if let Some(params) = params {
            message["params"] = params;
        }
        let timed_out = || BridgeError::new(format!("{method} timed out after {}ms", self.timeout.as_millis()));
        let timed_out = timed_out();
        let answer = async {
            self.send(&message).await?;
            loop {
                let record = tokio::select! {
                    biased;
                    record = self.records.next() => record?,
                    // A program it started may hold stdout open after it has ended.
                    _ = self.child.wait() => timeout(LAST_OUTPUT, self.records.next()).await.unwrap_or(Ok(None))?,
                };
                let Some(mut record) = record else { return Err(self.ended().await) };
                // Notifications, and answers to requests given up on, are passed over.
                if js::number(record.get("id")) != Some(id as f64) {
                    continue;
                }
                let error = &record["error"];
                if !js::truthy(error) {
                    return Ok(record["result"].take());
                }
                let text = error["message"].as_str().filter(|text| !text.is_empty());
                return Err(BridgeError::new(text.map_or_else(|| error.to_string(), str::to_owned)));
            }
        };
        timeout_at(deadline, answer).await.unwrap_or(Err(timed_out))
    }

    /// The error for an app-server that has closed its output or is gone.
    async fn ended(&mut self) -> BridgeError {
        let (code, signal) = match timeout(EXIT_STATUS, self.child.wait()).await {
            Ok(Ok(status)) => (status.code(), signal_name(status)),
            _ => (None, None),
        };
        let code = code.map_or_else(|| "null".to_owned(), |code| code.to_string());
        BridgeError::new(format!("Codex app-server exited (code={code}, signal={})", signal.unwrap_or_else(|| "none".to_owned())))
    }

    /// Adds how much the app-server wrote to stderr, and nothing of what it wrote.
    fn with_diagnostics(&self, error: BridgeError) -> BridgeError {
        let stderr = self.stderr.lock().unwrap_or_else(PoisonError::into_inner).size();
        BridgeError { stderr, ..error }
    }

    /// Ends the app-server and what it started.
    pub async fn close(self) {
        let Self { mut child, pid, stdin, .. } = self;
        // The end of its input is the app-server's own sign to stop.
        drop(stdin);
        process::end(&mut child, pid).await;
    }
}

fn spawn_error(program: &OsStr, error: &std::io::Error) -> BridgeError {
    let program = program.to_string_lossy();
    match error.kind() {
        std::io::ErrorKind::NotFound => BridgeError::coded("ENOENT", format!("spawn {program} ENOENT")),
        std::io::ErrorKind::PermissionDenied => BridgeError::coded("EACCES", format!("spawn {program} EACCES")),
        _ => BridgeError::new(format!("spawn {program}: {error}")),
    }
}

#[cfg(unix)]
fn signal_name(status: std::process::ExitStatus) -> Option<String> {
    use std::os::unix::process::ExitStatusExt;
    Some(match status.signal()? {
        1 => "SIGHUP".to_owned(),
        2 => "SIGINT".to_owned(),
        6 => "SIGABRT".to_owned(),
        9 => "SIGKILL".to_owned(),
        11 => "SIGSEGV".to_owned(),
        15 => "SIGTERM".to_owned(),
        other => other.to_string(),
    })
}
#[cfg(not(unix))]
fn signal_name(_: std::process::ExitStatus) -> Option<String> {
    None
}

/// Codex's own bucket of an answer, as a reading. The others are only listed.
pub fn normalize(result: &Value) -> Result<Map<String, Value>, BridgeError> {
    let buckets = result.get("rateLimitsByLimitId").filter(|buckets| js::truthy(buckets));
    let own = buckets.and_then(|buckets| buckets.get("codex")).filter(|own| js::truthy(own)).or_else(|| result.get("rateLimits"));
    let own = own
        .filter(|own| js::truthy(own))
        .filter(|own| own.get("limitId").is_none_or(|id| !js::truthy(id) || id == "codex"))
        .ok_or_else(|| BridgeError::new("Codex rate-limit bucket is missing from app-server response"))?;

    // The windows are told apart by their length, not by their place.
    let windows = ["primary", "secondary"].map(|name| own.get(name).and_then(copy_window));
    #[allow(clippy::cast_precision_loss)]
    let lasting = |minutes: i64| {
        windows.iter().flatten().find(|window| js::number(window.get("windowDurationMins")) == Some(minutes as f64)).cloned()
    };
    let (five_hour, weekly) = (lasting(FIVE_HOUR_MINUTES), lasting(WEEK_MINUTES));
    if five_hour.is_none() && weekly.is_none() {
        return Err(BridgeError::new("Codex response has no recognized 5-hour or weekly window"));
    }

    let or_null = |value: Option<&Value>| value.filter(|value| js::truthy(value)).cloned().unwrap_or_default();
    let others: Vec<Value> = buckets
        .and_then(Value::as_object)
        .into_iter()
        .flatten()
        .filter(|(id, _)| *id != "codex")
        .map(|(id, bucket)| json!({ "limitId": id, "limitName": or_null(bucket.get("limitName")) }))
        .collect();
    let mut reading = Map::new();
    reading.insert("limitId".to_owned(), "codex".into());
    reading.insert("planType".to_owned(), or_null(own.get("planType")));
    reading.insert("fiveHour".to_owned(), five_hour.into());
    reading.insert("weekly".to_owned(), weekly.into());
    if let Some(balance) = own.get("credits").and_then(credit_balance) {
        reading.insert("credits".to_owned(), json!({ "balance": balance }));
    }
    reading.insert("additionalBuckets".to_owned(), others.into());
    Ok(reading)
}

fn copy_window(window: &Value) -> Option<Value> {
    let number = |name: &str| js::number(window.get(name)).map(js::json_number);
    Some(
        json!({ "usedPercent": number("usedPercent")?, "windowDurationMins": number("windowDurationMins"), "resetsAt": number("resetsAt") }),
    )
}

/// The balance is a decimal string. Unlimited credits have nothing to count.
fn credit_balance(credits: &Value) -> Option<Value> {
    if credits["unlimited"] == true {
        return None;
    }
    let text = credits["balance"].as_str().filter(|text| !text.trim().is_empty())?;
    js::parse_number(text).filter(|balance| (0.0..=MAX_CREDITS).contains(balance)).map(js::json_number)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn resolve(variables: &[(&str, &str)], windows: bool, present: &[PathBuf]) -> (String, Vec<String>) {
        let environment = |name: &str| variables.iter().find(|(key, _)| *key == name).map(|(_, value)| OsString::from(value));
        let launch = Launch::resolve(&environment, windows, &|path| present.iter().any(|known| known == path));
        (launch.program.into_string().unwrap(), launch.arguments.into_iter().map(|argument| argument.into_string().unwrap()).collect())
    }
    const SERVER: [&str; 2] = ["app-server", "--stdio"];

    #[test]
    fn codex_is_taken_from_the_path_unless_configured() {
        assert_eq!(resolve(&[], false, &[]), ("codex".into(), SERVER.map(String::from).to_vec()));
        assert_eq!(resolve(&[("CODEX_COMMAND", "")], true, &[]), ("codex.exe".into(), SERVER.map(String::from).to_vec()));
        assert_eq!(resolve(&[("CODEX_COMMAND", "/opt/codex")], false, &[]).0, "/opt/codex");
        assert_eq!(resolve(&[("CODEX_COMMAND", "C:/tools/codex.CMD")], true, &[]).0, "C:/tools/codex.CMD");
        let (program, arguments) = resolve(&[("CODEX_COMMAND", "C:/tools/codex.PS1")], true, &[]);
        assert_eq!(
            (program.as_str(), arguments.join(" ").as_str()),
            ("pwsh.exe", "-NoLogo -NoProfile -File C:/tools/codex.PS1 app-server --stdio")
        );
        let (program, arguments) = resolve(&[("CODEX_COMMAND", "/opt/codex.js")], false, &[]);
        assert_eq!((program.as_str(), arguments.join(" ").as_str()), ("node", "/opt/codex.js app-server --stdio"));
    }

    #[test]
    fn an_npm_installation_runs_without_node_where_it_can() {
        let modules = Path::new("roaming").join("npm").join("node_modules");
        let script = modules.join("@openai").join("codex").join("bin").join("codex.js");
        let node = Path::new("programs").join("nodejs").join("node.exe");
        let variables = [("APPDATA", "roaming"), ("ProgramFiles", "programs")];
        let package = modules.join("@openai").join("codex").join("node_modules").join("@openai").join("codex-win32-x64");
        let native = package.join("vendor").join("x86_64-pc-windows-msvc").join("bin").join("codex.exe");

        let found = resolve(&variables, true, &[script.clone(), native.clone(), node.clone()]);
        assert_eq!(found, (native.to_str().unwrap().into(), SERVER.map(String::from).to_vec()));
        let found = resolve(&variables, true, &[script.clone(), node.clone()]);
        assert_eq!((found.0.as_str(), found.1[0].as_str()), (node.to_str().unwrap(), script.to_str().unwrap()));
        // No Node.js either: the name is left for the system to find.
        assert_eq!(resolve(&variables, true, &[script]).0, "node.exe");
        assert_eq!(resolve(&variables, true, &[]).0, "codex.exe");
    }

    #[test]
    fn stderr_is_measured_and_never_shown() {
        let mut tail = StderrTail::default();
        assert_eq!(tail.size(), None);
        tail.push("é token".as_bytes());
        assert_eq!(tail.size(), Some(StderrSize { bytes: 8, truncated: false }));
        for _ in 0..100 {
            tail.push(&[b'x'; 1000]);
        }
        assert_eq!(tail.size(), Some(StderrSize { bytes: 4_096, truncated: true }));
        assert!(tail.bytes.len() <= STDERR_TAIL_BYTES);
    }
}
