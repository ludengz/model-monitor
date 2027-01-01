<img src="docs/images/icon.png" width="48" alt="">

# Model Monitor

Claude Code, Codex, Kimi and Antigravity usage limits in the Windows taskbar or the macOS menu bar, with an optional card for the HYTE Y70 touch display.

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

## macOS menu bar

<img src="docs/images/menubar.png" width="340" alt="The menu bar item reads 34 over a thin amber bar; below it, Claude, Fable and Codex limits, each with a bar, a reset time and a forecast">

On a Mac the same limits live in the menu bar, as one item no wider than an icon: the number over a thin bar with the pace tick.

- **Colour only when it matters.** Within pace, the item is drawn like every other menu bar icon. The bar turns amber when the limit is ahead of pace, and the number turns red from 90%.
- **Click for every limit.** Each row has the bar, the reset and the forecast. Click a row to keep that limit in the menu bar, as a small shape that holds what is left. Automatic goes back to the number of the one most at risk, and marks it with a dot.
- **Up to three limits at once.** Click more rows and the limits sit side by side, each filled with what is left, like water in a glass. It keeps the menu bar's own colour until 90% is used, and then turns red. Whether a limit is ahead of its pace is in the menu. When a reading changes, the water runs to its new level. Click a pinned row to take it out again.
- **Compact or full.** Pinned Limit Style chooses how they look. Compact is a small tile with a letter that fills from below: C for Claude, F for Fable, X for Codex, and 5 and 7 for two limits of one provider. Full is a pill with the name that fills from the left, and takes about three times the room.
- **Left or used.** Show Percent Left is how it starts. Show Percent Used turns the menu bar and the menu around together: numbers, bars and pinned limits then fill up with what is used.
- **A refill on the Dynamic Island.** On a MacBook Pro that has one, a limit fills up again there when it resets: a pill with its name, filling with a green potion, for eight seconds. A reset while the Mac was asleep, locked or off is shown when you are back. Show Resets in Dynamic Island turns it off, and Try Dynamic Island Animation plays it now, up to what the first limit in the menu bar has left.
- **Settings in the same menu.** Notify at Limits and Launch at Login.
- **Alerts** follow the same rules as on Windows. They are silent, and the permission prompt appears only when the first one is due.

## Claude and Codex credits

A plan can hold credits, which are spent once a limit is reached. Each balance is one line under the limits, in the macOS menu and in the Windows panel, and the line goes when no credits are left.

- **Claude:** `Claude credits: $25.00 left, next expiry Dec 27, 2027`. These are the usage credits you buy on claude.ai, read every five minutes. Credits bought at different times expire at different times, and the date is the first of them. The monthly API credits that come with a Max or Ultra plan are something else, live in the Claude Console, and are not shown.
- **Codex:** `Codex credits: 66,279 left`, read every 30 seconds. Codex reports only the balance, not when it expires, so there is no date.

## Install

### Windows

Requirements: Windows 11, PowerShell 7, the WebView2 Runtime, and the Visual Studio C++ build tools to build with. Claude Code and the Codex CLI must be signed in. Kimi Code and Antigravity are optional.

```powershell
git clone https://github.com/ludengz/model-monitor.git
cd model-monitor
pwsh -File install-monitor.ps1
```

The installer builds the app and its bridge (it downloads a hash-checked .NET 10 SDK and Rust into `.tools/` if you do not have them), starts the background bridge, and adds a logon task and a Start menu shortcut. No admin rights are needed. If Nexus is running, the installer turns off its "Keep panel clear of other windows" option so the two windows can overlap.

To update, pull and run it again. An installation with the earlier Node.js bridge is upgraded in place. To undo, run `pwsh -File restore-monitor.ps1`. It puts back the previous bridge, tasks and Nexus option, and keeps every release and backup in `%LOCALAPPDATA%\ModelMonitor`.

### macOS

Requirements: macOS 13 or later, and Xcode (built and tested with Swift 6.4). Claude Code and the Codex CLI must be signed in. Kimi Code is optional.

```sh
git clone https://github.com/ludengz/model-monitor.git
cd model-monitor
RUST_BOOTSTRAP=1 bash macos/build.sh --install
```

This builds `Model Monitor.app`, copies it to `/Applications` and starts it. If you do not have Rust, a hash-checked copy goes into `.tools/`. The app starts the bridge itself and stops it when it quits, so there is no background service to manage. Turn on Launch at Login in its menu to keep it across restarts.

To update, pull and run it again. To remove it, turn off Launch at Login, quit it from its menu, then delete the app and `~/Library/Application Support/ModelMonitor`.

## How it works

A background process, the bridge, reads each provider and serves a sanitized snapshot on `127.0.0.1:17777`. It is the only part that touches credentials. The panel and the card are WebView2 pages in a small WinForms host, and they only see percentages, reset times and the Codex credit balance. The panel page keeps running while hidden and drives the tray icon and the alerts. The card only draws. The bridge is one Rust program for both systems; it replaced a Node.js script, and [`docs/rust-bridge.md`](docs/rust-bridge.md) has what changed and how to go back.

| Provider | Read from | Every |
|---|---|---|
| Claude | rate-limit headers of a minimal API request, plus `/api/oauth/usage` for the Fable weekly limit | 5 min |
| Codex | `codex app-server` | 30 s |
| Kimi | `GET /coding/v1/usages` | 30 s |
| Antigravity | the running app's local quota API | 5 min |

The panel and the card show Claude and Codex for now. Kimi and Antigravity are collected but hidden.

The macOS app is native (Swift, AppKit) and has no web view. It runs the same `monitor/model.js` in JavaScriptCore, so the menu bar picks, forecasts and alerts exactly as the Windows panel does. There the bridge reads the Claude Code sign-in from the Keychain, and Antigravity is not read.

## Limitations

- Windows 11 x64: developed and tested on one PC, which has a HYTE Y70 Touch with Nexus 3.
- macOS: built and run on one Apple silicon Mac. The app is signed ad hoc, so build it on the Mac that runs it. The menu is covered by tests but has had little daily use yet.
- Keep the app in `/Applications`. From the home folder (`~/Applications`), macOS 27 cannot tell a menu bar manager such as Thaw which app the number belongs to, and the number stays hidden for as long as the manager runs. If it is missing with the app in `/Applications`, look in the manager's hidden section and in System Settings > Menu Bar > Menu Bar Controls.
- The Claude usage endpoint and the Antigravity quota API are not documented and can change without notice.
- When Claude reaches a limit, its probe may get a 429 and the row would go stale instead of showing 100%. Not confirmed yet.
- The bridge and a running Kimi CLI rotate the same refresh token. If the CLI loses the race, it asks you to sign in again.
- Touch input and sleep/wake are tested by hand only.

## Development

```powershell
npm run verify                    # syntax, Rust checks, tests, public-safety scan
npm run bridge:build              # the bridge alone
npm run monitor:build             # Windows: bridge and app build plus placement tests
npm run monitor:preview -- busy   # pages with synthetic data at http://127.0.0.1:17778/monitor
npm run mac:test                  # macOS: Swift tests for the menu bar app
npm run mac:build                 # macOS: Model Monitor.app in macos/build
```

Development needs Node.js 22.12+ and Rust besides. Preview scenarios are `weekly`, `busy`, `calm`, `stale`, `credits` and `waiting`. Design notes and provider details are in [`CLAUDE.md`](CLAUDE.md). Security reports go through [`SECURITY.md`](SECURITY.md).

## License

MIT. Not affiliated with HYTE, Anthropic, OpenAI, Moonshot AI or Google. Their product names are trademarks of their owners.
