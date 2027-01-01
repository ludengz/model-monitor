//! The bridge with its surroundings replaced, for comparison with the Node.js bridge. It
//! is not part of any installation. PARITY_BASE is the stand-in for all providers, which
//! has to be on this machine.
//!
//! `parity-driver <bridge arguments>` speaks the protocol of bridge/parity/node-driver.js.
//! `parity-driver run <bridge arguments>` is the whole program.

use std::ffi::OsString;
use std::io::{BufRead, Write};
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::sync::Arc;
use std::sync::atomic::{AtomicI64, Ordering};

use model_monitor_bridge::cli::{Options, process_environment};
use model_monitor_bridge::clock::Clock;
use model_monitor_bridge::error::BridgeError;
use model_monitor_bridge::http_client::Endpoints;
use model_monitor_bridge::refresh::Refresher;
use model_monitor_bridge::server::Server;
use model_monitor_bridge::storage::{blocking, read_previous};
use model_monitor_bridge::{Host, block_on, diagnostics, js, run};
use serde_json::{Map, Value, json};

fn host(clock: Clock) -> Host {
    let base = std::env::var("PARITY_BASE").expect("PARITY_BASE");
    let local = ["http://127.0.0.1:", "https://127.0.0.1:", "https://localhost:"];
    assert!(local.iter().any(|start| base.starts_with(start)), "only a stand-in on this machine");
    Host {
        endpoints: Endpoints::under(&format!("{base}/anthropic"), &format!("{base}/kimi-api"), &format!("{base}/kimi-auth")),
        clock,
        // Never the real Keychain.
        keychain: std::env::var_os("PARITY_SECURITY").map(PathBuf::from),
        antigravity_discovery: std::env::var_os("PARITY_DISCOVERY").map(PathBuf::from),
        test_authority: std::env::var_os("NODE_EXTRA_CA_CERTS").map(|path| std::fs::read(path).expect("a certificate")),
    }
}

fn main() -> ExitCode {
    let mut arguments = std::env::args_os().skip(1).peekable();
    if arguments.next_if(|argument| argument == "run").is_some() {
        return run(arguments, host(Clock::System));
    }
    block_on(drive(arguments.collect())).expect("a runtime");
    ExitCode::SUCCESS
}

fn codex_error(error: &Value) -> BridgeError {
    BridgeError {
        code: error["code"].as_str().map(|code| code.to_owned().into()),
        http_status: error["httpStatus"].as_u64().and_then(|status| status.try_into().ok()),
        ..BridgeError::new(error["message"].as_str().expect("a message"))
    }
}

async fn drive(arguments: Vec<OsString>) {
    let options = Options::parse(arguments, &process_environment).expect("valid arguments");
    let now = Arc::new(AtomicI64::new(0));
    let mut refresher = Refresher::new(&options, &host(Clock::Held(now.clone())));
    let mut previous: Option<Map<String, Value>> = None;
    let mut server = None;
    // Read on a thread of its own, so that the server can answer in the meantime.
    while let Some(line) = blocking(|| std::io::stdin().lock().lines().next().and_then(Result::ok)).await {
        let command: Value = serde_json::from_str(&line).expect("JSON");
        let answer = match command["cmd"].as_str().expect("a command") {
            "tick" => {
                now.store(command["now"].as_i64().expect("a time"), Ordering::Relaxed);
                let codex = &command["codex"];
                let strict = command["strict"] == true;
                let result = if command["session"] == "failed" {
                    refresher.refresh_without_codex(previous.as_ref(), codex_error(&codex["error"])).await
                } else {
                    let reading = if codex["error"].is_object() { Err(codex_error(&codex["error"])) } else { Ok(codex["result"].clone()) };
                    let from = if strict { None } else { previous.as_ref() };
                    refresher.refresh(std::future::ready(reading), from, strict).await
                };
                match result {
                    Ok(snapshot) => {
                        previous = Some(snapshot.clone());
                        json!({ "snapshot": snapshot })
                    }
                    Err(error) => json!({ "error": error.message }),
                }
            }
            "load" => {
                previous = read_previous(&options.output_path);
                json!({ "snapshot": previous })
            }
            "serve" => {
                let started = Server::start(0, options.output_path.clone(), Arc::default()).await.expect("a port");
                let port = started.port();
                server = Some(started);
                json!({ "port": port })
            }
            "redact" => {
                let home = command["home"].as_str().map(Path::new);
                let redact = |message: &Value| diagnostics::redact(message.as_str().expect("text"), home);
                json!({ "messages": command["messages"].as_array().expect("a list").iter().map(redact).collect::<Vec<_>>() })
            }
            "dates" => {
                json!({ "values": command["values"].as_array().expect("a list").iter().map(|value| js::date_of(Some(value))).collect::<Vec<_>>() })
            }
            other => panic!("unknown command {other}"),
        };
        println!("{answer}");
        std::io::stdout().flush().expect("an open stdout");
    }
    drop(server);
}
