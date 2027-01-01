//! Command line and environment.

use std::ffi::{OsStr, OsString};
use std::path::{Component, Path, PathBuf};
use std::time::Duration;

use crate::error::BridgeError;
use crate::js;

pub const DEFAULT_PORT: u16 = 17_777;
const DEFAULT_POLL_MS: i64 = 30_000;
const DEFAULT_CLAUDE_POLL_MS: i64 = 5 * 60_000;
const DEFAULT_ANTIGRAVITY_POLL_MS: i64 = 5 * 60_000;
const DEFAULT_REQUEST_TIMEOUT_MS: i64 = 15_000;
const DEFAULT_CLAUDE_MODEL: &str = "claude-haiku-4-5-20251001";

/// Looks up an environment variable. Tests pass their own.
pub type Environment<'a> = &'a dyn Fn(&str) -> Option<OsString>;

pub fn process_environment(name: &str) -> Option<OsString> {
    std::env::var_os(name)
}

#[derive(Clone, Debug, PartialEq)]
pub struct Options {
    /// Take one reading, print it and stop.
    pub once: bool,
    pub output_path: PathBuf,
    pub log_path: PathBuf,
    pub poll_ms: i64,
    pub claude_poll_ms: i64,
    pub antigravity_poll_ms: i64,
    pub antigravity_enabled: bool,
    pub request_timeout: Duration,
    pub claude_credentials_path: PathBuf,
    /// Another client's cache of the Claude usage response; `None` when turned off.
    pub claude_usage_cache_path: Option<PathBuf>,
    pub kimi_credentials_path: PathBuf,
    pub claude_model: String,
    /// The port on 127.0.0.1. The address itself cannot be changed.
    pub port: u16,
    /// Stop when stdin closes: the app that started the bridge holds its other end.
    pub exit_with_parent: bool,
}

impl Options {
    pub fn parse(arguments: impl IntoIterator<Item = OsString>, environment: Environment) -> Result<Self, BridgeError> {
        // An empty variable counts as unset.
        let variable = |name: &str| environment(name).filter(|value| !value.is_empty());
        let path = |name: &str| variable(name).map(PathBuf::from);
        let home = std::env::home_dir().unwrap_or_default();
        let app_dir = app_dir(path("LOCALAPPDATA"), cfg!(target_os = "macos"), &home);
        let in_home = |parts: &[&str]| parts.iter().fold(home.clone(), |path, part| path.join(part));

        let mut options = Self {
            once: false,
            output_path: app_dir.join("usage.json"),
            log_path: app_dir.join("bridge.log"),
            poll_ms: DEFAULT_POLL_MS,
            claude_poll_ms: DEFAULT_CLAUDE_POLL_MS,
            antigravity_poll_ms: variable("ANTIGRAVITY_POLL_MS")
                .and_then(|value| milliseconds(&value))
                .unwrap_or(DEFAULT_ANTIGRAVITY_POLL_MS),
            antigravity_enabled: variable("ANTIGRAVITY_ENABLED").is_none_or(|value| value != "0"),
            request_timeout: Duration::ZERO,
            claude_credentials_path: path("CLAUDE_CREDENTIALS_PATH").unwrap_or_else(|| in_home(&[".claude", ".credentials.json"])),
            claude_usage_cache_path: match path("CLAUDE_USAGE_CACHE_PATH") {
                Some(path) if path.as_os_str() == "0" => None,
                Some(path) => Some(path),
                None => Some(in_home(&[".claude", ".statusline-usage-cache.json"])),
            },
            kimi_credentials_path: path("KIMI_CREDENTIALS_PATH")
                .unwrap_or_else(|| in_home(&[".kimi-code", "credentials", "kimi-code.json"])),
            claude_model: variable("CLAUDE_MODEL")
                .map_or_else(|| DEFAULT_CLAUDE_MODEL.to_owned(), |value| value.to_string_lossy().into_owned()),
            port: DEFAULT_PORT,
            exit_with_parent: false,
        };
        let mut request_timeout_ms = DEFAULT_REQUEST_TIMEOUT_MS;

        let mut arguments = arguments.into_iter();
        while let Some(argument) = arguments.next() {
            let name = argument.to_string_lossy().into_owned();
            let mut value = || arguments.next().ok_or_else(|| BridgeError::new(format!("{name} needs a value")));
            // A number that cannot be read fails the range check below.
            let mut number = || value().map(|value| milliseconds(&value).unwrap_or(-1));
            match name.as_str() {
                "--once" => options.once = true,
                "--output" => options.output_path = absolute(&value()?),
                "--log" => options.log_path = absolute(&value()?),
                "--poll-ms" => options.poll_ms = number()?,
                "--claude-poll-ms" => options.claude_poll_ms = number()?,
                "--antigravity-poll-ms" => options.antigravity_poll_ms = number()?,
                "--no-antigravity" => options.antigravity_enabled = false,
                "--credentials" => options.claude_credentials_path = absolute(&value()?),
                "--claude-usage-cache" => options.claude_usage_cache_path = Some(absolute(&value()?)),
                "--kimi-credentials" => options.kimi_credentials_path = absolute(&value()?),
                "--request-timeout-ms" => request_timeout_ms = number()?,
                "--port" => {
                    options.port = value()?
                        .to_str()
                        .and_then(|text| text.parse().ok())
                        .filter(|port| *port != 0)
                        .ok_or_else(|| BridgeError::new("--port must be between 1 and 65535"))?;
                }
                "--exit-with-parent" => options.exit_with_parent = true,
                _ => return Err(BridgeError::new(format!("Unknown argument: {name}"))),
            }
        }

        let check = |valid: bool, rule: &str| if valid { Ok(()) } else { Err(BridgeError::new(rule)) };
        check(options.poll_ms >= 5_000, "--poll-ms must be at least 5000")?;
        check(options.claude_poll_ms >= options.poll_ms, "--claude-poll-ms must be at least --poll-ms")?;
        check(options.antigravity_poll_ms >= options.poll_ms, "--antigravity-poll-ms must be at least --poll-ms")?;
        check(request_timeout_ms >= 1_000, "--request-timeout-ms must be at least 1000")?;
        options.request_timeout = Duration::from_millis(request_timeout_ms.unsigned_abs());
        Ok(options)
    }
}

/// Where the snapshot and the log live. The Windows folder keeps the name from before
/// the project had its own, so that an installation upgrades in place.
fn app_dir(local_app_data: Option<PathBuf>, macos: bool, home: &Path) -> PathBuf {
    match local_app_data {
        None if macos => home.join("Library").join("Application Support").join("ModelMonitor"),
        local => local.unwrap_or_else(|| home.join("AppData").join("Local")).join("ClaudeUsageHwinfoBridge"),
    }
}

/// Whole milliseconds at the start of the text, as `Number.parseInt` reads them.
fn milliseconds(value: &OsStr) -> Option<i64> {
    let number = js::parse_int(&value.to_string_lossy())?;
    #[allow(clippy::cast_possible_truncation)]
    (number.abs() < 9e15).then_some(number as i64)
}

/// `path.resolve`: absolute, with `.` and `..` taken out by name.
fn absolute(value: &OsStr) -> PathBuf {
    let mut resolved = std::env::current_dir().unwrap_or_default();
    for component in Path::new(value).components() {
        match component {
            Component::CurDir => {}
            Component::ParentDir => {
                resolved.pop();
            }
            _ => resolved.push(component),
        }
    }
    resolved
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parse_with(arguments: &[&str], variables: &[(&str, &str)]) -> Result<Options, BridgeError> {
        Options::parse(arguments.iter().map(OsString::from), &|name| {
            variables.iter().find(|(key, _)| *key == name).map(|(_, value)| OsString::from(value))
        })
    }
    fn parse(arguments: &[&str]) -> Result<Options, BridgeError> {
        parse_with(arguments, &[])
    }

    #[test]
    fn defaults() {
        let options = parse(&[]).unwrap();
        assert_eq!((options.poll_ms, options.claude_poll_ms, options.antigravity_poll_ms), (30_000, 300_000, 300_000));
        assert_eq!(options.request_timeout, Duration::from_secs(15));
        assert_eq!(options.port, 17_777);
        assert_eq!(options.claude_model, "claude-haiku-4-5-20251001");
        assert!(options.antigravity_enabled && !options.once && !options.exit_with_parent);
        assert!(options.claude_credentials_path.ends_with(".claude/.credentials.json"));
        assert!(options.kimi_credentials_path.ends_with(".kimi-code/credentials/kimi-code.json"));
        assert!(options.claude_usage_cache_path.unwrap().ends_with(".claude/.statusline-usage-cache.json"));
    }

    #[test]
    fn every_argument_is_read() {
        let options = parse(&[
            "--once",
            "--output",
            "/a/b/../usage.json",
            "--log",
            "/a/./bridge.log",
            "--poll-ms",
            "5000ms",
            "--claude-poll-ms",
            "6000",
            "--antigravity-poll-ms",
            "7000",
            "--no-antigravity",
            "--credentials",
            "/c",
            "--claude-usage-cache",
            "/d",
            "--kimi-credentials",
            "/e",
            "--request-timeout-ms",
            "1000",
            "--port",
            "18000",
            "--exit-with-parent",
        ])
        .unwrap();
        assert!(options.once && options.exit_with_parent && !options.antigravity_enabled);
        assert!(options.output_path.ends_with("a/usage.json") && options.log_path.ends_with("a/bridge.log"));
        assert_eq!((options.poll_ms, options.claude_poll_ms, options.antigravity_poll_ms, options.port), (5_000, 6_000, 7_000, 18_000));
        assert!(parse(&["--output", "data/usage.json"]).unwrap().output_path.is_absolute());
    }

    #[test]
    fn values_out_of_range_are_refused() {
        for (arguments, message) in [
            (vec!["--poll-ms", "4999"], "--poll-ms must be at least 5000"),
            (vec!["--poll-ms", "often"], "--poll-ms must be at least 5000"),
            (vec!["--claude-poll-ms", "29999"], "--claude-poll-ms must be at least --poll-ms"),
            (vec!["--antigravity-poll-ms", "1"], "--antigravity-poll-ms must be at least --poll-ms"),
            (vec!["--request-timeout-ms", "999"], "--request-timeout-ms must be at least 1000"),
            (vec!["--port", "0"], "--port must be between 1 and 65535"),
            (vec!["--port", "70000"], "--port must be between 1 and 65535"),
            (vec!["--output"], "--output needs a value"),
            (vec!["--host", "0.0.0.0"], "Unknown argument: --host"),
        ] {
            assert_eq!(parse(&arguments).unwrap_err().message, message);
        }
    }

    #[test]
    fn environment_settings() {
        let options = parse_with(
            &[],
            &[
                ("CLAUDE_CREDENTIALS_PATH", "/claude"),
                ("CLAUDE_USAGE_CACHE_PATH", "0"),
                ("KIMI_CREDENTIALS_PATH", "/kimi"),
                ("CLAUDE_MODEL", "other"),
                ("ANTIGRAVITY_ENABLED", "0"),
                ("ANTIGRAVITY_POLL_MS", "60000"),
                ("LOCALAPPDATA", "/local"),
            ],
        )
        .unwrap();
        assert_eq!(options.claude_credentials_path, Path::new("/claude"));
        assert_eq!(options.claude_usage_cache_path, None);
        assert_eq!(options.kimi_credentials_path, Path::new("/kimi"));
        assert_eq!(options.claude_model, "other");
        assert!(!options.antigravity_enabled);
        assert_eq!(options.antigravity_poll_ms, 60_000);
        assert!(options.output_path.ends_with("local/ClaudeUsageHwinfoBridge/usage.json"));
        // Empty is unset, and an interval that is no number is the default.
        let options = parse_with(&[], &[("CLAUDE_MODEL", ""), ("ANTIGRAVITY_POLL_MS", "x"), ("ANTIGRAVITY_ENABLED", "")]).unwrap();
        assert_eq!(options, parse(&[]).unwrap());
    }

    #[test]
    fn the_data_folder_of_each_system() {
        let home = Path::new("home");
        assert_eq!(app_dir(None, true, home), Path::new("home/Library/Application Support/ModelMonitor"));
        assert_eq!(app_dir(None, false, home), Path::new("home/AppData/Local/ClaudeUsageHwinfoBridge"));
        assert_eq!(app_dir(Some("local".into()), true, home), Path::new("local/ClaudeUsageHwinfoBridge"));
    }
}
