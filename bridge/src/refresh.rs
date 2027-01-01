//! One poll: which providers are due, what each of them says, and the snapshot that
//! comes of it. The providers are asked at the same time and do not hold each other up.

use std::path::PathBuf;

use serde_json::{Map, Value};

use crate::Host;
use crate::cli::Options;
use crate::diagnostics::Log;
use crate::error::BridgeError;
use crate::http_client::Client;
use crate::js;
use crate::providers::{Context, antigravity, claude, codex, kimi};
use crate::snapshot::{self, Outcome};
use crate::storage::{Durability, blocking, write_json};

type Object = Map<String, Value>;

pub struct Refresher {
    context: Context,
    output_path: PathBuf,
    poll_ms: i64,
    claude: claude::Settings,
    claude_poll_ms: i64,
    kimi: Kimi,
    antigravity: Antigravity,
    /// Held while a file is being replaced that a shutdown has to wait for.
    unfinished: kimi::Rotation,
}

struct Kimi {
    credentials_path: PathBuf,
    poll_ms: i64,
    rotation: kimi::Rotation,
    /// After a failure: the delay, and when it is over. Kept in memory only, so that a
    /// bridge that was restarted asks at once.
    retry: Option<(i64, i64)>,
    absence_logged: bool,
}

struct Antigravity {
    enabled: bool,
    poll_ms: i64,
    discovery: Option<PathBuf>,
    absence_logged: bool,
}

/// What a provider said, and whether that ends a run of failures.
type Turn = Result<Outcome, BridgeError>;

/// Whether a provider is due: a poll interval after it was last asked, or sooner when a
/// retry is planned.
fn is_due(provider: &Object, now_ms: i64, poll_ms: i64) -> bool {
    let asked = js::property(provider, "lastAttemptAt").or_else(|| js::property(provider, "fetchedAt"));
    #[allow(clippy::cast_precision_loss)]
    let interval = js::number(provider.get("_retryDelayMs"))
        .filter(|delay| *delay > 0.0)
        .map_or(poll_ms as f64, |delay| delay.max(1_000.0).min(poll_ms as f64));
    #[allow(clippy::cast_precision_loss)]
    js::date_of(asked).is_none_or(|asked| (now_ms - asked) as f64 >= interval)
}

impl Refresher {
    pub fn new(options: &Options, host: &Host) -> Self {
        let unfinished = kimi::Rotation::default();
        Self {
            context: Context {
                client: Client::new(options.request_timeout, host.test_authority.as_deref()),
                endpoints: host.endpoints.clone(),
                clock: host.clock.clone(),
                log: Log::new(options.log_path.clone(), host.clock.clone()),
            },
            output_path: options.output_path.clone(),
            poll_ms: options.poll_ms,
            claude: claude::Settings {
                credentials_path: options.claude_credentials_path.clone(),
                keychain: host.keychain.clone(),
                usage_cache_path: options.claude_usage_cache_path.clone(),
                model: options.claude_model.clone(),
                poll_ms: options.poll_ms,
            },
            claude_poll_ms: options.claude_poll_ms,
            kimi: Kimi {
                credentials_path: options.kimi_credentials_path.clone(),
                poll_ms: options.poll_ms,
                rotation: unfinished.clone(),
                retry: None,
                absence_logged: false,
            },
            antigravity: Antigravity {
                enabled: options.antigravity_enabled,
                poll_ms: options.antigravity_poll_ms,
                discovery: host.antigravity_discovery.clone(),
                absence_logged: false,
            },
            unfinished,
        }
    }

    pub fn log(&self) -> &Log {
        &self.context.log
    }

    /// Resolves once no Kimi login is between the server and the disk, and no snapshot
    /// is half written.
    pub async fn settled(&self) {
        drop(self.unfinished.lock().await);
    }

    /// Takes a reading and writes it. With `strict`, any provider that fails makes the
    /// whole reading fail, and nothing is written.
    pub async fn refresh(
        &mut self,
        read_codex: impl Future<Output = Result<Value, BridgeError>>,
        previous: Option<&Object>,
        strict: bool,
    ) -> Result<Object, BridgeError> {
        let Self { context, claude: settings, claude_poll_ms, kimi, antigravity, poll_ms, .. } = self;
        let started = context.clock.now_ms();
        let shared = claude::read_shared(settings.usage_cache_path.as_deref(), started).await;
        let last_claude = snapshot::provider(previous, "claude");

        let codex = async { codex::normalize(&read_codex.await?).map(Outcome::Read) };
        let claude = async {
            if is_due(&last_claude, started, *claude_poll_ms) {
                claude::read(context, settings, &last_claude, shared.as_ref()).await.map(Outcome::Read)
            } else {
                Ok(Outcome::Kept(claude::carry_on(context, settings, last_claude.clone(), shared.as_ref()).await))
            }
        };
        let (codex, claude, kimi, antigravity) =
            tokio::join!(codex, claude, kimi.turn(context, previous), antigravity.turn(context, previous, started));

        let mut turns = [("codex", codex), ("claude", claude), ("kimi", kimi), ("antigravity", antigravity)];
        if strict && let Some(failed) = turns.iter().position(|(_, turn)| turn.is_err()) {
            return match std::mem::replace(&mut turns[failed].1, Ok(Outcome::Skipped)) {
                Err(error) => Err(error),
                Ok(_) => unreachable!("the turn was found to have failed"),
            };
        }
        for (name, turn) in &turns {
            match turn {
                Ok(Outcome::Read(_)) => context.log.recovered(name).await,
                Ok(_) => {}
                Err(error) => context.log.failure("provider_refresh_failed", Some(name), error).await,
            }
        }

        let [codex, claude, kimi, antigravity] = turns.map(|(_, turn)| turn);
        let claude = claude.unwrap_or_else(|error| {
            if !error.transient {
                return Outcome::Failed;
            }
            let first = (*poll_ms).min(*claude_poll_ms);
            #[allow(clippy::cast_possible_truncation)]
            let delay_ms =
                js::number(last_claude.get("_retryDelayMs")).map_or(first, |last| ((last * 2.0) as i64).max(first).min(*claude_poll_ms));
            let healthy =
                last_claude.get("status").is_some_and(|status| status == "ok") && js::property(&last_claude, "fetchedAt").is_some();
            Outcome::Retrying { healthy, delay_ms }
        });
        let [codex, kimi, antigravity] = [codex, kimi, antigravity].map(|turn| turn.unwrap_or(Outcome::Failed));
        let snapshot = snapshot::after_poll(previous, [claude, codex, kimi, antigravity], context.clock.now_ms());
        self.write(&snapshot).await?;
        Ok(snapshot)
    }

    /// A poll while there is no Codex session. Where no other provider has anything to
    /// do, only Codex's failure is written.
    pub async fn refresh_without_codex(&mut self, previous: Option<&Object>, error: BridgeError) -> Result<Object, BridgeError> {
        let now_ms = self.context.clock.now_ms();
        let last_claude = snapshot::provider(previous, "claude");
        let others_due = is_due(&last_claude, now_ms, self.claude_poll_ms)
            || (self.antigravity.enabled && is_due(&snapshot::provider(previous, "antigravity"), now_ms, self.antigravity.poll_ms))
            || claude::is_fable_retry_due(&last_claude, now_ms)
            || {
                let shared = claude::read_shared(self.claude.usage_cache_path.as_deref(), now_ms).await;
                matches!(claude::adopt_shared(last_claude, shared.as_ref(), now_ms), claude::Adopted::Changed(_))
            };
        if others_due {
            return self.refresh(std::future::ready(Err(error)), previous, false).await;
        }
        let snapshot = snapshot::without_codex(previous, now_ms);
        self.write(&snapshot).await?;
        Ok(snapshot)
    }

    async fn write(&self, snapshot: &Object) -> Result<(), BridgeError> {
        let (path, value, now_ms) = (self.output_path.clone(), Value::Object(snapshot.clone()), self.context.clock.now_ms());
        // The work goes on when this poll is cut short, and takes the lock along.
        let held = self.unfinished.clone().lock_owned().await;
        blocking(move || {
            let written = write_json(&path, &value, Durability::Snapshot, now_ms);
            drop(held);
            written
        })
        .await
    }
}

impl Kimi {
    async fn turn(&mut self, context: &Context, previous: Option<&Object>) -> Turn {
        let held = self.retry.is_some_and(|(_, until)| context.clock.now_ms() < until);
        if held && previous.is_some_and(|previous| js::property(previous, "kimi").is_some()) {
            return Ok(Outcome::Kept(snapshot::provider(previous, "kimi")));
        }
        match kimi::read(context, &self.credentials_path, &self.rotation).await {
            Ok(reading) => {
                self.retry = None;
                Ok(Outcome::Read(reading))
            }
            // Not signed in to Kimi, which is no failure.
            Err(error) if error.is(kimi::NOT_CONFIGURED) => {
                self.retry = None;
                if !std::mem::replace(&mut self.absence_logged, true) {
                    context.log.failure("kimi_provider_disabled", Some("kimi"), &error).await;
                }
                Ok(Outcome::Skipped)
            }
            Err(error) => {
                let delay = kimi::next_retry_delay(self.retry.map(|(delay, _)| delay), self.poll_ms);
                // A second short, so that a poll just before the end still asks.
                self.retry = Some((delay, context.clock.now_ms() + delay - 1_000));
                Err(error)
            }
        }
    }
}

impl Antigravity {
    async fn turn(&mut self, context: &Context, previous: Option<&Object>, started: i64) -> Turn {
        if !self.enabled {
            return Ok(Outcome::Skipped);
        }
        let last = snapshot::provider(previous, "antigravity");
        if !is_due(&last, started, self.poll_ms) {
            return Ok(Outcome::Kept(last));
        }
        match antigravity::read(context, self.discovery.as_deref()).await {
            Ok(reading) => Ok(Outcome::Read(reading)),
            // Never seen and not running: probably not installed.
            Err(error)
                if error.is(antigravity::NOT_RUNNING)
                    && previous.is_none_or(|previous| js::property(previous, "antigravity").is_none()) =>
            {
                if !std::mem::replace(&mut self.absence_logged, true) {
                    context.log.failure("antigravity_provider_disabled", Some("antigravity"), &error).await;
                }
                Ok(Outcome::Skipped)
            }
            Err(error) => Err(error),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn a_provider_is_due_after_its_interval_or_a_planned_retry() {
        let start = js::parse_date("2027-01-01T00:00:00Z").unwrap();
        let due = |provider: Value, after_ms: i64| is_due(provider.as_object().unwrap(), start + after_ms, 300_000);
        let fetched = json!({ "fetchedAt": "2027-01-01T00:00:00Z" });
        assert!(!due(fetched.clone(), 299_999));
        assert!(due(fetched, 300_000));
        assert!(due(json!({}), 0));
        assert!(due(json!({ "fetchedAt": "never" }), 0));
        let retry =
            |delay: i64| json!({ "fetchedAt": "2026-01-01T00:00:00Z", "lastAttemptAt": "2027-01-01T00:00:00Z", "_retryDelayMs": delay });
        assert!(!due(retry(30_000), 29_999));
        assert!(due(retry(30_000), 30_000));
        assert!(!due(retry(5), 999));
        assert!(due(retry(900_000), 300_000));
    }
}
