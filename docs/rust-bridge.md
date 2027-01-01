# The Rust usage bridge

`bridge/` is the program that reads the providers and serves `/usage.json` and the
monitor's pages on `127.0.0.1:17777`. It replaces `codex-usage-bridge.js`, which stays in
the repository as the reference for the comparison tests, for the page preview, and for
going back. An installation runs one of the two, never both.

Node.js is no longer needed to run Model Monitor. It is still needed to develop it: the
JavaScript tests, the page preview and the benchmark use it.

## What stayed the same

The rewrite was held to the code and its tests, item by item:

| Area | Contract |
|---|---|
| Arguments | `--once`, `--output`, `--log`, `--poll-ms`, `--claude-poll-ms`, `--antigravity-poll-ms`, `--no-antigravity`, `--credentials`, `--claude-usage-cache`, `--kimi-credentials`, `--request-timeout-ms`, with the same minimums. Numbers are read as `parseInt` does. Anything else is refused with exit code 1. |
| Environment | `CLAUDE_CREDENTIALS_PATH`, `CLAUDE_USAGE_CACHE_PATH` (`0` turns it off), `CLAUDE_MODEL`, `KIMI_CREDENTIALS_PATH`, `ANTIGRAVITY_ENABLED`, `ANTIGRAVITY_POLL_MS`, `CODEX_COMMAND`, `LOCALAPPDATA`, `APPDATA`. Empty counts as unset. |
| Files | `usage.json`, `bridge.log` (256 KiB and one backup), `bridge.lock`, `bridge.pid` in the same folders and formats. Each bridge carries on from the other's snapshot and respects its lock. |
| `--once` | One line of JSON, the private snapshot, and exit code 0 when every provider in use answers. Otherwise nothing on stdout, the reason on stderr, a failed snapshot on disk, and exit code 1. |
| Daemon | Exit code 0 on SIGTERM and SIGINT, and when another bridge holds the lock; 1 when the port is taken. |
| Polling | Codex and Kimi every 30 s, Claude and Antigravity every 5 min; Claude's, Fable's, Kimi's and the Codex session's own backoff. |
| HTTP | Paths, methods, Host and Origin checks, CORS, CSP, caching, types and error bodies. |

## Where the two differ on purpose

Each of these has a test, most of them in `test/bridge-parity.test.js` under "intended
difference".

- **No quotes of what could not be parsed.** A JSON error of Node.js quotes its input, so
  a damaged login or an unexpected response left a fragment of itself in `bridge.log`,
  although `SECURITY.md` says that response bodies are not logged. The messages are fixed
  texts now.
- **Times are ISO 8601.** Node.js also takes `2027 (any text)` for a date, and passed such
  a text from a damaged file on to `/usage.json`. Anything but ISO 8601 is left out.
- **A rotated Kimi login keeps its permissions.** It was rewritten with the default ones,
  which made a file of mode 0600 readable for everybody. It is also flushed to the disk,
  and a login that the Kimi CLI rotated during the request is not overwritten.
- **Stopping is not a failure.** The Node.js bridge finished the poll it was in, for up to
  15 s, and wrote Codex down as failed because it had just ended it. Now the port is free
  at once and the last snapshot stays. Only a Kimi login on its way to the disk is waited
  for, and a second signal ends that wait too.
- **What Codex started ends with it.** On macOS the app-server has a process group of its
  own. The group is asked to stop, and forced after two seconds, also when the app-server
  itself has died before.
- **One winner at the start.** Bridges that find the same stale lock at the same moment
  decide one after the other, through a system lock on `bridge.lock.guard`. That empty
  file stays in the data folder. A bridge gives back only a lock that is still its own.
- **The pages are in the program.** There is no `monitor` folder beside it, so "Monitor
  assets unavailable" cannot happen any more.
- **Redirects are not followed.** A provider that redirects counts as failed, and a login
  goes to no address but the provider's own.
- **Failures Node.js ended on.** `null` as a line from the app-server, or writing to one
  that had closed its input, ended the whole bridge. Now they end the session, which is
  started again.

Two things follow from leaving Node.js, and have no test:

- `NODE_EXTRA_CA_CERTS`, `NODE_USE_ENV_PROXY` and `NODE_OPTIONS` have no effect. As
  before, providers are checked against Mozilla's list of authorities and not the
  system's. Behind a proxy that replaces certificates this bridge cannot connect.
- Requests say `User-Agent: model-monitor-bridge/<version>`, where Node.js said `node`.

New arguments: `--port` chooses another port on 127.0.0.1, for tests; `--exit-with-parent`
ends the bridge when its stdin closes. The macOS app passes the second one, in place of
`macos/exit-with-parent.js`.

## Codex without Node.js

The bridge starts `codex app-server --stdio`. Whether that needs Node.js depends on how
Codex was installed:

- The standalone installer and Homebrew provide a native program.
- The npm package on Windows has the native program inside it, and the bridge starts that
  one directly.
- The npm package on macOS starts through a script, which needs `node` on the PATH. So
  does `CODEX_COMMAND` when it names a `.js` file.

## Layout

| Module | |
|---|---|
| `daemon.rs` | Loop, signals, supervision, shutdown, and waits that end on time after the computer slept |
| `refresh.rs` | One poll: who is due, and what their answers amount to |
| `providers/` | One module per provider |
| `snapshot.rs` | The private snapshot (open JSON) and the public one (types, so that nothing else can be served) |
| `server.rs`, `http_client.rs` | HTTP in and out |
| `lock.rs`, `storage.rs`, `process.rs` | Files and processes |
| `diagnostics.rs` | The redacted log |
| `js.rs` | The JavaScript rules for numbers, dates and text that readings depend on |

`examples/` holds programs for tests only: a stand-in for the Codex CLI, the bridge with
stand-in providers, and the sampler of the benchmark. The installed program has no switch
that sends a login anywhere else.

## Building and testing

The Rust version is pinned in `bridge/rust-toolchain.toml`. Without Rust on the machine,
`RUST_BOOTSTRAP=1` makes `scripts/cargo.sh` and `scripts/cargo.ps1` download it into
`.tools/rust`, checked against a pinned checksum. On Windows the Visual Studio C++ build
tools are needed as well:

```powershell
winget install Microsoft.VisualStudio.2022.BuildTools --override "--wait --passive --add Microsoft.VisualStudio.Workload.VCTools --includeRecommended"
```

| Command | |
|---|---|
| `npm run bridge:check` | Format, Clippy, unit tests, and the test programs |
| `npm test` | Everything in `test/`, among it the comparison with the Node.js bridge and the tests of the program itself |
| `npm run mac:test-app` | The built app from start to quit, beside an installed one |
| `npm run bridge:check-windows` | On Windows: hidden start, upgrade, ownership, locks and the way back, with a task and a port of its own. Build the programs first: `pwsh -File scripts/cargo.ps1 build --release --locked --bins --examples` |
| `npm run bridge:benchmark` | Node.js against Rust on a Mac; see the script for its options |

The comparison sets the clock of both bridges, so nothing in it has to be normalized but
the order of log lines and of requests made at the same time. It covers no live provider.

## Upgrade

**macOS.** Keep a copy of the installed app first, then install:

```sh
ditto "/Applications/Model Monitor.app" "$HOME/Model Monitor (Node.js).app"
npm run mac:install
```

**Windows.** `npm run monitor:install`. The scheduled task keeps its name, triggers and
settings, and runs `model-monitor-bridge.exe` in the same folder from then on. Arguments
that were added to the task by hand are carried over. `codex-usage-bridge.js` and its
`monitor` folder stay where they are, for the way back. If the new bridge does not answer,
the installer restores the old one by itself.

## Rollback

Both bridges read the same data, so nothing has to be converted either way.

**macOS.** Quit Model Monitor from its menu, then:

```sh
rm -r "/Applications/Model Monitor.app"
ditto "$HOME/Model Monitor (Node.js).app" "/Applications/Model Monitor.app"
open "/Applications/Model Monitor.app"
```

Without a copy, build the last version with the Node.js bridge, commit `a6a0fcc`:

```sh
git worktree add ../model-monitor-node a6a0fcc
bash ../model-monitor-node/macos/build.sh --install
```

**Windows.** `pwsh -File restore-monitor.ps1`. It stops the bridge of this installation and
no other process, puts back the files and both task definitions from the backup, and
starts the old bridge. Each run goes back one installation.
