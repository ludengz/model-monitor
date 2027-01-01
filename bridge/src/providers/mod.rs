//! One module per provider: how it is asked, and how its answer becomes a reading.

pub mod antigravity;
pub mod claude;
pub mod codex;
pub mod kimi;

use crate::clock::Clock;
use crate::diagnostics::Log;
use crate::error::BridgeError;
use crate::http_client::{Client, Endpoints, Failure};

pub const FIVE_HOUR_MINUTES: i64 = 300;
pub const WEEK_MINUTES: i64 = 7 * 24 * 60;

/// What every provider needs.
#[derive(Clone)]
pub struct Context {
    pub client: Client,
    pub endpoints: Endpoints,
    pub clock: Clock,
    pub log: Log,
}

/// An answer whose body did not arrive whole.
fn body_failed(failure: &Failure, what: &str) -> BridgeError {
    match failure {
        Failure::TooLarge => BridgeError::new(format!("{what} exceeded the size limit")),
        Failure::Timeout => BridgeError::timeout(),
        Failure::Connect(_) | Failure::Broken => BridgeError::new("terminated"),
    }
}

/// A request without an answer, worded as the Node.js bridge words it. The log says no
/// more than that the provider could not be reached.
fn request_failed(failure: &Failure) -> BridgeError {
    match failure {
        Failure::Timeout => BridgeError::timeout(),
        Failure::Connect(_) | Failure::Broken | Failure::TooLarge => BridgeError { transient: true, ..BridgeError::new("fetch failed") },
    }
}
