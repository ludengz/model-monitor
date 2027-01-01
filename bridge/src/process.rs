//! Other processes: whether one is running, since when, and how to end one with all it
//! started.

use std::time::Duration;

use tokio::process::{Child, Command};

/// What can be said about the process that wrote a lock file.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Identity {
    /// A process has this id; whether it is the one that wrote the lock is not known.
    Unverified,
    /// When the process with this id started, in milliseconds since 1970.
    Started(i64),
}

/// The process with this id, or `None` when there is none.
#[cfg(unix)]
pub fn identify(pid: u32) -> Option<Identity> {
    let pid = rustix::process::Pid::from_raw(i32::try_from(pid).ok()?)?;
    rustix::process::test_kill_process(pid).ok().map(|()| Identity::Unverified)
}

#[cfg(windows)]
pub fn identify(pid: u32) -> Option<Identity> {
    use windows_sys::Win32::Foundation::{CloseHandle, FILETIME, STILL_ACTIVE};
    use windows_sys::Win32::System::Threading::{GetExitCodeProcess, GetProcessTimes, OpenProcess, PROCESS_QUERY_LIMITED_INFORMATION};

    /// Between 1601, where Windows starts counting, and 1970.
    const EPOCH_DIFFERENCE_MS: i64 = 11_644_473_600_000;
    let zero = FILETIME { dwLowDateTime: 0, dwHighDateTime: 0 };
    let (mut created, mut exited, mut kernel, mut user) = (zero, zero, zero, zero);
    let mut exit_code = 0;
    // SAFETY: the handle is checked before use and closed once, and every pointer is to
    // a local that outlives the call.
    let (timed, asked) = unsafe {
        let handle = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
        if handle.is_null() {
            return None;
        }
        let timed = GetProcessTimes(handle, &raw mut created, &raw mut exited, &raw mut kernel, &raw mut user);
        let asked = GetExitCodeProcess(handle, &raw mut exit_code);
        CloseHandle(handle);
        (timed != 0, asked != 0)
    };
    if asked && exit_code != STILL_ACTIVE.cast_unsigned() {
        // Ended, and kept only by a handle somebody still holds.
        return None;
    }
    if !timed {
        return Some(Identity::Unverified);
    }
    let ticks = (i64::from(created.dwHighDateTime) << 32) | i64::from(created.dwLowDateTime);
    Some(Identity::Started(ticks / 10_000 - EPOCH_DIFFERENCE_MS))
}

/// Keeps a program from opening a console window of its own.
pub fn hide_window(command: &mut Command) {
    #[cfg(windows)]
    {
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        command.creation_flags(CREATE_NO_WINDOW);
    }
    #[cfg(not(windows))]
    let _ = command;
}

/// Puts a program in a process group of its own, so that [`end`] reaches what it starts.
pub fn lead_group(command: &mut Command) {
    #[cfg(unix)]
    command.process_group(0);
    #[cfg(not(unix))]
    let _ = command;
}

/// How long a program may take to stop when asked to.
const STOP_TIMEOUT: Duration = Duration::from_secs(2);

/// Ends a program started with [`lead_group`] and everything it started, and waits for
/// it: asked first, then forced. `pid` is the id it was given at the start. The program
/// may be gone already, and what it started may not be.
#[cfg(unix)]
pub async fn end(child: &mut Child, pid: u32) {
    use rustix::process::{Pid, Signal, kill_process_group, test_kill_process_group};

    // The system gives no process the number of a group that still has members.
    let Some(group) = i32::try_from(pid).ok().and_then(Pid::from_raw) else { return };
    let _ = kill_process_group(group, Signal::TERM);
    let stopped = async {
        let _ = child.wait().await;
        while test_kill_process_group(group).is_ok() {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    };
    if tokio::time::timeout(STOP_TIMEOUT, stopped).await.is_err() {
        let _ = kill_process_group(group, Signal::KILL);
        let _ = tokio::time::timeout(STOP_TIMEOUT, child.wait()).await;
    }
}

#[cfg(windows)]
pub async fn end(child: &mut Child, _pid: u32) {
    let Some(pid) = child.id() else { return };
    // A .cmd file and the npm entry point each run Codex as a child of their own.
    let mut taskkill = Command::new("taskkill.exe");
    taskkill.args(["/PID", &pid.to_string(), "/T", "/F"]).stdin(std::process::Stdio::null());
    taskkill.stdout(std::process::Stdio::null()).stderr(std::process::Stdio::null()).kill_on_drop(true);
    hide_window(&mut taskkill);
    let _ = tokio::time::timeout(STOP_TIMEOUT, taskkill.status()).await;
    let _ = child.start_kill();
    let _ = tokio::time::timeout(STOP_TIMEOUT, child.wait()).await;
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn this_process_is_running_and_an_ended_one_is_not() {
        let identity = identify(std::process::id()).unwrap();
        if cfg!(windows) {
            let Identity::Started(started) = identity else { panic!("{identity:?}") };
            let age = chrono::Utc::now().timestamp_millis() - started;
            assert!((0..600_000).contains(&age), "{age}");
        }
        let mut child = std::process::Command::new(if cfg!(windows) { "hostname" } else { "true" })
            .stdout(std::process::Stdio::null())
            .spawn()
            .unwrap();
        let pid = child.id();
        child.wait().unwrap();
        assert_eq!(identify(pid), None);
        assert_eq!(identify(0), None);
    }
}
