//! Claude. The limits come in the response headers of a minimal API request, every five
//! minutes. Two optional requests add the Fable weekly window and the usage credits;
//! neither of them ever makes Claude count as failed.

use std::path::{Path, PathBuf};
use std::time::Duration;

use serde_json::{Map, Value, json};
use tokio::process::Command;

use super::{Context, body_failed, request_failed};
use crate::error::BridgeError;
use crate::http_client::Response;
use crate::storage::{blocking, read_text};
use crate::{js, process};

const MAX_USAGE_BYTES: usize = 256 * 1024;
const KEYCHAIN_SERVICE: &str = "Claude Code-credentials";
const KEYCHAIN_TIMEOUT: Duration = Duration::from_secs(5);
/// How long the last credit balance stands in for one that cannot be read. The line that
/// shows it does not say how old it is.
const CREDITS_KEPT_MS: i64 = 24 * 60 * 60_000;
/// The usage endpoint takes about one request per account every two minutes, so a failed
/// Fable request is repeated at the poll interval first and then at most this seldom.
const FABLE_RETRY_MAX_MS: i64 = 2 * 60_000;
/// Another client's cache this fresh replaces the bridge's own Fable request.
const SHARED_FRESH_MS: i64 = 5 * 60_000;

pub struct Settings {
    pub credentials_path: PathBuf,
    pub keychain: Option<PathBuf>,
    pub usage_cache_path: Option<PathBuf>,
    pub model: String,
    pub poll_ms: i64,
}

/// An optional part of a reading.
enum Optional {
    Read(Value),
    /// The provider answered and has none.
    Absent,
    /// Not answered, so an earlier value may stand in.
    Unavailable,
}

/// The Fable window in another client's cached response, and when that was written.
pub struct Shared {
    fetched_at: i64,
    fable: Option<Map<String, Value>>,
}

/// Claude's snapshot after a look at the shared cache.
pub enum Adopted {
    Unchanged(Map<String, Value>),
    Changed(Map<String, Value>),
}

impl Adopted {
    pub fn into_inner(self) -> Map<String, Value> {
        let (Self::Unchanged(claude) | Self::Changed(claude)) = self;
        claude
    }
}

/// Reads the access token. The credentials are parsed here, away from callers, because a
/// JSON error quotes its input; so none of its text goes into an error.
async fn access_token(settings: &Settings) -> Result<String, BridgeError> {
    let path = settings.credentials_path.clone();
    let file = blocking(move || read_text(&path)).await;
    let (text, source) = match (file, &settings.keychain) {
        (Ok(text), _) => (text, None),
        (Err(error), Some(keychain)) if error.kind() == std::io::ErrorKind::NotFound => {
            (read_keychain(keychain).await?, Some("the macOS Keychain"))
        }
        (Err(error), _) => return Err(BridgeError::file(&error, "open", &settings.credentials_path)),
    };
    let credentials: Value = serde_json::from_str(&text).map_err(|_| {
        BridgeError::new(match source {
            Some(source) => format!("Claude Code credentials in {source} are not valid JSON"),
            None => "Claude Code credentials are not valid JSON".to_owned(),
        })
    })?;
    match credentials["claudeAiOauth"]["accessToken"].as_str() {
        Some(token) if !token.is_empty() => Ok(token.to_owned()),
        _ => {
            let source = source.map_or_else(|| settings.credentials_path.display().to_string(), str::to_owned);
            Err(BridgeError::new(format!("Claude OAuth access token is missing from {source}")))
        }
    }
}

/// On macOS Claude Code keeps its login in the Keychain. The time limit covers a locked
/// Keychain, which would ask for a password.
async fn read_keychain(program: &Path) -> Result<String, BridgeError> {
    let mut command = Command::new(program);
    command.args(["find-generic-password", "-s", KEYCHAIN_SERVICE, "-w"]);
    command.stdin(std::process::Stdio::null()).stderr(std::process::Stdio::null()).kill_on_drop(true);
    process::hide_window(&mut command);
    match tokio::time::timeout(KEYCHAIN_TIMEOUT, command.output()).await {
        Ok(Ok(output)) if output.status.success() => Ok(String::from_utf8_lossy(&output.stdout).into_owned()),
        _ => Err(BridgeError::new("Claude Code credentials were not found in the macOS Keychain")),
    }
}

fn http_error_code(status: u16) -> &'static str {
    match status {
        401 | 403 => "claude_auth_failed",
        429 => "claude_rate_limited",
        500.. => "claude_service_unavailable",
        _ => "claude_request_failed",
    }
}

/// A full probe: the limits, and beside them the Fable window (unless a fresh cache
/// supplies it) and the credits of the organization that answered.
async fn probe(context: &Context, settings: &Settings, with_fable: bool) -> Result<(Map<String, Value>, Optional, Optional), BridgeError> {
    let token = access_token(settings).await?;
    let bearer = format!("Bearer {token}");
    let fable = async {
        if !with_fable {
            return Optional::Absent;
        }
        optional(context, "claude_fable_unavailable", fetch_fable(context, &bearer).await).await
    };
    let limits = async {
        let body = json!({ "model": settings.model, "max_tokens": 1, "messages": [{ "role": "user", "content": "." }] });
        let headers = [("authorization", bearer.as_str()), ("content-type", "application/json"), ("anthropic-version", "2023-06-01")];
        let response = context.client.post(&context.endpoints.claude_messages, &headers, body.to_string()).await;
        let response = response.map_err(|failure| request_failed(&failure))?;
        if !response.is_ok() {
            let code = http_error_code(response.status);
            return Err(BridgeError {
                http_status: Some(response.status),
                request_id: response.header("request-id").map(str::to_owned),
                transient: response.status >= 500,
                ..BridgeError::coded(code, format!("Claude API request failed ({code}, HTTP {})", response.status))
            });
        }
        let usage = normalize_headers(&response)?;
        let organization = response.header("anthropic-organization-id").filter(|id| is_organization_id(id)).map(str::to_owned);
        // The answer itself is not read.
        drop(response);
        let credits = match organization {
            None => Optional::Absent,
            Some(id) => optional(context, "claude_credits_unavailable", fetch_credits(context, &id, &bearer).await.map(Some)).await,
        };
        Ok((usage, credits))
    };
    let (limits, fable) = tokio::join!(limits, fable);
    limits.map(|(usage, credits)| (usage, fable, credits))
}

/// Dates an optional part, or logs why there is none.
async fn optional(context: &Context, event: &'static str, result: Result<Option<Map<String, Value>>, BridgeError>) -> Optional {
    match result {
        Ok(Some(mut part)) => {
            part.insert("fetchedAt".to_owned(), js::iso(context.clock.now_ms()).into());
            Optional::Read(Value::Object(part))
        }
        Ok(None) => Optional::Absent,
        Err(error) => {
            context.log.failure(event, Some("claude"), &error).await;
            Optional::Unavailable
        }
    }
}

/// Plans without a 5-hour limit leave out the whole `5h` group, so each window is
/// optional. Only an answer with neither counts as a failed probe.
fn normalize_headers(response: &Response) -> Result<Map<String, Value>, BridgeError> {
    let mut usage = Map::new();
    for (name, window) in [("fiveHour", "5h"), ("weekly", "7d")] {
        let header = |kind: &str| response.header(&format!("anthropic-ratelimit-unified-{window}-{kind}"));
        if let Some(share) = header("utilization").and_then(js::parse_float) {
            let resets_at = header("reset").and_then(js::parse_int).map(js::json_number);
            usage.insert(name.to_owned(), json!({ "usedPercent": js::percent(share * 100.0), "resetsAt": resets_at }));
        }
    }
    if usage.is_empty() {
        return Err(BridgeError::new("Claude response is missing the unified 5h and 7d utilization headers"));
    }
    Ok(usage)
}

/// The id goes into a URL, so it has to be a UUID and nothing else.
fn is_organization_id(id: &str) -> bool {
    id.len() == 36
        && id.bytes().enumerate().all(|(index, byte)| match index {
            8 | 13 | 18 | 23 => byte == b'-',
            _ => byte.is_ascii_hexdigit(),
        })
}

async fn get_json(context: &Context, url: &str, name: &str, bearer: &str) -> Result<Value, BridgeError> {
    let response = context.client.get(url, &[("authorization", bearer)]).await.map_err(|failure| request_failed(&failure))?;
    if !response.is_ok() {
        return Err(BridgeError {
            http_status: Some(response.status),
            ..BridgeError::coded(http_error_code(response.status), format!("Claude {name} request failed (HTTP {})", response.status))
        });
    }
    let text = response.text(MAX_USAGE_BYTES).await.map_err(|failure| body_failed(&failure, &format!("Claude {name} response")))?;
    serde_json::from_str(&text).map_err(|_| BridgeError::new(format!("Claude {name} response is not valid JSON")))
}

async fn fetch_fable(context: &Context, bearer: &str) -> Result<Option<Map<String, Value>>, BridgeError> {
    get_json(context, &context.endpoints.claude_usage, "usage", bearer).await.map(|body| normalize_fable(&body))
}

/// The weekly window of the Fable model in `limits[]`. The name is matched by its start,
/// so that "Fable 5.2" is found as well; of several the fullest counts.
fn normalize_fable(body: &Value) -> Option<Map<String, Value>> {
    let is_fable = |entry: &Value| {
        let name = entry["scope"]["model"]["display_name"].as_str().unwrap_or_default().trim();
        let (start, rest) = (name.get(..5).unwrap_or_default(), name.get(5..).unwrap_or_default());
        entry["kind"] == "weekly_scoped"
            && start.eq_ignore_ascii_case("fable")
            && !rest.starts_with(|next: char| next.is_ascii_alphanumeric() || next == '_')
    };
    let mut worst: Option<(f64, &Value)> = None;
    for entry in body["limits"].as_array()?.iter().filter(|entry| is_fable(entry)) {
        if let Some(percent) = js::to_finite(entry.get("percent"))
            && worst.is_none_or(|(most, _)| percent > most)
        {
            worst = Some((percent, entry));
        }
    }
    let (percent, entry) = worst?;
    let window = json!({ "usedPercent": js::percent(percent), "resetsAt": js::seconds_of(entry.get("resets_at")) });
    Some(Map::from_iter([("weekly".to_owned(), window)]))
}

async fn fetch_credits(context: &Context, organization: &str, bearer: &str) -> Result<Map<String, Value>, BridgeError> {
    let url = format!("{}/{organization}/prepaid/credits", context.endpoints.claude_organizations);
    normalize_credits(&get_json(context, &url, "credits", bearer).await?)
}

/// The balance of the credits bought for the plan, and when the first of it expires.
fn normalize_credits(body: &Value) -> Result<Map<String, Value>, BridgeError> {
    let credits = &body["balance"]["credits"];
    let whole = |name: &str| js::number(credits.get(name)).filter(|number| number.fract() == 0.0 && *number >= 0.0);
    let currency = body["currency"].as_str().filter(|currency| is_currency_code(currency));
    let (Some(minor), Some(exponent), Some(currency)) =
        (whole("amount_minor"), whole("exponent").filter(|exponent| *exponent <= 6.0), currency)
    else {
        return Err(BridgeError::new("Claude credits response has no readable balance"));
    };
    let mut reading = Map::new();
    reading.insert("balance".to_owned(), js::json_number(minor / 10f64.powf(exponent)));
    reading.insert("currency".to_owned(), currency.into());
    if let Some(expires_at) = js::seconds_of(body.get("next_expires_at")) {
        reading.insert("expiresAt".to_owned(), expires_at.into());
    }
    Ok(reading)
}

pub fn is_currency_code(text: &str) -> bool {
    text.len() == 3 && text.bytes().all(|byte| byte.is_ascii_uppercase())
}

/// Reads another client's cached usage response. The file's modification time stands for
/// the time of the request, so its writer replaces it only after a successful one.
pub async fn read_shared(path: Option<&Path>, now_ms: i64) -> Option<Shared> {
    let path = path?.to_owned();
    let (modified, text) = blocking(move || {
        let metadata = std::fs::metadata(&path).ok()?;
        if !metadata.is_file() || metadata.len() > MAX_USAGE_BYTES as u64 {
            return None;
        }
        Some((metadata.modified().ok()?, read_text(&path).ok()?))
    })
    .await?;
    let body: Value = serde_json::from_str(&text).ok()?;
    body["limits"].as_array()?;
    let modified = modified.duration_since(std::time::SystemTime::UNIX_EPOCH).ok()?.as_millis();
    // A time ahead of the clock must not keep the cache fresh for ever.
    let fetched_at = i64::try_from(modified).ok()?.min(now_ms);
    Some(Shared { fetched_at, fable: normalize_fable(&body) })
}

fn is_fresh(shared: Option<&Shared>, now_ms: i64) -> bool {
    shared.is_some_and(|shared| now_ms - shared.fetched_at < SHARED_FRESH_MS)
}

/// Takes the Fable window from the shared cache when that is newer than the bridge's
/// own. A fresh cache counts even when it has no Fable window, and sets the bridge's next
/// request to the moment the cache turns stale; a stale one only fills in for an older
/// window.
pub fn adopt_shared(mut claude: Map<String, Value>, shared: Option<&Shared>, now_ms: i64) -> Adopted {
    let Some(shared) = shared else { return Adopted::Unchanged(claude) };
    let own = js::property(&claude, "fable").and_then(|fable| js::date_of(fable.get("fetchedAt")));
    if own.is_some_and(|own| own >= shared.fetched_at) {
        return Adopted::Unchanged(claude);
    }
    let fetched_at = Value::from(js::iso(shared.fetched_at));
    let fable = shared.fable.clone().map(|mut fable| {
        fable.insert("fetchedAt".to_owned(), fetched_at.clone());
        Value::Object(fable)
    });
    if !is_fresh(Some(shared), now_ms) {
        return match fable {
            Some(fable) if js::property(&claude, "fable").is_some() => {
                claude.insert("fable".to_owned(), fable);
                Adopted::Changed(claude)
            }
            _ => Adopted::Unchanged(claude),
        };
    }
    claude.shift_remove("fable");
    if let Some(fable) = fable {
        claude.insert("fable".to_owned(), fable);
    }
    claude.insert("_fableAttemptAt".to_owned(), fetched_at);
    claude.insert("_fableRetryDelayMs".to_owned(), SHARED_FRESH_MS.into());
    Adopted::Changed(claude)
}

/// Whether a failed Fable request is to be repeated now, between two probes.
pub fn is_fable_retry_due(claude: &Map<String, Value>, now_ms: i64) -> bool {
    let Some(delay) = js::number(claude.get("_fableRetryDelayMs")).filter(|delay| *delay > 0.0) else { return false };
    if claude.get("status").is_none_or(|status| status != "ok") {
        return false;
    }
    // A second of slack, so that a poll just short of the delay does not wait for the next.
    #[allow(clippy::cast_precision_loss)]
    js::date_of(claude.get("_fableAttemptAt")).is_none_or(|attempted| (now_ms - attempted + 1_000) as f64 >= delay)
}

fn next_fable_delay(previous: Option<&Value>, poll_ms: i64) -> Value {
    #[allow(clippy::cast_precision_loss)]
    let (base, most) = (poll_ms.clamp(1_000, FABLE_RETRY_MAX_MS) as f64, FABLE_RETRY_MAX_MS as f64);
    let delay = js::number(previous).filter(|delay| *delay > 0.0);
    js::json_number(delay.map_or(base, |delay| (delay * 2.0).max(base).min(most)))
}

/// Adds the Fable window. When it could not be read the last one stays, with its own time
/// so that its age shows, and the next attempt is planned. That plan is private to the
/// bridge and is never published.
fn with_fable(
    mut usage: Map<String, Value>,
    fable: Optional,
    previous: &Map<String, Value>,
    context: &Context,
    poll_ms: i64,
) -> Map<String, Value> {
    match fable {
        Optional::Absent => {}
        Optional::Read(fable) => drop(usage.insert("fable".to_owned(), fable)),
        Optional::Unavailable => {
            usage.insert("_fableAttemptAt".to_owned(), js::iso(context.clock.now_ms()).into());
            usage.insert("_fableRetryDelayMs".to_owned(), next_fable_delay(previous.get("_fableRetryDelayMs"), poll_ms));
            let last = previous.get("fable").and_then(Value::as_object);
            if let Some(last) = last.filter(|last| js::property(last, "weekly").is_some()) {
                let mut last = last.clone();
                // A window from before it had its own time is as old as Claude's reading.
                if let Some(fetched_at) = js::property(&last, "fetchedAt").or_else(|| js::property(previous, "fetchedAt")).cloned() {
                    last.insert("fetchedAt".to_owned(), fetched_at);
                }
                usage.insert("fable".to_owned(), Value::Object(last));
            }
        }
    }
    usage
}

fn with_credits(mut usage: Map<String, Value>, credits: Optional, previous: &Map<String, Value>, now_ms: i64) -> Map<String, Value> {
    let credits = match credits {
        Optional::Absent => None,
        Optional::Read(credits) => Some(credits),
        Optional::Unavailable => previous
            .get("credits")
            .filter(|credits| js::date_of(credits.get("fetchedAt")).is_some_and(|fetched| now_ms - fetched < CREDITS_KEPT_MS))
            .cloned(),
    };
    if let Some(credits) = credits {
        usage.insert("credits".to_owned(), credits);
    }
    usage
}

/// A new reading of everything.
pub async fn read(
    context: &Context,
    settings: &Settings,
    previous: &Map<String, Value>,
    shared: Option<&Shared>,
) -> Result<Map<String, Value>, BridgeError> {
    let own_fable = !is_fresh(shared, context.clock.now_ms());
    let (usage, fable, credits) = probe(context, settings, own_fable).await?;
    let usage = with_credits(usage, credits, previous, context.clock.now_ms());
    let usage = with_fable(usage, fable, previous, context, settings.poll_ms);
    Ok(adopt_shared(usage, shared, context.clock.now_ms()).into_inner())
}

/// Between two probes: the last reading, with the Fable window brought up to date when a
/// retry is due or the shared cache has a newer one.
pub async fn carry_on(
    context: &Context,
    settings: &Settings,
    mut claude: Map<String, Value>,
    shared: Option<&Shared>,
) -> Map<String, Value> {
    let now_ms = context.clock.now_ms();
    if !is_fresh(shared, now_ms) && is_fable_retry_due(&claude, now_ms) {
        let previous = claude.clone();
        for name in ["fable", "_fableAttemptAt", "_fableRetryDelayMs"] {
            claude.shift_remove(name);
        }
        let result = match access_token(settings).await {
            Ok(token) => fetch_fable(context, &format!("Bearer {token}")).await,
            Err(error) => Err(error),
        };
        let fable = optional(context, "claude_fable_unavailable", result).await;
        claude = with_fable(claude, fable, &previous, context, settings.poll_ms);
    }
    adopt_shared(claude, shared, context.clock.now_ms()).into_inner()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_uuid_goes_into_the_credits_url() {
        assert!(is_organization_id("01234567-89ab-CDEF-0123-456789abcdef"));
        for id in [
            "",
            "01234567-89ab-cdef-0123-456789abcde",
            "01234567-89ab-cdef-0123-456789abcdeg",
            "../34567-89ab-cdef-0123-456789abcdef",
            "0123456789ab-cdef-0123-456789abcdef-",
        ] {
            assert!(!is_organization_id(id), "{id}");
        }
    }

    #[test]
    fn fable_is_retried_from_the_poll_interval_to_at_most_two_minutes() {
        let delays =
            [None, Some(30_000), Some(60_000), Some(120_000)].map(|delay| next_fable_delay(delay.map(Value::from).as_ref(), 30_000));
        assert_eq!(delays, [30_000, 60_000, 120_000, 120_000].map(Value::from));
        assert_eq!(next_fable_delay(None, 600_000), 120_000);
    }

    #[cfg(unix)]
    #[test]
    fn the_keychain_is_asked_when_there_is_no_file_and_its_failures_say_nothing() {
        use crate::storage::tests::Folder;
        use std::os::unix::fs::PermissionsExt;
        let folder = Folder::new("keychain");
        let keychain = folder.0.join("security");
        let read = |script: &str| {
            std::fs::write(&keychain, format!("#!/bin/sh\n{script}\n")).unwrap();
            std::fs::set_permissions(&keychain, std::fs::Permissions::from_mode(0o755)).unwrap();
            let settings = Settings {
                credentials_path: folder.0.join("credentials.json"),
                keychain: Some(keychain.clone()),
                usage_cache_path: None,
                model: String::new(),
                poll_ms: 30_000,
            };
            crate::block_on(access_token(&settings)).unwrap()
        };
        let login = r#"{"claudeAiOauth":{"accessToken":"from-the-keychain"}}"#;
        let script = format!(r#"[ "$*" = "find-generic-password -s Claude Code-credentials -w" ] && echo '{login}'"#);
        assert_eq!(read(&script).unwrap(), "from-the-keychain");
        let message = |script: &str| read(script).unwrap_err().message;
        assert_eq!(message("echo secret >&2; exit 44"), "Claude Code credentials were not found in the macOS Keychain");
        assert_eq!(message("echo secret-not-json"), "Claude Code credentials in the macOS Keychain are not valid JSON");
        assert_eq!(message("echo '{}'"), "Claude OAuth access token is missing from the macOS Keychain");
        // A file comes first.
        std::fs::write(folder.0.join("credentials.json"), r#"{"claudeAiOauth":{"accessToken":"from-the-file"}}"#).unwrap();
        assert_eq!(read("exit 1").unwrap(), "from-the-file");
    }
}
