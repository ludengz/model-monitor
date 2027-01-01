//! Files: written whole or not at all, and read away from the async thread.

use std::fs;
use std::io::{self, Write};
use std::path::{Path, PathBuf};

use serde_json::{Map, Value};

use crate::error::BridgeError;

/// Runs file access on a thread that may block.
pub async fn blocking<T: Send + 'static>(work: impl FnOnce() -> T + Send + 'static) -> T {
    match tokio::task::spawn_blocking(work).await {
        Ok(value) => value,
        Err(error) => std::panic::resume_unwind(error.into_panic()),
    }
}

/// A text file the way JavaScript reads one: bytes that are not UTF-8 become U+FFFD.
pub fn read_text(path: &Path) -> io::Result<String> {
    fs::read(path).map(|bytes| match String::from_utf8(bytes) {
        Ok(text) => text,
        Err(error) => String::from_utf8_lossy(error.as_bytes()).into_owned(),
    })
}

/// What may be lost if the power fails just after a write.
#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Durability {
    /// A snapshot: the next poll writes another.
    Snapshot,
    /// A login, whose previous token the server no longer takes. It is flushed to the
    /// disk, and the file keeps its permissions (only the owner's, if it is new).
    Login,
}

/// Replaces a JSON file through a temporary one beside it, so that a reader, or a crash,
/// finds either the old file or the new one.
pub fn write_json(path: &Path, value: &Value, durability: Durability, now_ms: i64) -> Result<(), BridgeError> {
    let mut name = path.as_os_str().to_owned();
    name.push(format!(".{}.{now_ms}.tmp", std::process::id()));
    let temporary = PathBuf::from(name);
    let mut text = serde_json::to_string_pretty(value).map_err(|error| BridgeError::new(error.to_string()))?;
    text.push('\n');

    if let Some(folder) = path.parent() {
        fs::create_dir_all(folder).map_err(|error| BridgeError::file(&error, "mkdir", folder))?;
    }
    let written = write_new(&temporary, path, text.as_bytes(), durability)
        .map_err(|error| BridgeError::file(&error, "open", &temporary))
        .and_then(|()| replace(&temporary, path).map_err(|error| BridgeError::file(&error, "rename", path)));
    if written.is_err() {
        let _ = fs::remove_file(&temporary);
    }
    written
}

fn write_new(temporary: &Path, target: &Path, bytes: &[u8], durability: Durability) -> io::Result<()> {
    let mut options = fs::OpenOptions::new();
    options.write(true).create(true).truncate(true);
    #[cfg(unix)]
    if durability == Durability::Login {
        use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
        options.mode(fs::metadata(target).map_or(0o600, |existing| existing.permissions().mode() & 0o777));
    }
    #[cfg(not(unix))]
    let _ = target;
    let mut file = options.open(temporary)?;
    file.write_all(bytes)?;
    if durability == Durability::Login { file.sync_all() } else { Ok(()) }
}

/// Windows refuses to replace a file while another process has it open, which a reader
/// or a virus scanner has for a moment.
fn replace(from: &Path, to: &Path) -> io::Result<()> {
    const ACCESS_DENIED: i32 = 5;
    const SHARING_VIOLATION: i32 = 32;
    let mut attempts = if cfg!(windows) { 5 } else { 1 };
    loop {
        attempts -= 1;
        match fs::rename(from, to) {
            Err(error) if attempts > 0 && matches!(error.raw_os_error(), Some(ACCESS_DENIED | SHARING_VIOLATION)) => {
                std::thread::sleep(std::time::Duration::from_millis(50));
            }
            result => return result,
        }
    }
}

/// The snapshot an earlier run left, if it is one this version can carry on from.
pub fn read_previous(path: &Path) -> Option<Map<String, Value>> {
    let text = read_text(path).ok()?;
    match serde_json::from_str(&text) {
        Ok(Value::Object(snapshot)) if crate::snapshot::is_current(&snapshot) => Some(snapshot),
        _ => None,
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use serde_json::json;

    /// A folder that goes away with the test.
    pub(crate) struct Folder(pub PathBuf);
    impl Folder {
        pub(crate) fn new(name: &str) -> Self {
            let path = std::env::temp_dir().join(format!("bridge-{name}-{}", std::process::id()));
            let _ = fs::remove_dir_all(&path);
            fs::create_dir_all(&path).unwrap();
            Self(path)
        }
        pub(crate) fn names(&self) -> Vec<String> {
            let mut names: Vec<_> = fs::read_dir(&self.0).unwrap().map(|entry| entry.unwrap().file_name().into_string().unwrap()).collect();
            names.sort();
            names
        }
    }
    impl Drop for Folder {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn a_json_file_is_replaced_whole_and_leaves_nothing_behind() {
        let folder = Folder::new("write");
        let path = folder.0.join("made").join("usage.json");
        write_json(&path, &json!({"a": 1, "list": []}), Durability::Snapshot, 1).unwrap();
        write_json(&path, &json!({"a": 2}), Durability::Snapshot, 1).unwrap();
        assert_eq!(fs::read_to_string(&path).unwrap(), "{\n  \"a\": 2\n}\n");
        assert_eq!(fs::read_dir(path.parent().unwrap()).unwrap().count(), 1);
    }

    #[test]
    fn a_write_that_fails_keeps_the_old_file() {
        let folder = Folder::new("write-fails");
        // A folder in the way: the temporary file is written and cannot take its place.
        let path = folder.0.join("usage.json");
        fs::create_dir(&path).unwrap();
        fs::write(path.join("keep"), "old").unwrap();
        assert!(write_json(&path, &json!({}), Durability::Snapshot, 1).is_err());
        assert_eq!(folder.names(), ["usage.json"]);
        assert_eq!(fs::read_to_string(path.join("keep")).unwrap(), "old");
    }

    #[test]
    fn half_a_temporary_file_from_a_crash_is_never_read() {
        let folder = Folder::new("interrupted");
        let path = folder.0.join("usage.json");
        write_json(&path, &json!({"schemaVersion": 1, "status": "ok"}), Durability::Snapshot, 1).unwrap();
        fs::write(folder.0.join("usage.json.999.1.tmp"), "{\"schemaVersion\":").unwrap();
        assert_eq!(read_previous(&path).unwrap()["status"], "ok");
        fs::write(&path, "{\"schemaVersion\":1,\"sta").unwrap();
        assert_eq!(read_previous(&path), None);
        fs::write(&path, "{\"schemaVersion\":2}").unwrap();
        assert_eq!(read_previous(&path), None);
    }

    #[cfg(unix)]
    #[test]
    fn a_login_keeps_its_permissions() {
        use std::os::unix::fs::PermissionsExt;
        let folder = Folder::new("login");
        let path = folder.0.join("login.json");
        let mode = |path: &Path| fs::metadata(path).unwrap().permissions().mode() & 0o777;
        write_json(&path, &json!({}), Durability::Login, 1).unwrap();
        assert_eq!(mode(&path), 0o600);
        fs::set_permissions(&path, fs::Permissions::from_mode(0o640)).unwrap();
        write_json(&path, &json!({"a": 1}), Durability::Login, 1).unwrap();
        assert_eq!(mode(&path), 0o640);
    }
}
