//! Google Antigravity, through the quota API that the running app serves on this machine.
//! Its session token and ports come from the app's own process on Windows. They are used
//! in memory for 127.0.0.1 and never stored, logged or published.

use std::path::Path;
use std::process::Stdio;
use std::time::Duration;

use serde_json::{Map, Value, json};
use tokio::process::Command;

use super::{Context, FIVE_HOUR_MINUTES, WEEK_MINUTES};
use crate::error::BridgeError;
use crate::http_client::{Failure, Response};
use crate::{js, process};

const QUOTA_PATH: &str = "/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary";
const MAX_RESPONSE_BYTES: usize = 1024 * 1024;
const DISCOVERY_TIMEOUT: Duration = Duration::from_secs(10);
pub const NOT_RUNNING: &str = "antigravity_not_running";

const DISCOVERY_SCRIPT: &str = r#"$ErrorActionPreference = 'Stop'
$processes = @(Get-CimInstance Win32_Process -Filter "Name='language_server.exe'" | Where-Object {
  $_.CommandLine -match '--override_ide_name\s+antigravity(?:\s|$)' -or
  $_.CommandLine -match '--app_data_dir\s+antigravity(?:\s|$)'
})
$results = foreach ($process in $processes) {
  $csrf = [regex]::Match($process.CommandLine, '--csrf_token\s+([^\s"]+)')
  if (-not $csrf.Success) { continue }
  $extensionPort = [regex]::Match($process.CommandLine, '--extension_server_port\s+(\d+)')
  $extensionCsrf = [regex]::Match($process.CommandLine, '--extension_server_csrf_token\s+([^\s"]+)')
  $ports = @(Get-NetTCPConnection -OwningProcess $process.ProcessId -State Listen -ErrorAction SilentlyContinue |
    Where-Object { $_.LocalAddress -eq '127.0.0.1' } |
    Select-Object -ExpandProperty LocalPort -Unique)
  [pscustomobject]@{
    pid = $process.ProcessId
    csrfToken = $csrf.Groups[1].Value
    ports = @($ports)
    extensionServerPort = if ($extensionPort.Success) { [int]$extensionPort.Groups[1].Value } else { $null }
    extensionServerCsrfToken = if ($extensionCsrf.Success) { $extensionCsrf.Groups[1].Value } else { $null }
  }
}
ConvertTo-Json -InputObject @($results) -Compress -Depth 4"#;

#[derive(Debug, PartialEq)]
struct Server {
    token: String,
    ports: Vec<u16>,
    extension_port: Option<u16>,
    extension_token: Option<String>,
}

/// The servers of the running app. Outside Windows there is no way to find them, and no
/// server; a test names a program that lists some.
async fn discover(stand_in: Option<&Path>) -> Vec<Server> {
    let mut command = match stand_in {
        Some(program) => Command::new(program),
        None if cfg!(windows) => {
            let mut command = Command::new(powershell());
            command.args(["-NoLogo", "-NoProfile", "-NonInteractive", "-Command", DISCOVERY_SCRIPT]);
            command
        }
        None => return Vec::new(),
    };
    command.stdin(Stdio::null()).stderr(Stdio::null()).kill_on_drop(true);
    process::hide_window(&mut command);
    match tokio::time::timeout(DISCOVERY_TIMEOUT, command.output()).await {
        Ok(Ok(output)) if output.status.success() => parse_servers(&output.stdout),
        _ => Vec::new(),
    }
}

/// PowerShell 7 where its installer puts it, because a scheduled task's PATH may lack it.
fn powershell() -> std::path::PathBuf {
    let programs = ["ProgramW6432", "ProgramFiles"].iter().find_map(std::env::var_os);
    programs
        .map(|folder| Path::new(&folder).join("PowerShell").join("7").join("pwsh.exe"))
        .filter(|program| program.exists())
        .unwrap_or_else(|| "pwsh.exe".into())
}

fn parse_servers(output: &[u8]) -> Vec<Server> {
    let servers = match serde_json::from_slice(output) {
        Ok(Value::Array(servers)) => servers,
        Ok(server) => vec![server],
        Err(_) => return Vec::new(),
    };
    servers.iter().filter_map(parse_server).collect()
}

fn parse_server(server: &Value) -> Option<Server> {
    let text = |name: &str| server[name].as_str().filter(|text| !text.is_empty()).map(str::to_owned);
    let port = |value: Option<&Value>| {
        let number = js::to_finite(value).filter(|number| number.fract() == 0.0 && (1.0..=65_535.0).contains(number))?;
        #[allow(clippy::cast_possible_truncation, clippy::cast_sign_loss)]
        Some(number as u16)
    };
    js::to_finite(server.get("pid")).filter(|pid| pid.fract() == 0.0 && *pid > 0.0)?;
    let mut ports = Vec::new();
    let listed = server.get("ports").map_or(&[][..], |ports| ports.as_array().map_or(std::slice::from_ref(ports), Vec::as_slice));
    for port in listed.iter().filter_map(|value| port(Some(value))) {
        if !ports.contains(&port) {
            ports.push(port);
        }
    }
    let extension_port = port(server.get("extensionServerPort"));
    let server = Server { token: text("csrfToken")?, ports, extension_port, extension_token: text("extensionServerCsrfToken") };
    (!server.ports.is_empty() || server.extension_port.is_some()).then_some(server)
}

/// Asks each port of each server until one answers.
pub async fn read(context: &Context, stand_in: Option<&Path>) -> Result<Map<String, Value>, BridgeError> {
    let servers = discover(stand_in).await;
    let mut failure = BridgeError::coded(NOT_RUNNING, "Antigravity language server is not running");
    for server in &servers {
        let extension = server.extension_port.map(|port| (port, false, server.extension_token.as_ref().unwrap_or(&server.token)));
        for (port, secure, token) in server.ports.iter().map(|port| (*port, true, &server.token)).chain(extension) {
            match request(context, port, secure, token).await {
                Ok(body) => return normalize(&body),
                Err(error) => failure = error,
            }
        }
    }
    Err(failure)
}

async fn request(context: &Context, port: u16, secure: bool, token: &str) -> Result<Value, BridgeError> {
    let metadata = json!({ "ideName": "antigravity", "extensionName": "antigravity", "locale": "en", "ideVersion": "unknown" });
    let headers = [("content-type", "application/json"), ("connect-protocol-version", "1"), ("x-codeium-csrf-token", token)];
    let body = json!({ "metadata": metadata }).to_string();
    let response = context.client.post_to_loopback(port, secure, QUOTA_PATH, &headers, body).await;
    let response = response.map_err(|failure| request_failed(&failure, port))?;
    let status = response.status;
    if status != 200 {
        let code = match status {
            401 | 403 => "antigravity_auth_failed",
            404 => "antigravity_endpoint_unavailable",
            500.. => "antigravity_service_unavailable",
            _ => "antigravity_request_failed",
        };
        return Err(BridgeError {
            http_status: Some(status),
            ..BridgeError::coded(code, format!("Antigravity quota request failed (HTTP {status})"))
        });
    }
    let text = Response::text(response, MAX_RESPONSE_BYTES).await.map_err(|failure| request_failed(&failure, port))?;
    serde_json::from_str(&text)
        .map_err(|_| BridgeError::coded("antigravity_response_invalid", "Antigravity quota response is not valid JSON"))
}

fn request_failed(failure: &Failure, port: u16) -> BridgeError {
    match failure {
        Failure::Timeout => BridgeError::coded("antigravity_request_timeout", "Antigravity quota request timed out"),
        Failure::TooLarge => BridgeError::coded("antigravity_response_too_large", "Antigravity quota response exceeded the size limit"),
        Failure::Connect(error) if error.kind() == std::io::ErrorKind::ConnectionRefused => {
            BridgeError::coded("ECONNREFUSED", format!("connect ECONNREFUSED 127.0.0.1:{port}"))
        }
        Failure::Connect(_) | Failure::Broken => BridgeError::coded("ECONNRESET", "socket hang up"),
    }
}

/// The Gemini pool is Antigravity's reading; the pool for other makers' models is kept
/// beside it.
fn normalize(body: &Value) -> Result<Map<String, Value>, BridgeError> {
    let groups = body["response"]["groups"].as_array().map_or(&[][..], Vec::as_slice);
    let buckets: Vec<&Value> = groups.iter().filter_map(|group| group["buckets"].as_array()).flatten().collect();
    let pool = |name: &str| {
        let mut pool = Map::new();
        for (window, suffix, minutes) in [("fiveHour", "5h", FIVE_HOUR_MINUTES), ("weekly", "weekly", WEEK_MINUTES)] {
            let bucket = buckets.iter().find(|bucket| bucket["bucketId"] == format!("{name}-{suffix}"));
            if let Some(reading) = bucket.and_then(|bucket| normalize_bucket(bucket, minutes)) {
                pool.insert(window.to_owned(), reading);
            }
        }
        (!pool.is_empty()).then_some(pool)
    };
    let mut reading = pool("gemini").ok_or_else(|| BridgeError::new("Antigravity response is missing Gemini quota buckets"))?;
    if let Some(third_party) = pool("3p") {
        reading.insert("thirdParty".to_owned(), third_party.into());
    }
    Ok(reading)
}

fn normalize_bucket(bucket: &Value, minutes: i64) -> Option<Value> {
    // Older answers hold both values one level further down.
    let field = |name: &str| bucket.get(name).filter(|value| !value.is_null()).or_else(|| bucket["remaining"].get(name));
    let remaining = js::to_finite(field("remainingFraction"))?;
    Some(
        json!({ "usedPercent": js::percent((1.0 - remaining) * 100.0), "resetsAt": js::seconds_of(field("resetTime")), "windowDurationMins": minutes }),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn servers_are_read_from_the_process_list() {
        let output = json!([
            { "pid": 1, "csrfToken": "a", "ports": [9467, 9466, 9466, 0, 70000, "x"], "extensionServerPort": null, "extensionServerCsrfToken": null },
            { "pid": 2, "csrfToken": "b", "ports": [], "extensionServerPort": 9468, "extensionServerCsrfToken": "c" },
            { "pid": 3, "csrfToken": "b", "ports": 9469 },
            { "pid": 4, "csrfToken": "", "ports": [1] },
            { "pid": 0, "csrfToken": "b", "ports": [1] },
            { "pid": 5, "csrfToken": "b", "ports": [] },
            null
        ]);
        let server = |token: &str, ports: &[u16], extension_port, extension_token: Option<&str>| Server {
            token: token.into(),
            ports: ports.to_vec(),
            extension_port,
            extension_token: extension_token.map(str::to_owned),
        };
        assert_eq!(
            parse_servers(output.to_string().as_bytes()),
            [server("a", &[9467, 9466], None, None), server("b", &[], Some(9468), Some("c")), server("b", &[9469], None, None)]
        );
        assert_eq!(parse_servers(b"not json"), []);
        assert_eq!(parse_servers(b""), []);
    }

    #[cfg(not(windows))]
    #[test]
    fn there_is_nothing_to_find_outside_windows() {
        assert_eq!(crate::block_on(discover(None)).unwrap(), []);
    }
}
