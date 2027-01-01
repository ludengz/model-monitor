//! The usage bridge: it asks each provider for its usage limits, keeps the readings in
//! a private snapshot file, and serves a sanitized copy on loopback.
//!
//! It replaces `codex-usage-bridge.js`, whose command line, files and HTTP responses it
//! keeps. `docs/rust-bridge.md` lists where the two differ on purpose.

pub mod cli;
pub mod clock;
pub mod daemon;
pub mod diagnostics;
pub mod error;
pub mod http_client;
pub mod js;
pub mod lock;
pub mod process;
pub mod providers;
pub mod refresh;
pub mod server;
pub mod snapshot;
pub mod storage;

use std::path::PathBuf;
use std::process::ExitCode;

use clock::Clock;
use error::BridgeError;
use http_client::Endpoints;

/// What the bridge reaches outside its own process. The program always uses
/// [`Host::production`]; only the test programs under `examples/` build another one, so
/// nothing in the shipped executable can point a login at a different address.
#[derive(Clone)]
pub struct Host {
    pub endpoints: Endpoints,
    pub clock: Clock,
    /// Reads the macOS Keychain. `None` where there is none.
    pub keychain: Option<PathBuf>,
    /// Lists the running Antigravity servers in place of the PowerShell query.
    pub antigravity_discovery: Option<PathBuf>,
    /// A certificate authority, in PEM, trusted beside the public ones.
    pub test_authority: Option<Vec<u8>>,
}

impl Host {
    pub fn production() -> Self {
        Self {
            endpoints: Endpoints::production(),
            clock: Clock::System,
            keychain: cfg!(target_os = "macos").then(|| PathBuf::from("/usr/bin/security")),
            antigravity_discovery: None,
            test_authority: None,
        }
    }
}

/// Runs a future on the bridge's runtime: one thread for everything that waits, and a
/// few short-lived ones for file access and name lookups, which would block it.
pub fn block_on<F: Future>(future: F) -> std::io::Result<F::Output> {
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .max_blocking_threads(8)
        .thread_keep_alive(std::time::Duration::from_secs(5))
        .build()?;
    let output = runtime.block_on(future);
    // A name lookup that hangs must not hold up the exit.
    runtime.shutdown_background();
    Ok(output)
}

/// The whole program, from its arguments to its exit code.
pub fn run(arguments: impl IntoIterator<Item = std::ffi::OsString>, host: Host) -> ExitCode {
    let options = match cli::Options::parse(arguments, &cli::process_environment) {
        Ok(options) => options,
        Err(error) => return fail(&error),
    };
    let outcome = block_on(async {
        let result = if options.once {
            daemon::run_once(&options, &host).await.map(Some)
        } else {
            daemon::run_daemon(&options, &host).await.map(|()| None)
        };
        if let Err(error) = &result
            && !error.is_already_running()
        {
            daemon::record_fatal(&options, &host, error).await;
        }
        result
    });
    match outcome {
        Ok(Ok(snapshot)) => {
            if let Some(snapshot) = snapshot {
                println!("{}", serde_json::Value::Object(snapshot));
            }
            ExitCode::SUCCESS
        }
        // Another bridge is at work, which is all that was asked for.
        Ok(Err(error)) if error.is_already_running() => ExitCode::SUCCESS,
        Ok(Err(error)) => fail(&error),
        Err(error) => fail(&BridgeError::new(format!("The runtime could not be started: {error}"))),
    }
}

fn fail(error: &BridgeError) -> ExitCode {
    eprintln!("codex-usage-bridge: {}", diagnostics::redact(&error.message, diagnostics::home().as_deref()));
    ExitCode::FAILURE
}
