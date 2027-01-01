//! The lock file that keeps two bridges from sharing one data folder. The Node.js bridge
//! reads and writes the same file, so the two keep each other out as well.

use std::fs;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

use serde_json::{Value, json};

use crate::error::{ALREADY_RUNNING, BridgeError};
use crate::js;
use crate::process::Identity;
use crate::storage::read_text;

/// The holder touches the file at least every 30 seconds. Where it cannot be told which
/// process has the id, a file left alone for this long is out of use.
const UNVERIFIED_TTL_MS: i64 = 2 * 60_000;
/// Start times of one process, taken in two ways, differ by less than this.
const SAME_START_MS: i64 = 5_000;
/// A file without an owner this soon after it was made is still being written.
const BEING_WRITTEN_MS: i64 = 2_000;

#[derive(Debug)]
pub struct Lock {
    path: PathBuf,
    pid_path: PathBuf,
}

/// Who the lock file says holds it.
#[derive(Debug, PartialEq)]
struct Owner {
    pid: u32,
    /// `None` when the file does not say; a time that cannot be read is `Some(None)`.
    started_at: Option<Option<i64>>,
    modified_ms: i64,
}

fn milliseconds(time: io::Result<SystemTime>) -> Option<i64> {
    let since = time.ok()?.duration_since(SystemTime::UNIX_EPOCH).ok()?;
    i64::try_from(since.as_millis()).ok()
}

/// Older bridges wrote only a process id; such a file is dated by its creation.
fn parse_owner(text: &str, created_ms: Option<i64>, modified_ms: i64) -> Option<Owner> {
    let pid = |number: f64| {
        #[allow(clippy::cast_possible_truncation, clippy::cast_sign_loss)]
        (number.fract() == 0.0 && number > 0.0 && number <= f64::from(u32::MAX)).then_some(number as u32)
    };
    let legacy = |number: f64| pid(number).map(|pid| Owner { pid, started_at: created_ms.map(Some), modified_ms });
    match serde_json::from_str::<Value>(text) {
        Ok(Value::Number(number)) => legacy(number.as_f64()?),
        Ok(Value::Object(owner)) => Some(Owner {
            pid: pid(js::number(owner.get("pid"))?)?,
            started_at: js::property(&owner, "startedAt").map(|started| js::date_of(Some(started))),
            modified_ms,
        }),
        Ok(_) => None,
        Err(_) => legacy(js::parse_int(text)?),
    }
}

/// Whether the process with the owner's id is the owner, and not a later one that was
/// given the same id.
fn is_held(owner: &Owner, identity: Option<&Identity>, now_ms: i64) -> bool {
    match identity {
        None => false,
        Some(Identity::Unverified) => now_ms - owner.modified_ms < UNVERIFIED_TTL_MS,
        Some(Identity::Started(started)) => match owner.started_at {
            Some(Some(expected)) => (expected - started).abs() < SAME_START_MS,
            _ => true,
        },
    }
}

impl Lock {
    /// Takes the lock for this process, from a bridge that is gone if need be.
    pub fn acquire(folder: &Path, started_ms: i64) -> Result<Self, BridgeError> {
        Self::acquire_as(folder, std::process::id(), started_ms, &crate::process::identify)
    }

    fn acquire_as(folder: &Path, pid: u32, started_ms: i64, identify: &dyn Fn(u32) -> Option<Identity>) -> Result<Self, BridgeError> {
        let path = folder.join("bridge.lock");
        fs::create_dir_all(folder).map_err(|error| BridgeError::file(&error, "mkdir", folder))?;
        // Two bridges that find the same stale file must not both take its place: the
        // second would remove the first one's new lock. This lock is the system's, is
        // held only for as long as it takes to decide, and ends with the process.
        let guard_path = folder.join("bridge.lock.guard");
        let guard = fs::OpenOptions::new().create(true).write(true).truncate(false).open(&guard_path);
        let guard = guard.map_err(|error| BridgeError::file(&error, "open", &guard_path))?;
        guard.lock().map_err(|error| BridgeError::file(&error, "lock", &guard_path))?;

        let script = std::env::current_exe().unwrap_or_default();
        let owner = json!({ "pid": pid, "startedAt": js::iso(started_ms), "scriptPath": script.to_string_lossy() });
        // A bridge that does not know the guard may come first a few times.
        for _ in 0..20 {
            match fs::OpenOptions::new().write(true).create_new(true).open(&path) {
                Ok(mut file) => {
                    file.write_all(owner.to_string().as_bytes()).map_err(|error| BridgeError::file(&error, "write", &path))?;
                    let pid_path = folder.join("bridge.pid");
                    fs::write(&pid_path, pid.to_string()).map_err(|error| BridgeError::file(&error, "open", &pid_path))?;
                    return Ok(Self { path, pid_path });
                }
                Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {}
                Err(error) => return Err(BridgeError::file(&error, "open", &path)),
            }
            let (Ok(text), Ok(metadata)) = (read_text(&path), fs::metadata(&path)) else {
                continue;
            };
            let now_ms = milliseconds(Ok(SystemTime::now())).unwrap_or_default();
            let modified_ms = milliseconds(metadata.modified()).unwrap_or_default();
            let owner = parse_owner(&text, milliseconds(metadata.created()), modified_ms);
            match owner {
                Some(owner) if is_held(&owner, identify(owner.pid).as_ref(), now_ms) => {
                    let message = format!("Codex usage bridge is already running (pid {})", owner.pid);
                    return Err(BridgeError::coded(ALREADY_RUNNING, message));
                }
                None if text.is_empty() && now_ms - modified_ms < BEING_WRITTEN_MS => {
                    std::thread::sleep(Duration::from_millis(100));
                }
                _ => {
                    let _ = fs::remove_file(&path);
                }
            }
        }
        Err(BridgeError::new("Could not acquire Codex usage bridge lock"))
    }

    fn is_ours(&self) -> bool {
        let pid = f64::from(std::process::id());
        read_text(&self.path)
            .ok()
            .and_then(|text| serde_json::from_str::<Value>(&text).ok())
            .is_some_and(|owner| js::number(owner.get("pid")) == Some(pid))
    }

    /// Shows that the holder is still at work.
    pub fn touch(path: &Path) {
        if let Ok(file) = fs::OpenOptions::new().write(true).open(path) {
            let _ = file.set_modified(SystemTime::now());
        }
    }

    pub fn path(&self) -> &Path {
        &self.path
    }
}

/// Gives the lock back, unless another bridge has taken it over in the meantime.
impl Drop for Lock {
    fn drop(&mut self) {
        if self.is_ours() {
            let _ = fs::remove_file(&self.pid_path);
            let _ = fs::remove_file(&self.path);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::storage::tests::Folder;

    const START: i64 = 1_800_000_000_000;

    fn acquire(folder: &Folder, pid: u32, identity: Option<Identity>) -> Result<Lock, BridgeError> {
        Lock::acquire_as(&folder.0, pid, START, &|_| identity.clone())
    }
    fn holder(folder: &Folder) -> u64 {
        serde_json::from_str::<Value>(&fs::read_to_string(folder.0.join("bridge.lock")).unwrap()).unwrap()["pid"].as_u64().unwrap()
    }
    fn leave_lock(folder: &Folder, text: &str) {
        fs::write(folder.0.join("bridge.lock"), text).unwrap();
    }

    #[test]
    fn a_lock_is_held_by_the_process_that_wrote_it_and_no_later_one() {
        let folder = Folder::new("lock-owner");
        leave_lock(&folder, &json!({ "pid": 42, "startedAt": js::iso(START), "scriptPath": "x" }).to_string());
        for identity in [Identity::Started(START), Identity::Started(START + 4_999), Identity::Unverified] {
            let error = acquire(&folder, 99, Some(identity)).unwrap_err();
            assert_eq!(error.message, "Codex usage bridge is already running (pid 42)");
            assert!(error.is_already_running());
        }
        // The same id, given to a process that started a minute later.
        let lock = acquire(&folder, 99, Some(Identity::Started(START + 60_000))).unwrap();
        assert_eq!(holder(&folder), 99);
        assert_eq!(fs::read_to_string(folder.0.join("bridge.pid")).unwrap(), "99");
        drop(lock);
    }

    #[test]
    fn a_lock_whose_process_is_gone_is_taken_over() {
        let folder = Folder::new("lock-gone");
        for text in [r#"{"pid":42}"#, "42", "42\n", "not an owner", r#"{"pid":-1}"#, "[]", "null"] {
            leave_lock(&folder, text);
            let _lock = acquire(&folder, 99, None).unwrap();
            assert_eq!(holder(&folder), 99, "{text}");
        }
    }

    #[test]
    fn a_lock_left_alone_is_stale_where_the_process_cannot_be_verified() {
        let folder = Folder::new("lock-stale");
        leave_lock(&folder, r#"{"pid":42}"#);
        let path = folder.0.join("bridge.lock");
        let age = |seconds| {
            let file = fs::OpenOptions::new().write(true).open(&path).unwrap();
            file.set_modified(SystemTime::now() - Duration::from_secs(seconds)).unwrap();
        };
        age(110);
        assert!(acquire(&folder, 99, Some(Identity::Unverified)).unwrap_err().is_already_running());
        age(600);
        Lock::touch(&path);
        assert!(acquire(&folder, 99, Some(Identity::Unverified)).unwrap_err().is_already_running());
        age(600);
        let _lock = acquire(&folder, 99, Some(Identity::Unverified)).unwrap();
        assert_eq!(holder(&folder), 99);
    }

    #[test]
    fn a_legacy_lock_is_dated_by_its_creation() {
        assert_eq!(parse_owner("42", Some(7), 9), Some(Owner { pid: 42, started_at: Some(Some(7)), modified_ms: 9 }));
        assert_eq!(parse_owner("42 left by hand", None, 9), Some(Owner { pid: 42, started_at: None, modified_ms: 9 }));
        let unreadable = parse_owner(r#"{"pid":42,"startedAt":"then"}"#, Some(7), 9).unwrap();
        assert!(is_held(&unreadable, Some(&Identity::Started(0)), 0));
    }

    #[test]
    fn a_lock_is_given_back_only_by_its_holder() {
        let folder = Folder::new("lock-release");
        let lock = acquire(&folder, std::process::id(), None).unwrap();
        drop(lock);
        assert_eq!(folder.names(), ["bridge.lock.guard"]);

        let lock = acquire(&folder, std::process::id(), None).unwrap();
        leave_lock(&folder, r#"{"pid":42}"#);
        drop(lock);
        assert_eq!(holder(&folder), 42);
    }

    #[test]
    fn of_many_bridges_started_over_one_stale_lock_a_single_one_gets_it() {
        let folder = Folder::new("lock-race");
        leave_lock(&folder, r#"{"pid":42}"#);
        let barrier = std::sync::Barrier::new(16);
        let won = std::thread::scope(|scope| {
            let threads: Vec<_> = (0..16)
                .map(|index| {
                    let (folder, barrier) = (&folder, &barrier);
                    scope.spawn(move || {
                        barrier.wait();
                        // 42 is gone; any other id is a bridge of this test.
                        let taken =
                            Lock::acquire_as(&folder.0, 1000 + index, START, &|pid| (pid != 42).then_some(Identity::Started(START)));
                        taken.map(std::mem::forget).is_ok()
                    })
                })
                .collect();
            threads.into_iter().map(|thread| thread.join().unwrap()).filter(|won| *won).count()
        });
        assert_eq!(won, 1);
    }
}
