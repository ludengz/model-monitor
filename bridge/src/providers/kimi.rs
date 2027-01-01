//! Kimi Code. Its usage endpoint is free to ask, so it is read on every poll. Its access
//! tokens last 15 minutes; the bridge refreshes them, and shares the login file with the
//! Kimi CLI, which does the same.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use base64::Engine;
use base64::engine::{DecodePaddingMode, GeneralPurpose, GeneralPurposeConfig};
use serde_json::{Map, Value, json};
use tokio::sync::Mutex;

use super::{Context, FIVE_HOUR_MINUTES, WEEK_MINUTES, body_failed, request_failed};
use crate::error::BridgeError;
use crate::js;
use crate::storage::{Durability, blocking, read_text, write_json};

/// A token with less than this left is refreshed, which with tokens of 15 minutes is
/// about every five.
const REFRESH_EARLY_MS: i64 = 10 * 60_000;
const RETRY_MAX_MS: i64 = 10 * 60_000;
const MAX_RESPONSE_BYTES: usize = 1024 * 1024;
/// The public client id of the Kimi Code CLI, for a token that does not name one.
const FALLBACK_CLIENT_ID: &str = "17e5f671-d194-4dfb-9706-5516cb48c098";
const AUTH_FAILED: &str = "kimi_auth_failed";
pub const NOT_CONFIGURED: &str = "kimi_not_configured";

/// Held while a refresh token is being spent, until the new one is on disk. The server
/// takes each refresh token once, so a shutdown waits for this (see `Refresher::settled`).
pub type Rotation = Arc<Mutex<()>>;

fn auth_failed(message: &str) -> BridgeError {
    BridgeError::coded(AUTH_FAILED, message)
}

fn http_error(action: &str, status: u16) -> BridgeError {
    let code = match status {
        401 | 403 => AUTH_FAILED,
        429 => "kimi_rate_limited",
        500.. => "kimi_service_unavailable",
        _ => "kimi_request_failed",
    };
    BridgeError { http_status: Some(status), ..BridgeError::coded(code, format!("Kimi {action} failed ({code}, HTTP {status})")) }
}

struct Login {
    fields: Map<String, Value>,
    access_token: String,
}

fn read_login(path: &Path) -> Result<Login, BridgeError> {
    let text = read_text(path).map_err(|error| {
        if error.kind() == std::io::ErrorKind::NotFound {
            BridgeError::coded(NOT_CONFIGURED, "Kimi credentials are not configured")
        } else {
            auth_failed("Kimi credentials are not valid JSON")
        }
    })?;
    let fields: Value = serde_json::from_str(&text).map_err(|_| auth_failed("Kimi credentials are not valid JSON"))?;
    match fields {
        Value::Object(fields) => match text_field(&fields, "access_token") {
            Some(token) => Ok(Login { access_token: token.to_owned(), fields }),
            None => Err(auth_failed("Kimi credentials are missing an access token")),
        },
        _ => Err(auth_failed("Kimi credentials are missing an access token")),
    }
}

fn text_field<'a>(fields: &'a Map<String, Value>, name: &str) -> Option<&'a str> {
    fields.get(name).and_then(Value::as_str).filter(|text| !text.is_empty())
}

/// The expiry is in seconds, in milliseconds, or a date. Without one the token counts as
/// expired.
fn is_fresh(login: &Map<String, Value>, now_ms: i64) -> bool {
    #[allow(clippy::cast_precision_loss)]
    let expires_ms = match login.get("expires_at") {
        Some(Value::Number(number)) => number.as_f64().map(|number| if number < 1e12 { number * 1000.0 } else { number }),
        other => js::date_of(other).map(|ms| ms as f64),
    };
    #[allow(clippy::cast_precision_loss)]
    expires_ms.is_some_and(|expires| expires - REFRESH_EARLY_MS as f64 > now_ms as f64)
}

/// The client the token was issued to, which has to ask for the next one.
fn client_id(access_token: &str) -> String {
    const LENIENT: GeneralPurpose = GeneralPurpose::new(
        &base64::alphabet::URL_SAFE,
        GeneralPurposeConfig::new().with_decode_allow_trailing_bits(true).with_decode_padding_mode(DecodePaddingMode::Indifferent),
    );
    let claims = access_token.split('.').nth(1).and_then(|part| LENIENT.decode(part).ok());
    let claims: Option<Value> = claims.and_then(|bytes| serde_json::from_slice(&bytes).ok());
    claims
        .and_then(|claims| claims["client_id"].as_str().filter(|id| !id.is_empty()).map(str::to_owned))
        .unwrap_or_else(|| FALLBACK_CLIENT_ID.to_owned())
}

async fn load(path: &Path) -> Result<Login, BridgeError> {
    let path = path.to_owned();
    blocking(move || read_login(&path)).await
}

/// A token good for now. The file is read right before a refresh, so that a token the CLI
/// has just rotated is used and not replaced.
async fn valid_token(context: &Context, path: &Path, rotation: &Rotation) -> Result<String, BridgeError> {
    let login = load(path).await?;
    if is_fresh(&login.fields, context.clock.now_ms()) {
        return Ok(login.access_token);
    }
    // On its own task: once the server has taken the old refresh token, losing the new
    // one would sign the user out, so a caller that goes away does not stop this.
    let (context, path) = (context.clone(), path.to_owned());
    let held = rotation.clone().lock_owned().await;
    let task = tokio::spawn(async move {
        let token = refresh(&context, path, login).await;
        drop(held);
        token
    });
    task.await.unwrap_or_else(|_| Err(BridgeError::new("Kimi token refresh ended early")))
}

async fn refresh(context: &Context, path: PathBuf, login: Login) -> Result<String, BridgeError> {
    let Some(refresh_token) = text_field(&login.fields, "refresh_token").map(str::to_owned) else {
        return Err(auth_failed("Kimi credentials are missing a refresh token"));
    };
    // The server takes this grant as a form only.
    let form = form_urlencoded::Serializer::new(String::new())
        .append_pair("grant_type", "refresh_token")
        .append_pair("refresh_token", &refresh_token)
        .append_pair("client_id", &client_id(&login.access_token))
        .finish();
    let headers = [("content-type", "application/x-www-form-urlencoded"), ("accept", "application/json")];
    let response = context.client.post(&context.endpoints.kimi_token, &headers, form).await.map_err(|failure| request_failed(&failure))?;
    if !response.is_ok() {
        let mut error = http_error("token refresh", response.status);
        if response.status == 400 {
            // OAuth says a dead refresh token in this way.
            error.code = Some(AUTH_FAILED.into());
        }
        return Err(error);
    }
    let text = response.text(MAX_RESPONSE_BYTES).await.unwrap_or_default();
    let granted: Map<String, Value> = serde_json::from_str(&text).unwrap_or_default();
    let Some(access_token) = text_field(&granted, "access_token").map(str::to_owned) else {
        return Err(auth_failed("Kimi token refresh returned no access token"));
    };
    let now_ms = context.clock.now_ms();
    blocking(move || store(&path, login.fields, &refresh_token, granted, now_ms)).await?;
    Ok(access_token)
}

/// Writes a new login over the one it came from. If the CLI has rotated the login while
/// the request was under way, its version stays: the CLI holds that one in memory.
fn store(path: &Path, before: Map<String, Value>, spent: &str, granted: Map<String, Value>, now_ms: i64) -> Result<(), BridgeError> {
    let current = match read_login(path) {
        Ok(current) if text_field(&current.fields, "refresh_token") != Some(spent) => return Ok(()),
        Ok(current) => current.fields,
        Err(_) => before,
    };
    let dated = granted.contains_key("expires_at");
    let lasts = js::to_finite(granted.get("expires_in"));
    let renewed = text_field(&granted, "refresh_token").unwrap_or(spent).to_owned();
    let mut login = current;
    login.extend(granted);
    login.insert("refresh_token".to_owned(), renewed.into());
    if let (false, Some(seconds)) = (dated, lasts) {
        #[allow(clippy::cast_precision_loss)]
        login.insert("expires_at".to_owned(), js::json_number(now_ms.div_euclid(1000) as f64 + seconds));
    }
    write_json(path, &Value::Object(login), Durability::Login, now_ms)
}

async fn request(context: &Context, token: &str) -> Result<Value, BridgeError> {
    let bearer = format!("Bearer {token}");
    let headers = [("authorization", bearer.as_str()), ("accept", "application/json")];
    let response = context.client.get(&context.endpoints.kimi_usage, &headers).await.map_err(|failure| request_failed(&failure))?;
    if !response.is_ok() {
        return Err(http_error("usage request", response.status));
    }
    let text = response.text(MAX_RESPONSE_BYTES).await.map_err(|failure| body_failed(&failure, "Kimi usage response"))?;
    serde_json::from_str(&text).map_err(|_| BridgeError::new("Kimi usage response is not valid JSON"))
}

pub async fn read(context: &Context, path: &Path, rotation: &Rotation) -> Result<Map<String, Value>, BridgeError> {
    let token = valid_token(context, path, rotation).await?;
    let mut answer = request(context, &token).await;
    if answer.as_ref().is_err_and(|error| error.is(AUTH_FAILED)) {
        // The CLI may have rotated the token; the one on disk is tried before a refresh
        // is spent.
        let current = load(path).await?.access_token;
        if current != token {
            answer = request(context, &current).await;
        }
        if answer.as_ref().is_err_and(|error| error.is(AUTH_FAILED)) {
            let token = valid_token(context, path, rotation).await?;
            answer = request(context, &token).await;
        }
    }
    normalize(&answer?)
}

fn normalize(body: &Value) -> Result<Map<String, Value>, BridgeError> {
    let usage = &body["usage"];
    let (limit, remaining) = (js::to_finite(usage.get("limit")), js::to_finite(usage.get("remaining")));
    let (Some(limit), Some(remaining)) = (limit.filter(|limit| *limit > 0.0), remaining) else {
        return Err(BridgeError::new("Kimi response is missing the weekly quota"));
    };
    let is_five_hour =
        |entry: &&Value| entry["window"]["timeUnit"] == "TIME_UNIT_MINUTE" && js::to_finite(entry["window"].get("duration")) == Some(300.0);
    let detail = body["limits"].as_array().and_then(|limits| limits.iter().find(is_five_hour)).map(|entry| &entry["detail"]);
    // Without an entry nothing has been used in the last five hours.
    let five_hour = detail.and_then(|detail| {
        let (used, limit) = (js::to_finite(detail.get("used"))?, js::to_finite(detail.get("limit"))?);
        (limit > 0.0).then(|| (js::percent(used / limit * 100.0), js::seconds_of(detail.get("resetTime"))))
    });
    let (used, resets_at) = five_hour.unwrap_or((0.into(), None));
    Ok(Map::from_iter([
        ("fiveHour".to_owned(), json!({ "usedPercent": used, "resetsAt": resets_at, "windowDurationMins": FIVE_HOUR_MINUTES })),
        (
            "weekly".to_owned(),
            json!({
                "usedPercent": js::percent((1.0 - remaining / limit) * 100.0),
                "resetsAt": js::seconds_of(usage.get("resetTime")),
                "windowDurationMins": WEEK_MINUTES,
            }),
        ),
    ]))
}

/// The wait after a failure: one poll at first, then twice as long each time. Every
/// attempt may rotate a token that a running CLI rotates too, and an inactive
/// subscription fails the same way for weeks.
pub fn next_retry_delay(previous_ms: Option<i64>, poll_ms: i64) -> i64 {
    previous_ms.map_or(poll_ms, |previous| (previous * 2).clamp(poll_ms, RETRY_MAX_MS.max(poll_ms)))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::storage::tests::Folder;

    fn fields(value: Value) -> Map<String, Value> {
        let Value::Object(fields) = value else { panic!("{value}") };
        fields
    }

    #[test]
    fn the_retry_delay_doubles_up_to_ten_minutes() {
        let delays = [None, Some(30_000), Some(60_000), Some(480_000), Some(600_000)].map(|delay| next_retry_delay(delay, 30_000));
        assert_eq!(delays, [30_000, 60_000, 120_000, 600_000, 600_000]);
        assert_eq!(next_retry_delay(Some(900_000), 900_000), 900_000);
    }

    #[test]
    fn a_login_the_cli_rotated_during_a_refresh_is_left_alone() {
        let folder = Folder::new("kimi-store");
        let path = folder.0.join("login.json");
        let before = fields(json!({ "access_token": "a1", "refresh_token": "r1" }));
        let granted = fields(json!({ "access_token": "a2", "refresh_token": "r2", "expires_in": 900 }));
        let read = || serde_json::from_str::<Value>(&std::fs::read_to_string(&path).unwrap()).unwrap();

        std::fs::write(&path, r#"{"access_token":"cli","refresh_token":"cli-refresh"}"#).unwrap();
        store(&path, before.clone(), "r1", granted.clone(), 0).unwrap();
        assert_eq!(read()["refresh_token"], "cli-refresh");

        // Nobody else rotated it; a field the CLI added meanwhile is kept.
        std::fs::write(&path, r#"{"access_token":"a1","refresh_token":"r1","added":true}"#).unwrap();
        store(&path, before.clone(), "r1", granted.clone(), 1_000).unwrap();
        assert_eq!(read(), json!({ "access_token": "a2", "refresh_token": "r2", "added": true, "expires_in": 900, "expires_at": 901 }));

        // A file that vanished or broke is written again from what was read before.
        std::fs::write(&path, "{").unwrap();
        store(&path, before, "r1", granted, 1_000).unwrap();
        assert_eq!(read()["refresh_token"], "r2");
    }
}
