//! The two forms of a snapshot. The private one, on disk, is what the next poll carries
//! on from: open JSON, so that what an older or newer bridge put there survives. The
//! public one is a set of types, and a field that is not in them cannot be served.

use serde::Serialize;
use serde_json::{Map, Number, Value};

use crate::js;
use crate::providers::claude::is_currency_code;

pub const SCHEMA_VERSION: i64 = 1;
pub const PROVIDERS: [&str; 4] = ["claude", "codex", "kimi", "antigravity"];
const MAX_CREDITS: f64 = 1e12;

type Object = Map<String, Value>;

pub fn is_current(snapshot: &Object) -> bool {
    #[allow(clippy::cast_precision_loss)]
    let version = SCHEMA_VERSION as f64;
    js::number(snapshot.get("schemaVersion")) == Some(version)
}

/// The fields of a provider in a private snapshot; none when it is missing or no object.
pub fn provider(snapshot: Option<&Object>, name: &str) -> Object {
    snapshot.and_then(|snapshot| snapshot.get(name)).and_then(Value::as_object).cloned().unwrap_or_default()
}

/// How a provider's turn in one poll went.
#[derive(Debug)]
pub enum Outcome {
    /// It answered.
    Read(Object),
    /// It was not asked; its last snapshot goes on as it is.
    Kept(Object),
    /// It is not in use here, and is left out.
    Skipped,
    Failed,
    /// It did not answer, and is asked again after the delay. A reading that was healthy
    /// stays so for now.
    Retrying {
        healthy: bool,
        delay_ms: i64,
    },
}

fn succeeded(mut reading: Object, now: &str) -> Object {
    reading.insert("status".to_owned(), "ok".into());
    reading.insert("fetchedAt".to_owned(), now.into());
    reading
}

/// A provider's last values, marked as failed.
fn failed(previous: Option<&Object>, name: &str, now: &str, error: &str, retry: Option<(bool, i64)>) -> Object {
    let mut provider = provider(previous, name);
    if js::property(&provider, "fetchedAt").is_none()
        && let Some(fetched_at) = previous.and_then(|previous| js::property(previous, "fetchedAt"))
    {
        provider.insert("fetchedAt".to_owned(), fetched_at.clone());
    }
    let healthy = retry.is_some_and(|(healthy, _)| healthy);
    provider.insert("status".to_owned(), if healthy { "ok" } else { "error" }.into());
    provider.insert("lastAttemptAt".to_owned(), now.into());
    if healthy {
        provider.shift_remove("error");
    } else {
        provider.insert("error".to_owned(), error.into());
    }
    match retry {
        Some((_, delay_ms)) => drop(provider.insert("_retryDelayMs".to_owned(), delay_ms.into())),
        None => drop(provider.shift_remove("_retryDelayMs")),
    }
    provider
}

fn is_ok(provider: &Object) -> bool {
    provider.get("status").is_some_and(|status| status == "ok")
}

/// The snapshot after a poll. `outcomes` are in the order of [`PROVIDERS`].
pub fn after_poll(previous: Option<&Object>, outcomes: [Outcome; 4], now_ms: i64) -> Object {
    let now = js::iso(now_ms);
    let mut providers = Object::new();
    let mut healthy = false;
    let mut first_failed = None;
    for (name, outcome) in PROVIDERS.into_iter().zip(outcomes) {
        let error = format!("{name}_unavailable");
        let provider = match outcome {
            Outcome::Skipped => continue,
            Outcome::Read(reading) => succeeded(reading, &now),
            Outcome::Kept(provider) => provider,
            Outcome::Failed => failed(previous, name, &now, &error, None),
            Outcome::Retrying { healthy, delay_ms } => failed(previous, name, &now, &error, Some((healthy, delay_ms))),
        };
        if is_ok(&provider) {
            healthy = true;
        } else {
            first_failed.get_or_insert(error);
        }
        providers.insert(name.to_owned(), Value::Object(provider));
    }

    let (status, error) = match first_failed {
        None if !providers.is_empty() => ("ok", None),
        Some(error) if healthy => ("partial", Some(error)),
        _ => ("error", Some("bridge_unavailable".to_owned())),
    };
    let fetched_at =
        if healthy { Some(now.clone().into()) } else { previous.and_then(|previous| js::property(previous, "fetchedAt")).cloned() };
    let mut snapshot = Object::new();
    snapshot.insert("schemaVersion".to_owned(), SCHEMA_VERSION.into());
    snapshot.insert("status".to_owned(), status.into());
    if let Some(fetched_at) = fetched_at {
        snapshot.insert("fetchedAt".to_owned(), fetched_at);
    }
    snapshot.append(&mut providers);
    if let Some(error) = error {
        snapshot.insert("lastAttemptAt".to_owned(), now.into());
        snapshot.insert("error".to_owned(), error.into());
    }
    snapshot
}

/// The snapshot while there is no Codex session and no other provider is due.
pub fn without_codex(previous: Option<&Object>, now_ms: i64) -> Object {
    const ERROR: &str = "codex_unavailable";
    let now = js::iso(now_ms);
    let others: Vec<(&str, &Value)> =
        PROVIDERS.into_iter().filter(|name| *name != "codex").filter_map(|name| Some((name, js::property(previous?, name)?))).collect();
    // A provider without a status is from before providers had one, and was healthy.
    let healthy = others.iter().any(|(_, provider)| provider.get("status").is_none_or(|status| !js::truthy(status) || status == "ok"));
    let mut snapshot = Object::new();
    snapshot.insert("schemaVersion".to_owned(), SCHEMA_VERSION.into());
    if let Some(fetched_at) = previous.and_then(|previous| js::property(previous, "fetchedAt")) {
        snapshot.insert("fetchedAt".to_owned(), fetched_at.clone());
    }
    snapshot.insert("status".to_owned(), if healthy { "partial" } else { "error" }.into());
    snapshot.insert("lastAttemptAt".to_owned(), now.clone().into());
    snapshot.insert("error".to_owned(), ERROR.into());
    for (name, provider) in others {
        snapshot.insert(name.to_owned(), provider.clone());
    }
    snapshot.insert("codex".to_owned(), failed(previous, "codex", &now, ERROR, None).into());
    snapshot
}

/// The snapshot a bridge leaves when it cannot go on: every provider's last values, all
/// of them failed.
pub fn after_fatal(previous: Option<&Object>, now_ms: i64) -> Object {
    const ERROR: &str = "bridge_unavailable";
    let now = js::iso(now_ms);
    let mut snapshot = Object::new();
    snapshot.insert("schemaVersion".to_owned(), SCHEMA_VERSION.into());
    let kept: Vec<&str> =
        PROVIDERS.into_iter().filter(|name| previous.is_some_and(|previous| js::property(previous, name).is_some())).collect();
    if !kept.is_empty()
        && let Some(fetched_at) = previous.and_then(|previous| previous.get("fetchedAt"))
    {
        snapshot.insert("fetchedAt".to_owned(), fetched_at.clone());
    }
    for name in kept {
        snapshot.insert(name.to_owned(), failed(previous, name, &now, ERROR, None).into());
    }
    snapshot.insert("status".to_owned(), "error".into());
    snapshot.insert("lastAttemptAt".to_owned(), now.into());
    snapshot.insert("error".to_owned(), ERROR.into());
    snapshot
}

/// What the bridge serves. Every field is here because a page or the menu bar shows it.
#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Public {
    schema_version: i64,
    status: &'static str,
    #[serde(flatten)]
    times: Times,
    #[serde(skip_serializing_if = "Option::is_none")]
    claude: Option<PublicProvider>,
    #[serde(skip_serializing_if = "Option::is_none")]
    codex: Option<PublicProvider>,
    #[serde(skip_serializing_if = "Option::is_none")]
    kimi: Option<PublicProvider>,
    #[serde(skip_serializing_if = "Option::is_none")]
    antigravity: Option<PublicProvider>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct Times {
    #[serde(skip_serializing_if = "Option::is_none")]
    fetched_at: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    last_attempt_at: Option<String>,
    /// One of the bridge's own fixed codes.
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<String>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct PublicProvider {
    #[serde(skip_serializing_if = "Option::is_none")]
    status: Option<&'static str>,
    #[serde(flatten)]
    times: Times,
    #[serde(flatten)]
    windows: Windows,
    #[serde(skip_serializing_if = "Option::is_none")]
    third_party: Option<Windows>,
    #[serde(skip_serializing_if = "Option::is_none")]
    fable: Option<Fable>,
    #[serde(skip_serializing_if = "Option::is_none")]
    plan_type: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    credits: Option<Credits>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct Windows {
    #[serde(skip_serializing_if = "Option::is_none")]
    five_hour: Option<Window>,
    #[serde(skip_serializing_if = "Option::is_none")]
    weekly: Option<Window>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct Fable {
    #[serde(skip_serializing_if = "Option::is_none")]
    fetched_at: Option<String>,
    weekly: Window,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct Window {
    #[serde(skip_serializing_if = "Option::is_none")]
    used_percent: Option<Number>,
    #[serde(skip_serializing_if = "Option::is_none")]
    resets_at: Option<Number>,
    #[serde(skip_serializing_if = "Option::is_none")]
    window_duration_mins: Option<Number>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct Credits {
    balance: Number,
    #[serde(skip_serializing_if = "Option::is_none")]
    currency: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    expires_at: Option<Number>,
}

/// A number that passes the check, without a fraction when it is whole.
fn public_number(value: &Value, name: &str, check: impl Fn(f64) -> bool) -> Option<Number> {
    match js::number(value.get(name)).filter(|number| check(*number)).map(js::json_number)? {
        Value::Number(number) => Some(number),
        _ => None,
    }
}

fn public_date(value: &Value, name: &str) -> Option<String> {
    value.get(name).and_then(Value::as_str).filter(|text| js::parse_date(text).is_some()).map(str::to_owned)
}

fn public_status(value: &Value, known: &[&'static str]) -> Option<&'static str> {
    known.iter().copied().find(|status| value["status"] == *status)
}

impl Times {
    fn of(value: &Value) -> Self {
        let is_code = |text: &&str| {
            text.len() <= 64
                && text.starts_with(|first: char| first.is_ascii_lowercase())
                && text.bytes().all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || byte == b'_')
        };
        Self {
            fetched_at: public_date(value, "fetchedAt"),
            last_attempt_at: public_date(value, "lastAttemptAt"),
            error: value["error"].as_str().filter(is_code).map(str::to_owned),
        }
    }
}

impl Window {
    fn of(value: &Value) -> Option<Self> {
        let window = Self {
            used_percent: public_number(value, "usedPercent", |number| (0.0..=100.0).contains(&number)),
            resets_at: public_number(value, "resetsAt", |number| number >= 0.0),
            window_duration_mins: public_number(value, "windowDurationMins", |number| number > 0.0),
        };
        (window.used_percent.is_some() || window.resets_at.is_some() || window.window_duration_mins.is_some()).then_some(window)
    }
}

impl Windows {
    fn of(value: &Value) -> Self {
        Self { five_hour: Window::of(&value["fiveHour"]), weekly: Window::of(&value["weekly"]) }
    }
}

impl PublicProvider {
    fn of(value: &Value) -> Option<Self> {
        if !(value.is_object() || value.is_array()) {
            return None;
        }
        let third_party = Windows::of(&value["thirdParty"]);
        let credits = &value["credits"];
        Some(Self {
            status: public_status(value, &["ok", "error"]),
            times: Times::of(value),
            windows: Windows::of(value),
            third_party: (third_party.five_hour.is_some() || third_party.weekly.is_some()).then_some(third_party),
            fable: Window::of(&value["fable"]["weekly"])
                .map(|weekly| Fable { fetched_at: public_date(&value["fable"], "fetchedAt"), weekly }),
            plan_type: value["planType"].as_str().filter(|plan| plan.encode_utf16().count() <= 64).map(str::to_owned),
            credits: public_number(credits, "balance", |balance| (0.0..=MAX_CREDITS).contains(&balance)).map(|balance| Credits {
                balance,
                currency: credits["currency"].as_str().filter(|currency| is_currency_code(currency)).map(str::to_owned),
                expires_at: public_number(credits, "expiresAt", |expires_at| expires_at > 0.0),
            }),
        })
    }
}

impl Public {
    /// The public form of whatever is on disk, or `None` when that is no snapshot.
    pub fn of(snapshot: &Value) -> Option<Self> {
        if !is_current(snapshot.as_object()?) {
            return None;
        }
        let [claude, codex, kimi, antigravity] = PROVIDERS.map(|name| PublicProvider::of(&snapshot[name]));
        let status = public_status(snapshot, &["ok", "partial", "error"])?;
        Some(Self { schema_version: SCHEMA_VERSION, status, times: Times::of(snapshot), claude, codex, kimi, antigravity })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn nothing_outside_the_allowlist_is_served() {
        let secret = json!({ "secret": "marker", "usedPercent": 1, "resetsAt": 2 });
        let snapshot = json!({
            "schemaVersion": 1, "status": "ok", "accessToken": "marker", "error": "not a code: marker", "fetchedAt": "marker",
            "claude": {
                "status": "ok", "fetchedAt": "2027-01-01T00:00:00.000Z", "_retryDelayMs": 30_000, "fiveHour": secret, "weekly": null,
                "fable": { "weekly": secret, "scope": "marker" }, "thirdParty": { "csrfToken": "marker" }, "credits": { "balance": 2.5, "fetchedAt": "marker" }
            },
            "codex": { "planType": "x".repeat(65), "limitId": "marker", "additionalBuckets": ["marker"] },
            "other": secret
        });
        assert_eq!(
            serde_json::to_value(Public::of(&snapshot).unwrap()).unwrap(),
            json!({
                "schemaVersion": 1, "status": "ok",
                "claude": {
                    "status": "ok", "fetchedAt": "2027-01-01T00:00:00.000Z", "fiveHour": { "usedPercent": 1, "resetsAt": 2 },
                    "fable": { "weekly": { "usedPercent": 1, "resetsAt": 2 } }, "credits": { "balance": 2.5 }
                },
                "codex": {}
            })
        );
    }

    #[test]
    fn something_else_on_disk_is_not_served_at_all() {
        for value in [
            json!(null),
            json!([]),
            json!({}),
            json!({ "schemaVersion": 2, "status": "ok" }),
            json!({ "schemaVersion": 1, "status": "fine" }),
        ] {
            assert!(Public::of(&value).is_none(), "{value}");
        }
    }
}
