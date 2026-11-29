<img src="docs/images/icon.png" width="48" alt="">

# Model Monitor

Claude Code, Codex, Kimi and Antigravity usage limits in the Windows taskbar, with an optional card for the HYTE Y70 touch display.

<img src="docs/images/panel.png" width="300" alt="The usage panel: Claude weekly at 66% with a forecast, and a list of every limit">

It answers one question at a glance: will I run out before the limit resets?

## What it shows

- **Taskbar number.** The limit most at risk, as a live percentage. Amber when it is ahead of pace, red from 90%. Hover for a summary per provider.
- **Usage panel.** Click the tray icon. A forecast for every limit ("runs out in 1d 23h"), the reset on your local clock, Used / Left, and a click to pin a limit to the taskbar.
- **Pace.** The white tick on each bar marks how much of the window has passed. Spending evenly reaches 100% exactly at the reset, so amber cells past the tick are usage the window has not earned yet.
- **Alerts.** Only for a change you can act on, once per window: on pace to run out early, 90%, the limit, and the reset after a limit. The bell switches between on, quiet and off.

## Y70 card (optional)

<img src="docs/images/card.png" width="634" alt="The Y70 card: weekly usage for Claude 66%, Fable 65% and Codex 30%, each with a reset countdown and a forecast">

With a HYTE Y70 touch display connected, the same limits also appear on it as a glass card above HYTE Nexus 3. Nexus itself is not modified. In quiet alert mode, the alerted row glows on the card instead of a notification.

The card finds the Y70 by display identity, or else a tall secondary screen. Without either, it stays off. To move it or turn it off, right-click the tray icon and use Card display.

## Install

Requirements: Windows 11, PowerShell 7, Node.js 22.12+, and the WebView2 Runtime. Claude Code and the Codex CLI must be signed in. Kimi Code and Antigravity are optional.

```powershell
git clone https://github.com/ludengz/model-monitor.git
cd model-monitor
npm run verify
npm run monitor:install
```

The installer builds the app (it downloads a hash-checked .NET 10 SDK into `.tools/` if you do not have one), starts the background bridge, and adds a logon task and a Start menu shortcut. No admin rights are needed. If Nexus is running, the installer turns off its "Keep panel clear of other windows" option so the two windows can overlap.

To update, pull and run `npm run monitor:install` again. To undo, run `pwsh -File restore-monitor.ps1`. It puts back the previous bridge, tasks and Nexus option, and keeps every release and backup in `%LOCALAPPDATA%\ModelMonitor`.

## How it works

A background Node.js process, the bridge, reads each provider and serves a sanitized snapshot on `127.0.0.1:17777`. It is the only part that touches credentials. The panel and the card are WebView2 pages in a small WinForms host, and they only see percentages and reset times. The panel page keeps running while hidden and drives the tray icon and the alerts. The card only draws.

| Provider | Read from | Every |
|---|---|---|
| Claude | rate-limit headers of a minimal API request, plus `/api/oauth/usage` for the Fable weekly limit | 5 min |
| Codex | `codex app-server` | 30 s |
| Kimi | `GET /coding/v1/usages` | 30 s |
| Antigravity | the running app's local quota API | 5 min |

The panel and the card show Claude and Codex for now. Kimi and Antigravity are collected but hidden.

## Limitations

- Windows 11 x64 only. Developed and tested on one PC, which has a HYTE Y70 Touch with Nexus 3.
- The Claude usage endpoint and the Antigravity quota API are not documented and can change without notice.
- When Claude reaches a limit, its probe may get a 429 and the row would go stale instead of showing 100%. Not confirmed yet.
- The bridge and a running Kimi CLI rotate the same refresh token. If the CLI loses the race, it asks you to sign in again.
- Touch input and sleep/wake are tested by hand only.

## Development

```powershell
npm run verify                    # syntax, tests, public-safety scan
npm run monitor:build             # app build plus placement tests
npm run monitor:preview -- busy   # pages with synthetic data at http://127.0.0.1:17778/monitor
```

Preview scenarios are `weekly`, `busy`, `calm`, `stale` and `waiting`. Design notes and provider details are in [`CLAUDE.md`](CLAUDE.md). Security reports go through [`SECURITY.md`](SECURITY.md).

## License

MIT. Not affiliated with HYTE, Anthropic, OpenAI, Moonshot AI or Google. Their product names are trademarks of their owners.
