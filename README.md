# Model Monitor

**Keep your AI coding limits in view without leaving your editor.** Model Monitor puts Claude Code, OpenAI Codex, Kimi Code, and Google Antigravity usage on Windows: a glass card on the HYTE Y70 touch display, a live percentage in the taskbar, and a usage panel that tells you whether you are on pace to run out before the limit resets.

One glance tells you whether to keep going, switch tools, or save capacity for later.

```text
CLAUDE  7D  ████████████░░░░░░░░  58%   resets in 2d 4h    on pace for 81%
FABLE   7D  ██████░░░░░░░░░░░░░░  31%   resets in 2d 4h    on pace for 44%
CODEX   7D  ███████████████░░░░░  76%   resets in 1d 9h    runs out in 22h
```

It runs beside [HYTE Nexus 3](https://hellonexus.com/) as its own window and does not modify Nexus.

## Features

### The Y70 card

The window selects a Y70 by display identity, falling back to a tall secondary display on first launch. It stays above the Nexus panel without taking keyboard focus. Right-click the card or use the tray menu to select a display, unlock movement, reset position, reload, or exit. Drag the card after unlocking. A disconnected target hides the window until that display returns. Exiting from the tray stops it until the next login or manual launch; crashes receive up to three scheduled-task restarts.

The card shows Claude (with a weekly `FABLE` row when the plan has one) and Codex. Kimi is temporarily hidden while its subscription is inactive, and Antigravity is excluded from this display; both stay in the collected data. It uses a translucent dark glass card, bold Lexend type, white readings, and blue ten-cell terminal-style batteries (`[███░░░░░░░]`). Each cell represents approximately ten percentage points; the numeric percentage remains the precise display value. The card lays out only the periods that some provider reports: on plans without a 5-hour limit the weekly bar takes the whole row, with twenty cells of five points each and the forecast ("runs out in 1d 23h") beside the reset countdown. When only some providers lack a period, their cell reads "no 5H limit". From 90% a reading and its cells turn red, and a stale row says how old its last reading is ("STALE · 12m").

A transparent WebView2 surface and extended DWM glass frame reveal the live Nexus background while text stays opaque. The dark tint preserves contrast over animated backgrounds. Lexend is bundled from [Google Fonts](https://github.com/google/fonts/tree/main/ofl/lexend) under the included `monitor/fonts/OFL.txt` license. Fonts load locally, with no runtime external requests.

The compact layout is about 298 pixels high at a 634-pixel width; existing placement is compacted while preserving its bottom edge. Foreground and window-order notifications restore the monitor above overlapping topmost windows such as Nexus, with a 200 ms visibility check as a fallback. The correction uses `SWP_NOACTIVATE` and pauses while the monitor's own menu is open. If another window keeps putting itself back on top, the monitor yields after three immediate restores and retries five times a second, then once a second, instead of trading places with it hundreds of times a second.

### Taskbar number and usage panel

The tray icon shows a live percentage. By default it follows the limit most at risk: anything at 90% or more, then anything on pace to run out before it resets, then the highest usage. Its bar turns amber when the limit is ahead of pace, the tile turns red at 90%, and the number greys out when the reading is stale. Hover for a one-line summary per provider.

Left-click the icon, or launch Model Monitor again from the Start menu, to open the usage panel above the taskbar:

- **Pace tick.** Every ten-cell battery carries a tick at the share of its window that has elapsed. Spending evenly reaches 100% exactly at the reset, so cells past the tick (amber) are usage the window has not earned yet. The same tick appears on the Y70 card.
- **Forecast.** Each limit says where its current average rate lands by the reset ("on pace for 54%") or when it would run out first ("runs out in 18h 35m"). Forecasts start once 5% of the window has elapsed.
- **Pin.** Click any limit to keep it in the taskbar; click it again to return to Auto.
- **Used / Left** switches every number to remaining capacity: the taskbar icon, the panel, and the Y70 card, whose period labels then read "7D LEFT".
- **Alerts.** Notifications mark a change you can act on, each once per window: a limit of a day or longer on pace to run out well before its reset (at least half used, and empty a tenth of the window early), 90%, the limit, and the reset of a limit you had reached. Alerts that arrive together merge into one, clicking one opens the usage panel, and the alerted row glows on the Y70 card for ten seconds. The bell cycles through on, quiet (the glow without the notification), and off. Everything else stays ambient, in the icon's colour and on the card.
- **Reset time.** The summary at the top gives the reset on the local clock ("Resets Mon 10:13 PM"); hover a countdown in the list for the same.

Right-click the icon for the display settings menu; **Test notification** there shows whether Windows lets the alerts through. Windows 11 keys tray-icon visibility to the executable path, which changes with every installed release; the monitor carries your choice forward from the previous release and shows the icon by default. Hiding it in **Settings > Personalization > Taskbar** is respected.

## Prerequisites

- Windows 11 with PowerShell 7 (`pwsh`)
- Node.js 22.12 or newer on `PATH` (the background bridge runs under it)
- Microsoft Edge WebView2 Evergreen Runtime
- .NET 10 SDK, or let the build download a hash-verified project-local SDK into `.tools/`
- Claude Code installed, signed in, and able to make a request
- OpenAI Codex CLI installed through npm, signed in, and available to the current user
- Optional: Kimi Code CLI signed in (its credentials live in `~/.kimi-code/credentials/kimi-code.json`)
- Optional: Google Antigravity 2.x signed in and running
- For the card: a HYTE Y70 touch display. The tray number and usage panel work without one.

## Install

Open PowerShell 7:

```powershell
git clone https://github.com/ludengz/model-monitor.git
Set-Location .\model-monitor

npm run verify
npm run monitor:install
```

The installer builds a self-contained Windows x64 app, downloading a hash-verified .NET 10 SDK into `.tools/` if needed. It backs up the bridge, deploys the `/monitor` page, preserves an existing bridge task (or creates one), and creates a current-user `Model Monitor` logon task plus a Start menu shortcut. No administrator rights are required. If Nexus is running, its local API disables `Keep panel clear of other windows` so the independent window can coexist; the previous value is saved for rollback. Other Nexus settings and layouts are preserved.

Installed releases and rollback backups are retained under `%LOCALAPPDATA%\ModelMonitor`. Rollback does not delete files. The native app stores its separate browser profile and placement there, and `monitor.log` contains bounded host diagnostics. Installation retains the prior `window.json` alongside each rollback backup.

To update, pull and run `npm run monitor:install` again. To undo the installation:

```powershell
# Restore the preceding bridge/task configuration and Nexus coexistence setting:
pwsh -NoProfile -File .\restore-monitor.ps1
```

## How it works

```text
Claude credentials   Codex CLI login   Kimi credentials   Antigravity app
        |                    |                 |                  |
        v                    v                 v                  v
  Anthropic API       Codex app-server   Kimi usage API    local quota API
        \                    |                 /                  /
         +-------------------+----------------+------------------+
                                      |
                       background bridge (Node.js)
                 sanitized local snapshot, 127.0.0.1:17777
                                      |
              Model Monitor: Y70 card, tray icon, usage panel
```

The background bridge is the only component that reads Claude's and Kimi's local OAuth credentials. Codex authentication stays inside the installed Codex CLI. Antigravity authentication stays inside the running app; the bridge uses only its ephemeral local CSRF token in memory to call `RetrieveUserQuotaSummary` on `127.0.0.1`. The public snapshot contains percentages, reset times, provider freshness/status, and non-secret metadata—never tokens, PIDs, listener ports, or raw API responses. Providers refresh independently, so one unavailable source does not freeze the others: Codex and Kimi every 30 seconds, Claude and Antigravity every 5 minutes. The pages read the cached snapshot every ten seconds.

Kimi access tokens expire after 15 minutes, so the bridge refreshes them through the Kimi OAuth endpoint and atomically writes the rotated credentials back to the Kimi credentials file. If no Kimi credentials exist, Kimi is simply omitted. While Kimi keeps failing, for example with an inactive subscription, the bridge keeps its last reading and asks again on a doubling delay of up to ten minutes instead of every 30 seconds.

Antigravity exposes separate Gemini and Claude/GPT quota pools; the bridge keeps both in its sanitized snapshot. The values come from Google account-side quota state, so consumption by the same Google account on another PC is included. Antigravity must be running for a fresh reading; a prior successful value is retained and marked stale if the app later closes.

The HTTP server binds only to `127.0.0.1`, validates the loopback Host header, and accepts browser requests only from its own origin and the legacy Nexus 2 widget origin (`nexus-app://y70`). The card and panel are served from a fixed asset allowlist under a strict Content Security Policy, and the WebView2 host blocks external navigation, network origins, downloads, new windows, permissions, and developer tools. The monitor shows provider-specific freshness, retains stale readings during outages, and keeps missing windows blank.

## Development

```powershell
npm run verify          # syntax, PowerShell parse check, tests, public-safety scan
npm run monitor:build   # self-contained host build plus placement tests

# Preview the pages against the running bridge snapshot without replacing it:
npm run monitor:preview
# Open http://127.0.0.1:17778/monitor (the card) or /monitor/tray (the usage panel) in a browser.
# Or preview with synthetic usage: weekly, busy, calm, stale, or waiting.
npm run monitor:preview -- busy
```

The placement checks cover portrait screens, negative screen origins, and topology changes. For visual checks, launch `ModelMonitor.exe --diagnostics <directory> --exit-after 25`; it writes a widget screenshot, a composed screenshot cropped to its visible window, and layout/input diagnostics without opening developer tools. The composed image verifies desktop translucency that a WebView-only capture cannot show.

The Windows layer regression can be run against a live monitor instance:

```powershell
$monitorProcessId = (Get-Process ModelMonitor | Select-Object -First 1).Id
.\.tools\dotnet\dotnet.exe run --project test/window-layer/WindowLayerTests.csproj -c Release -- $monitorProcessId
```

It promotes an overlapping topmost test window five times, then verifies that the monitor returns above it without stealing focus. The fixture closes after the test. Physical touch and sleep/wake behavior require testing on the target hardware.

## Support status and limitations

This is a small, best-effort community utility, not a supported HYTE, Anthropic, OpenAI, Moonshot AI, or Google product.

- It targets Windows 11 x64.
- Claude usage is obtained by making a minimal authenticated Anthropic API request every five minutes and reading its rate-limit headers.
- Codex usage depends on the installed CLI's `app-server` rate-limit response.
- Kimi usage is read from the dedicated `GET /coding/v1/usages` endpoint. The bridge and a running Kimi CLI both rotate the same OAuth refresh token; a lost rotation race can require signing in to the Kimi CLI again.
- Antigravity usage is read from the running app's internal loopback `RetrieveUserQuotaSummary` API every five minutes. The protocol is not a documented public Google API and may change with Antigravity updates. Its self-signed TLS certificate is accepted only on dynamically discovered `127.0.0.1` listeners. Set `ANTIGRAVITY_ENABLED=0` to disable this provider.
- Usage categories, windows, or authentication formats may change upstream.
- Port `17777` must be available on loopback.
- The default Claude probe model can be overridden with `CLAUDE_MODEL` if Anthropic retires the pinned snapshot.

The hidden bridge task writes sanitized, size-bounded diagnostics to `%LOCALAPPDATA%\ClaudeUsageHwinfoBridge\bridge.log` and keeps one rotated `bridge.log.1`. A failure that repeats on every poll is written once an hour, with a `repeated` count of the polls in between, so one unavailable provider cannot push everything else out of the log. Response bodies and Codex child-process stderr contents are never logged; only stderr byte-count metadata is retained. Known token and absolute-path patterns are also redacted before messages are written. The bridge's task, script, and data directory keep the names they had when it was part of an earlier HYTE Nexus 2 widget, so existing installations upgrade in place.

## Security

The intentional trust boundary is narrow: credentials and ephemeral Antigravity session material stay in the background process, sanitized usage data is available on loopback, and only that data reaches the monitor pages. See [`SECURITY.md`](SECURITY.md) for details and for reporting a vulnerability privately.

Do not commit generated snapshots, credentials, or diagnostic output containing personal information.

## Trademarks

This project is independent and is not affiliated with, endorsed by, or supported by HYTE, Anthropic, OpenAI, Moonshot AI, or Google. HYTE, Nexus, Claude, Claude Code, OpenAI, Codex, Kimi, Google, Gemini, and Antigravity are trademarks of their respective owners.

## License

MIT License. See [`LICENSE`](LICENSE). Copyright (c) 2026 ludengz.
