//! A stand-in for the Codex CLI, for tests: `codex app-server --stdio` with an answer
//! read from files. It needs no runtime, so it also runs where there is no Node.js.
//!
//! FAKE_CODEX_RESULT names a file with the JSON result of `account/rateLimits/read`. It is
//! read for every request, so a test can change it. FAKE_CODEX_MODE names a file with one
//! word: how to behave from now on. FAKE_CODEX_TRACE names a file that gets a line for
//! every start, request and end: the event, the process, the time in microseconds and when
//! the process started. `fake-codex started <pid>` prints the last of these for a process
//! that is running, because the number of one that ended may be another's by then.

use std::io::{BufRead, Write};
use std::time::Duration;

use model_monitor_bridge::process::{Identity, identify};

/// In milliseconds since 1970, or 0 where the system does not say.
fn started(pid: u32) -> Option<i64> {
    identify(pid).map(|identity| match identity {
        Identity::Started(started) => started,
        Identity::Unverified => 0,
    })
}

fn read(variable: &str) -> String {
    std::env::var_os(variable).and_then(|path| std::fs::read_to_string(path).ok()).unwrap_or_default()
}

fn trace(event: &str) {
    if let Some(path) = std::env::var_os("FAKE_CODEX_TRACE") {
        let file = std::fs::OpenOptions::new().create(true).append(true).open(path);
        let now = std::time::SystemTime::UNIX_EPOCH.elapsed().unwrap_or_default().as_micros();
        let pid = std::process::id();
        let started = started(pid).unwrap_or_default();
        let _ = file.and_then(|mut file| writeln!(file, "{event} {pid} {now} {started}"));
    }
}

fn reply(text: &str) {
    let mut output = std::io::stdout().lock();
    let _ = output.write_all(text.as_bytes()).and_then(|()| output.flush());
}

// The grandchild is left behind on purpose: the test is about who ends it.
#[allow(clippy::zombie_processes)]
fn main() {
    let arguments: Vec<String> = std::env::args().skip(1).collect();
    if arguments == ["sleep"] {
        // The grandchild of the "tree" mode.
        trace("grandchild");
        std::thread::sleep(Duration::from_secs(60));
        return;
    }
    if let [command, pid] = arguments.as_slice()
        && command == "started"
    {
        if let Some(started) = started(pid.parse().expect("a process id")) {
            print!("{started}");
        }
        return;
    }
    assert_eq!(arguments, ["app-server", "--stdio"], "unexpected arguments");
    trace("start");
    let mode = || read("FAKE_CODEX_MODE").trim().to_owned();
    match mode().as_str() {
        "exit-at-start" => std::process::exit(3),
        "tree" | "silent-tree" => {
            let program = std::env::current_exe().expect("a path");
            std::process::Command::new(program).arg("sleep").stdin(std::process::Stdio::null()).spawn().expect("a grandchild");
        }
        "stderr" => eprint!("synthetic-secret-marker {}", "x".repeat(5000)),
        _ => {}
    }

    for line in std::io::stdin().lock().lines().map_while(Result::ok) {
        let message: serde_json::Value = serde_json::from_str(&line).expect("JSON");
        let method = message["method"].as_str().expect("a method");
        trace(method);
        let id = &message["id"];
        match (method, mode().as_str()) {
            ("initialized", _) => {}
            ("initialize", "silent-at-start" | "silent-tree") => {}
            ("initialize", _) => reply(&format!("{{\"id\":{id},\"result\":{{\"userAgent\":\"fake\"}}}}\n")),
            (_, "silent") => {}
            (_, "exit") => std::process::exit(7),
            (_, "orphan") => {
                // Gone itself, with a child left that does not stop when asked to and
                // holds on to stdout.
                let script = r#"trap '' TERM; echo "stubborn $$ 0" >> "$FAKE_CODEX_TRACE"; while :; do sleep 1; done"#;
                std::process::Command::new("sh").args(["-c", script]).stdin(std::process::Stdio::null()).spawn().expect("a grandchild");
                std::thread::sleep(Duration::from_millis(200));
                std::process::exit(7);
            }
            (_, "error") => {
                reply(&format!("{{\"id\":{id},\"error\":{{\"code\":-1,\"message\":\"not signed in, token=synthetic-secret-marker\"}}}}\n"))
            }
            (_, "garbage") => reply(&format!("not json\n\n{{\"id\":{id},\"resu\n")),
            (_, "truncated") => {
                reply(&format!("{{\"id\":{id},\"result\":{{"));
                std::process::exit(0);
            }
            (_, "oversized") => {
                for _ in 0..40 {
                    reply(&"x".repeat(64 * 1024));
                }
            }
            (_, mode) => {
                let result: serde_json::Value = serde_json::from_str(&read("FAKE_CODEX_RESULT")).unwrap_or_default();
                if let Some(delay) = mode.strip_prefix("slow-").and_then(|ms| ms.parse().ok()) {
                    std::thread::sleep(Duration::from_millis(delay));
                }
                if mode == "odd" {
                    reply("null\n5\n\"text\"\n[]\n{\"id\":null}\n{\"id\":\"1\"}\n");
                }
                // In two writes, after chatter and a notification, as a real one may.
                reply("warning: chatter\n{\"method\":\"account/rateLimits/updated\",\"params\":{}}\n");
                let text = format!("{{\"id\":{id},\"result\":{result}}}\n");
                let (start, rest) = text.split_at(text.len() / 2);
                reply(start);
                std::thread::sleep(Duration::from_millis(5));
                reply(rest);
            }
        }
    }
    trace("end-of-input");
}
