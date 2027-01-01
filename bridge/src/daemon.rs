//! The life of the bridge: one reading and out, or a loop that holds the lock, serves the
//! snapshot and keeps a Codex session, until it is told to stop.

use std::io::Read;
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use serde_json::{Map, Value};
use tokio::sync::{Notify, watch};
use tokio::task::AbortHandle;

use crate::Host;
use crate::cli::{Options, process_environment};
use crate::clock::Clock;
use crate::diagnostics::Log;
use crate::error::BridgeError;
use crate::lock::Lock;
use crate::providers::codex::{AppServer, Launch};
use crate::refresh::Refresher;
use crate::server::Server;
use crate::snapshot;
use crate::storage::{Durability, blocking, read_previous, write_json};

/// The wait before a new Codex session, doubled up to the longest while none works.
const FIRST_RESTART: Duration = Duration::from_secs(1);
const LONGEST_RESTART: Duration = Duration::from_secs(60);
const HEARTBEAT: Duration = Duration::from_secs(30);

fn codex_launch() -> Launch {
    Launch::resolve(&process_environment, cfg!(windows), &Path::exists)
}

/// Takes one reading, in which every provider has to answer.
pub async fn run_once(options: &Options, host: &Host) -> Result<Map<String, Value>, BridgeError> {
    let mut refresher = Refresher::new(options, host);
    let mut codex = AppServer::start(&codex_launch(), options.request_timeout)?;
    let result = match codex.introduce().await {
        Ok(()) => refresher.refresh(codex.read_rate_limits(), None, true).await,
        Err(error) => Err(error),
    };
    codex.close().await;
    result
}

/// Leaves a failed snapshot and a log line behind when the bridge cannot go on.
pub async fn record_fatal(options: &Options, host: &Host, error: &BridgeError) {
    let (path, now_ms) = (options.output_path.clone(), host.clock.now_ms());
    blocking(move || {
        let snapshot = snapshot::after_fatal(read_previous(&path).as_ref(), now_ms);
        // The reason is likely to be the same, and is reported already.
        let _ = write_json(&path, &snapshot.into(), Durability::Snapshot, now_ms);
    })
    .await;
    Log::new(options.log_path.clone(), host.clock.clone()).failure("bridge_failed", None, error).await;
}

/// Becomes true when the bridge has to stop, and stays so.
#[derive(Clone)]
struct Stop(watch::Receiver<bool>);

impl Stop {
    /// Listens for signals and, if asked to, for the end of stdin.
    fn listen(with_parent: bool) -> Result<Self, BridgeError> {
        let (sender, receiver) = watch::channel(false);
        let failed = |error: std::io::Error| BridgeError::new(format!("Signals cannot be received: {error}"));
        #[cfg(unix)]
        {
            use tokio::signal::unix::{SignalKind, signal};
            for kind in [SignalKind::terminate(), SignalKind::interrupt()] {
                let (mut signals, sender) = (signal(kind).map_err(failed)?, sender.clone());
                tokio::spawn(async move {
                    signals.recv().await;
                    sender.send_replace(true);
                    // Whoever asks twice does not want to wait, not even for a login.
                    signals.recv().await;
                    std::process::exit(128 + kind.as_raw_value());
                });
            }
        }
        #[cfg(windows)]
        {
            let (mut signals, sender) = (tokio::signal::windows::ctrl_c().map_err(failed)?, sender.clone());
            tokio::spawn(async move {
                signals.recv().await;
                sender.send_replace(true);
            });
        }
        if with_parent {
            // The parent never writes: it holds the other end of the pipe, and the system
            // closes that however the parent ends. A thread of its own, because a read
            // that never returns would hold one of the runtime's.
            let watch = move || {
                let mut ignored = [0; 64];
                while matches!(std::io::stdin().read(&mut ignored), Ok(1..)) {}
                sender.send_replace(true);
            };
            let thread = std::thread::Builder::new().name("parent".into()).stack_size(64 * 1024).spawn(watch);
            thread.map_err(|error| BridgeError::new(format!("The parent cannot be watched: {error}")))?;
        }
        Ok(Self(receiver))
    }

    async fn requested(&mut self) {
        // The senders live as long as their tasks; without any there is nothing to wait
        // for but the end of the process.
        if self.0.wait_for(|stop| *stop).await.is_err() {
            std::future::pending::<()>().await;
        }
    }

    /// The result of the work, or `None` if it was cut short.
    async fn or<T>(&mut self, work: impl Future<Output = T>) -> Option<T> {
        tokio::select! {
            biased;
            () = self.requested() => None,
            result = work => Some(result),
        }
    }
}

/// Runs until told to stop. An error is returned only for what the loop cannot work
/// around: a lock held by another bridge, a port in use, or a disk that takes no files.
pub async fn run_daemon(options: &Options, host: &Host) -> Result<(), BridgeError> {
    let folder = options.output_path.parent().unwrap_or(Path::new(".")).to_owned();
    let started_ms = chrono::Utc::now().timestamp_millis();
    let lock = blocking(move || Lock::acquire(&folder, started_ms)).await?;
    let mut stop = Stop::listen(options.exit_with_parent)?;
    let pace = Pace { clock: host.clock.clone(), asked: Arc::default() };
    let _heartbeat = Heartbeat::start(&lock, options, pace.clone());

    let path = options.output_path.clone();
    let previous = blocking(move || read_previous(&path)).await;
    let mut server = Some(Server::start(options.port, options.output_path.clone(), pace.asked.clone()).await?);
    let mut refresher = Refresher::new(options, host);
    let result = poll(options, &mut refresher, previous, &mut stop, &pace, &mut server).await;

    // The lock goes last, when nothing is left to write.
    drop(server);
    refresher.settled().await;
    blocking(move || drop(lock)).await;
    result
}

/// Waiting, in a way that a sleeping computer does not stretch. The timers of the runtime
/// stand still while it sleeps, so a wait that is over by the time of day would go on for
/// what was left of it. The app and the pages ask soon after waking, and that ends it.
#[derive(Clone)]
struct Pace {
    clock: Clock,
    /// Notified of every request to the server.
    asked: Arc<Notify>,
}

impl Pace {
    async fn wait(&self, duration: Duration) {
        let until = self.clock.now_ms() + i64::try_from(duration.as_millis()).unwrap_or(i64::MAX / 2);
        let timer = tokio::time::sleep(duration);
        tokio::pin!(timer);
        loop {
            tokio::select! {
                () = &mut timer => return,
                () = self.asked.notified() => {
                    if self.clock.now_ms() >= until {
                        return;
                    }
                }
            }
        }
    }
}

/// Polls until told to stop, and then closes the server before anything that takes time.
async fn poll(
    options: &Options,
    refresher: &mut Refresher,
    mut previous: Option<Map<String, Value>>,
    stop: &mut Stop,
    pace: &Pace,
    server: &mut Option<Server>,
) -> Result<(), BridgeError> {
    let interval = Duration::from_millis(options.poll_ms.unsigned_abs());
    let mut restart = FIRST_RESTART;
    loop {
        // Found anew each time: Codex may have been installed or updated since.
        let session = match AppServer::start(&codex_launch(), options.request_timeout) {
            Err(error) => Some(Err(error)),
            Ok(mut codex) => {
                let polling = stop.or(async {
                    codex.introduce().await?;
                    loop {
                        let snapshot = refresher.refresh(codex.read_rate_limits(), previous.as_ref(), false).await?;
                        let failed = snapshot["codex"]["status"] == "error";
                        previous = Some(snapshot);
                        if failed {
                            return Ok(());
                        }
                        restart = FIRST_RESTART;
                        pace.wait(interval).await;
                    }
                });
                let session = polling.await;
                if session.is_none() {
                    drop(server.take());
                }
                codex.close().await;
                session
            }
        };
        let Some(session) = session else { return Ok(()) };
        // Codex did not start or greet, or a snapshot could not be written. One more is
        // tried; if that fails as well, the disk takes no files and the bridge ends.
        if let Err(error) = session {
            refresher.log().failure("codex_session_failed", Some("codex"), &error).await;
            let Some(snapshot) = stop.or(refresher.refresh_without_codex(previous.as_ref(), error)).await else { return Ok(()) };
            previous = Some(snapshot?);
        }
        if stop.or(pace.wait(restart)).await.is_none() {
            return Ok(());
        }
        restart = (restart * 2).min(LONGEST_RESTART);
    }
}

/// Touches the lock file for as long as this lives.
struct Heartbeat(AbortHandle);

impl Heartbeat {
    fn start(lock: &Lock, options: &Options, pace: Pace) -> Self {
        let path = lock.path().to_owned();
        let every = HEARTBEAT.min(Duration::from_millis(options.poll_ms.unsigned_abs()));
        let task = tokio::spawn(async move {
            loop {
                pace.wait(every).await;
                let path = path.clone();
                blocking(move || Lock::touch(&path)).await;
            }
        });
        Self(task.abort_handle())
    }
}

impl Drop for Heartbeat {
    fn drop(&mut self) {
        self.0.abort();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicI64, Ordering};

    #[test]
    fn a_wait_that_ended_during_sleep_ends_with_the_next_request() {
        let time = Arc::new(AtomicI64::new(0));
        let pace = Pace { clock: Clock::Held(time.clone()), asked: Arc::default() };
        let ended = crate::block_on(async {
            let waiting = tokio::spawn({
                let pace = pace.clone();
                async move { pace.wait(Duration::from_secs(30)).await }
            });
            let request = || async {
                tokio::time::sleep(Duration::from_millis(20)).await;
                pace.asked.notify_waiters();
                tokio::time::sleep(Duration::from_millis(20)).await;
            };
            request().await;
            let early = waiting.is_finished();
            // The computer slept: the time of day went on, the runtime's timer did not.
            time.store(30_000, Ordering::Relaxed);
            request().await;
            (early, waiting.is_finished())
        });
        assert_eq!(ended.unwrap(), (false, true));
    }
}
