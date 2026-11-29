# Model Monitor

## What This Is

Model Monitor shows Claude Code, Codex, Kimi Code, and Google Antigravity usage windows on Windows: a live percentage in the taskbar tray and a usage panel with pace forecasts and alerts, plus an optional glass card for the HYTE Y70 touch display (beside HYTE Nexus 3, without modifying it). A background Node.js bridge holds every credential and publishes only a sanitized snapshot on loopback; the pages only render that snapshot.

## Architecture

```text
Claude credentials        Codex CLI login        Kimi credentials        Antigravity app
        |                       |                       |                        |
        v                       v                       v                        v
Anthropic API        codex app-server --stdio   Kimi /usages API       local quota API
        \                       |                       /                        /
         +----------------------+----------------------+-----------------------+
                                           |
                             codex-usage-bridge.js
                                           |
              sanitized snapshot + /monitor assets on 127.0.0.1:17777
                                           |
                  ModelMonitor.exe (WinForms + WebView2): Y70 card,
                  tray icon, and usage panel (/monitor, /monitor/tray)
```

The snapshot contains only display-safe usage metadata: percentages, reset timestamps, plan type, bucket labels, status, and fetch timestamps. Claude, Codex, Kimi, and Antigravity each carry independent `status`, `fetchedAt`, and public error fields so a single-provider failure does not freeze the healthy providers. The pages never read OAuth credentials or Antigravity session material, and never launch Codex.

## Install and lifecycle

`monitor/` is the page and `desktop/` the self-contained WinForms/WebView2 host. `install-monitor.ps1` builds the host (`scripts/build-monitor.ps1`, which can bootstrap a hash-verified .NET 10 SDK into `.tools/`), updates the bridge and serves `/monitor` on the same loopback origin, creates the bridge task if it does not exist, installs a current-user logon task, and saves rollback backups. It disables only Nexus's `panel.reserveMonitor` via the local preferences API for window coexistence. `restore-monitor.ps1` restores the previous runtime configuration without deleting retained files.

The monitor closes itself whenever a WebView2 process fails (a graphics driver reinstall triggers `GpuProcessExited`). Its task therefore has a one-minute watchdog trigger in addition to the logon trigger, and launches with `--auto`. A tray **Exit** writes `exited-session.txt` (the Windows logon session id) so automatic launches stay suppressed until the next sign-in; a manual Start-menu launch or a reinstall clears it. Both scripts disable the task before sending `--quit` so the watchdog cannot relaunch an old release mid-update.

**Legacy names.** The bridge began as part of a HYTE Nexus 2 renderer patch, and an existing installation upgrades in place only while the names stay the same: the script is still `codex-usage-bridge.js`, its scheduled task is `Claude Usage HWiNFO Codex Bridge`, and its data and log live in `%LOCALAPPDATA%\ClaudeUsageHwinfoBridge`. The bridge still accepts the legacy `nexus-app://y70` origin. Do not rename these without a migration in both scripts.

**Tray icon and usage panel.** `monitor/model.js` holds all usage logic (pace, forecast, which limit the tray shows, tooltip, alert dedupe, preferences) and is unit tested. The usage panel page (`tray.js`) is the core: the host loads it hidden at startup and keeps it loaded, and it refreshes every 10 s whether shown or not, posts `{type:"tray"}` and `{type:"alert"}` web messages, and draws only while shown. `takeAlerts` records an alert in `localStorage` before it is posted. The host only validates and draws the messages. WebView2 does not throttle the hidden page: with Runtime 158.0.4370.45 it fetched every 10 s for ten minutes hidden, after being shown once, with and without `--disable-background-timer-throttling` (measured with a request-logging proxy), so the environment passes no switch. Left click opens `TrayFlyout` (`desktop/TrayFlyout.cs`), the hidden-preloaded WebView2 on `/monitor/tray` that shares the browser process, uses system acrylic, and hides on deactivate. A manual second launch signals `Local\ModelMonitorShow-<hash>` to open it; `--auto` launches never do, so the watchdog cannot pop it up. Preferences (pinned limit, used/left, alerts) and alert dedupe keys live in the shared WebView2 profile's `localStorage`; the panel writes them and the card redraws on the `storage` event. `TrayPromotion` sets `IsPromoted` under `HKCU\Control Panel\NotifyIconSettings` for the new release's entry, copied from the previous release or 1, never overriding an explicit value, and re-adds the icon once so Explorer applies it without a sign-out. Both pages are served from the bridge asset allowlist.

**Card.** The Y70 card (`monitor.js`) is optional and only draws. It shows on a display found by identity (a name containing Y70 or an `HYT` id), else a tall secondary display, or the one picked under Card display in the tray menu; `ShowCard` in `window.json` turns it off (`--monitor off` for a test run). Without a target the main window is never shown (`SetVisibleCore` creates only its handle, which is all WebView2 needs), and the hidden card page neither polls nor draws. It glows the rows of new alerts from the `storage` event on the alert record (`alertedRows`).

**Card layout.** `columns()` keeps only the periods some row has a reading for; before any reading arrives it keeps the layout last shown (`modelMonitor.columns` in `localStorage`), so the card does not change shape at startup. With one period (plans without a 5-hour limit) the bar takes the whole row: twenty cells and the short forecast beside the reset countdown. `monitor.js` describes each row as plain data and rebuilds the DOM only when that description changes, not on every one-second tick. A stale row shows the age of its last reading (`staleAge`, rounded down). A period missing from a provider that reported its other one reads "no 5H limit"; a provider that has never been read reads "reading unavailable".

**Alerts.** `alertsDue` returns each notification once per window instance, keyed by the window's reset hour in `localStorage` (a key one hour either side counts as the same window, because a reset time that wobbles by a second across a half hour rounds to two hours): an early warning for windows of a day or longer on pace to run out at least a tenth of the window before the reset (mark `1`), 90% and 100%, and the reset of a window whose limit alert was shown (mark `0`, `level: "info"`, only within six hours of the reset). `prefs.alerts` is `true`, `"quiet"`, or `false`: quiet keeps the ten-second glow on the alerted card row and sends nothing to the host. The host merges alerts that arrive within a minute, uses the information icon when all are resets, and opens the usage panel when a notification is clicked. State stays ambient (tray tone, card colours); a notification is only for a change the user can act on.

**Z-order guard.** `TopmostGuard` restores the window above anything covering it, on foreground and reorder events and every 200 ms. After three restores in a burst it yields, allowing one every 200 ms and, past 25, one a second, until two seconds pass without a restore; two windows that both insist on the top otherwise trade places hundreds of times a second. `test/window-layer` checks that recovery still takes well under its 750 ms limit.

**Icons.** `desktop/IconArt.cs` draws both the brand icon (three meters, a pace tick, amber past it) and the live tray number (Bahnschrift digits fitted by digit metrics, a pace-toned bar, a red tile at 90%). `desktop/make-icon.ps1` compiles that same file with `Add-Type` to regenerate `desktop/ModelMonitor.ico`; rerun it after changing the artwork. WebView2 user-data paths must stay short: a data dir under the session temp folder exceeded `MAX_PATH` and the browser process exited at startup.

## Security boundary

- The bridge binds its HTTP server to `127.0.0.1`; it rejects non-loopback bind addresses, validates the loopback Host header, and accepts only the same origin or the legacy `nexus-app://y70` origin.
- `/monitor*` serves a fixed static asset allowlist and the bundled font; no general filesystem route is exposed. Public snapshot errors are fixed status codes; upstream filesystem, account, and app-server error text is never served.
- The pages run under a strict Content Security Policy: no inline script or style attributes (CSSOM is allowed). The WebView2 host blocks external navigation, network origins, downloads, new windows, permissions, host objects, and developer tools.
- Claude OAuth credentials are read only by the background bridge from the normal Claude Code credential location, or from `CLAUDE_CREDENTIALS_PATH` when explicitly configured.
- Codex usage is read through `codex app-server --stdio` using the existing Codex CLI login.
- Kimi OAuth credentials are read only by the background bridge from the normal Kimi Code credential location, or from `KIMI_CREDENTIALS_PATH` when explicitly configured; rotated tokens are written back atomically.
- Antigravity authentication remains inside the running app. The bridge reads only the app language server's ephemeral CSRF token and loopback listener ports from Windows process metadata, uses them only in memory for `127.0.0.1`, and never publishes or logs them.
- The installer uses the Nexus bearer credential in memory only for the local preferences API; it is not sent to the monitor, persisted, or logged.

## Provider findings

### Claude rate-limit headers

- **5-hour window**: `anthropic-ratelimit-unified-5h-utilization`
- **7-day window**: `anthropic-ratelimit-unified-7d-utilization`
- Reset timestamps are available in the corresponding `*-reset` headers.
- Plans without a 5-hour limit (Ultra) omit the whole `5h` header group and report `representative-claim: seven_day`. Each window is optional; the probe fails only when neither window is present.
- The bridge makes a minimal API request every 5 minutes to obtain these headers. Codex usage still refreshes every 30 seconds.
- **Fable weekly window**: the unified headers do not carry model-scoped limits. In the same 5-minute cycle the bridge also issues a read-only `GET https://api.anthropic.com/api/oauth/usage` (the endpoint behind Claude Code's `/usage`) and takes the `limits[]` entry with `kind: "weekly_scoped"` whose `scope.model.display_name` is Fable. It is published as `claude.fable.weekly` and rendered as a weekly-only `FABLE` row under Claude. This request is optional and shares a rate limit with Claude Code's own `/usage` polling, so 429s are common: a failure is logged as `claude_fable_unavailable`, keeps the last good window with its own `claude.fable.fetchedAt` (the row turns STALE after 6 minutes), and never degrades the Claude 5h/7d status. A failed Fable request is retried on its own between Claude probes, 30 s after the failure and then backing off to at most every 2 minutes; the retry touches only `claude.fable` and its private retry state (`_fableAttemptAt`, `_fableRetryDelayMs`, never published). A successful response without a Fable entry removes the row.
- **Shared usage cache**: the endpoint allows roughly one request per account every couple of minutes (a request 35 s after another client's success returned 429 with `retry-after: 0`), so a second poller such as a Claude Code status line wins almost every slot. The bridge reads that client's cached raw response from `CLAUDE_USAGE_CACHE_PATH` (default `~/.claude/.statusline-usage-cache.json`, `0` disables it, `--claude-usage-cache` overrides it) on every 30 s tick and dates it by the file's modification time, so the writer must replace the file only after a successful request. While the cache is under 5 minutes old it is authoritative for Fable and the bridge sends no Fable request; once it ages past that, the bridge's own request and backoff resume. A stale cache only replaces an older retained window.
- Open question: when Claude reaches a limit, the probe may answer 429, which `fetchClaudeRateLimits` treats as an error before reading headers. If so, the Claude row goes stale at the limit and the limit and reset alerts never fire for Claude.

### Kimi usage endpoint

- `GET https://api.kimi.com/coding/v1/usages` returns the rolling 300-minute (5-hour) window in `limits[]` and the 7-day weekly quota in `usage`, both with reset timestamps.
- The endpoint is read-only, so Kimi refreshes every 30 seconds alongside Codex without spending model tokens; the `/v1/messages` endpoint does not return rate-limit headers.
- Kimi access tokens expire after 15 minutes. The bridge refreshes them through `https://auth.kimi.com/api/oauth/token` with a form-encoded grant (the server rejects JSON bodies) once under 10 minutes remain — a roughly 5-minute rotation cycle — re-reading the credentials file first and atomically writing the rotated credentials back. A concurrent token rotation by a running kimi CLI can win the race; the worst case is a `/login` prompt in the CLI.
- When no Kimi credentials file exists, the provider is omitted from the snapshot instead of degrading the global status.
- While Kimi keeps failing, `refreshProviders` carries its last snapshot forward and asks again on a doubling delay: the next poll first, then up to 10 minutes (`options._kimiRetry`, never published). Every attempt can rotate the token that a running kimi CLI also rotates, and an inactive subscription fails the same way for weeks. A success or a bridge restart clears the delay.

### Google Antigravity quota API

- Antigravity 2.4.3 exposes `RetrieveUserQuotaSummary` through its local `language_server.exe`. This is an internal app API, not a documented public Google API.
- The bridge discovers the current dynamic loopback ports, accepts the self-signed certificate only on `127.0.0.1`, and refreshes every 5 minutes without sending a model prompt.
- The response is account-side quota state, so usage by the same Google account on other PCs is included.
- Gemini (`gemini-5h`, `gemini-weekly`) and third-party Claude/GPT (`3p-5h`, `3p-weekly`) pools are normalized separately. The card currently shows Claude and Codex only; Kimi and Antigravity stay in the snapshot.
- When Antigravity has never been observed and is not running, its row is omitted. After a successful reading, failures preserve the last good values and mark only Antigravity stale.

Background research: `docs/research/nexus-3-integration.md` (why a standalone window rather than a Nexus 3 widget) and `docs/research/antigravity-quota-api.md`.

## Files

| File | Purpose |
|------|---------|
| `codex-usage-bridge.js` | Fetches Claude, Codex, Kimi, and Antigravity usage, writes the sanitized snapshot, and serves it and the monitor assets on loopback |
| `monitor/model.js` | Shared usage logic for the Y70 card, tray icon, and usage panel |
| `monitor/tray.html`, `tray.css`, `tray.js` | Usage panel opened from the tray icon; runs hidden and drives the tray icon and alerts |
| `monitor/index.html`, `monitor.css`, `monitor.js` | The optional Y70 card |
| `desktop/Program.cs` | Host window, tray icon, notifications, placement, diagnostics |
| `desktop/TrayFlyout.cs`, `IconArt.cs`, `TopmostGuard.cs`, `GlassBackdrop.cs`, `Placement.cs` | Tray panel window, icon drawing, z-order guard, glass, display placement |
| `install-monitor.ps1`, `restore-monitor.ps1` | Install with rollback backups; restore the previous configuration |
| `scripts/build-monitor.ps1` | Publishes the self-contained host and runs the placement tests |
| `scripts/preview-monitor.js` | Serves the pages against the live snapshot or a synthetic one |
| `scripts/check-public-safety.js` | Fails on personal paths, credential literals, and device serials |
| `test/` | Node tests for the bridge, model, launcher, and scanner; `test/desktop` placement and `test/window-layer` z-order fixtures |

## Checks

- `npm run verify`: syntax checks, PowerShell parse check, `node --test`, and the public-safety scan. CI runs it on `windows-latest`.
- `npm run monitor:build`: host build plus placement tests.
- `npm run monitor:preview [-- weekly|busy|calm|stale|waiting]`: card at `http://127.0.0.1:17778/monitor`, panel at `/monitor/tray`.

## Caveats

- Claude Code and Codex must already be installed and authenticated for their respective usage sources. Kimi Code is optional. Antigravity rows appear only after the local app API returns quota data, and the Antigravity app must be running for fresh values.
- The bridge intentionally exposes its sanitized snapshot to local processes on the same Windows account. It never serves credentials or raw app-server responses.
- Sanitized diagnostics are written to a bounded `bridge.log` with one rotated backup under the bridge directory; Codex child-process stderr is represented only by byte-count metadata. `logBridgeError` writes an identical failure (same event, provider, code, and message) at most once an hour and puts the number skipped in the next line's `repeated` field. The record is kept in memory per log file. A provider that answers again writes `provider_recovered` with the count still pending, and its next failure is logged afresh.
- `CLAUDE_MODEL` can override the default pinned Haiku model without modifying the installed script.
- `ANTIGRAVITY_ENABLED=0` disables the provider. `ANTIGRAVITY_POLL_MS` changes its default five-minute interval but cannot be shorter than the base bridge poll.
- Antigravity's local protocol and schema are internal and may change with app updates; API failures retain the last sanitized value instead of falling back to credential or database scraping.
- Physical touch and sleep/wake behaviour need testing on the target hardware.
