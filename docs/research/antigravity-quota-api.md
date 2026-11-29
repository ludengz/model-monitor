# Google Antigravity Usage Widget Research

> Written before Model Monitor was split out of its original project. References to the injected widget (`claude-widget.js`) and the Nexus 2 renderer describe that earlier display; the bridge design described here is the one this repository ships.

> Research date: 2026-07-29  
> Scope: Google AI Pro individual subscription, Windows 11, and integration with this repository's sanitized background bridge.  
> Status: Research plus a live implementation follow-up for Antigravity 2.4.3 on Windows.

## Executive conclusion

**Yes. This repository now implements a live provider using Antigravity 2.4.3's internal loopback `RetrieveUserQuotaSummary` API. It does not scrape the UI, read the IDE database, or extract Google OAuth credentials. The official Antigravity CLI custom status-line JSON remains the documented fallback if the internal app API changes.**

The official CLI status-line contract exposes a structured `quota` map whose bucket values contain `remaining_fraction`, `reset_time`, and optional `reset_in_seconds`; the same payload also includes `plan_tier`. The CLI passes this JSON to a user-configured command on `stdin` whenever agent state changes.[^statusline] That is a documented, machine-readable quota surface and fits this repository's existing security model: a small capture command can allowlist quota fields, write a sanitized cache atomically, and let the existing bridge merge it into `usage.json`.

This is not as strong as the Codex app-server integration:

- Google documents no standalone Antigravity quota REST API, local daemon endpoint, or non-interactive `agy usage --json` command for Google AI Pro. The official `/usage` command opens an interactive TUI and forces a backend refresh.[^usage-command]
- The status-line hook is emitted on CLI state changes, not on a documented timer.[^statusline] It therefore provides excellent updates while Antigravity CLI is active, but cannot guarantee passive refresh while only the desktop IDE is being used.
- On this machine, the Antigravity IDE is installed and running, but `agy` is not installed or on `PATH`. A live account-specific status-line payload could therefore not be verified during this research. Exact bucket IDs must be confirmed after installing the CLI; the public contract deliberately describes them as model/bucket IDs rather than a fixed enum.[^statusline]

Recommendation: keep the implemented local-API provider explicitly labeled as an internal Antigravity integration, refresh it conservatively, retain the last good sanitized value as stale, and preserve the official status-line path as the contract-stable fallback. Do not present the loopback endpoint as a public Google API.

## Implementation follow-up: verified local API

After the research pass, the user explicitly authorized a live read of the running Antigravity app's ephemeral local CSRF token. Antigravity 2.4.3 on Windows was then observed calling this loopback endpoint:

```text
POST /exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary
```

The authenticated response contained two account-side quota groups:

- `Gemini Models`: `gemini-5h` and `gemini-weekly`
- `Claude and GPT models`: `3p-5h` and `3p-weekly`

Each bucket exposed `remainingFraction` and an absolute `resetTime`. A second live call through the new bridge implementation succeeded after dynamically discovering the restarted language server's new loopback ports, proving that the integration does not depend on a fixed port.

This endpoint remains an undocumented internal Antigravity API, so it is less contract-stable than the official CLI status-line hook described below. The implemented provider accepts that tradeoff because it supports passive polling while the installed Antigravity app is running, requires no model prompt, and returns the account's shared quota state (including consumption from other PCs). The bridge reads the ephemeral CSRF token only from the matching `language_server.exe` process, uses it only in memory for `127.0.0.1`, and never writes the token, PID, listener ports, or raw response to the public snapshot or diagnostics.

## Follow-up: close the window without stopping quota refresh

On 2026-07-30, the packaged source of the locally installed Antigravity 2.4.3 app was inspected. It contains a first-party `runInBackground` setting:

- The setting defaults to `false` on Windows and `true` on other platforms.
- When every Antigravity window closes and `runInBackground` is `false`, the app quits and terminates `language_server.exe`.
- When the setting is `true`, closing every window leaves the Electron main process, tray icon, and language server running. The bridge can therefore continue polling quota without an open Antigravity window.
- The local `%APPDATA%\Antigravity\app_storage.json` did not contain an explicit `runInBackground` value, so the effective Windows value was `false` at inspection time.

This is the recommended no-window configuration. It still keeps the Antigravity process running; it does not create a standalone cloud quota API.

The documented CLI alternatives do not provide equivalent passive monitoring while fully stopped. `/usage` refreshes quota but opens an interactive panel, the custom status-line hook runs when CLI agent state changes rather than on a documented timer, and headless mode sends a model prompt.[^usage-command][^statusline][^headless] No supported procedure was found for launching `language_server.exe` independently of its owning Antigravity app. If the app is fully quit, the bridge should retain the last sanitized value as stale rather than claim a fresh reading.

## 1. What Antigravity and Google AI Pro provide

Google describes Antigravity as an agent-first development platform with an IDE/editor surface and an agent-manager surface capable of planning, executing, and verifying work across the editor, terminal, and browser.[^intro]

For an individual Google AI Pro subscriber, the official Plans page currently says:

- the baseline quota is "high" and refreshes every five hours until the weekly limit is reached;
- Pro receives a higher weekly limit;
- consumption depends on the amount of work performed by the agent, so there is no stable prompt-count or token-count entitlement to display;
- limits may change for capacity and service-stability reasons.[^plans]

The current plan design combines Gemini Flash and Gemini Pro consumption into one shared Gemini pool, weighted according to API pricing. Non-Gemini models remain on a separate fixed rate limit.[^plan-changes] Google AI Pro currently exposes Gemini models plus Claude Sonnet/Opus and GPT-OSS in Antigravity, so showing only one undifferentiated percentage can conceal exhaustion of the separate third-party pool.[^models]

### User-visible quota surfaces

Google documents three relevant UI surfaces:

1. Antigravity settings show baseline quota usage across models.[^plans]
2. Antigravity CLI `/usage` (alias `/quota`) opens a Model Quotas panel showing limits and remaining requests/tokens per supported model. Opening it refreshes model configuration and quota status from disk and the backend.[^usage-command]
3. The CLI status line can display quota usage, and its custom-script payload exposes structured quota values.[^statusline][^cli-changelog]

AI credits are a separate overage mechanism for Pro/Ultra users, not part of the baseline subscription quota. They can be enabled or disabled independently and have a separate `/credits` panel and balance indicator.[^credits] Credits should be deferred from the first widget version unless a stable structured balance field is captured and documented.

## 2. Official machine-readable data

### Supported: custom status-line JSON

Antigravity CLI supports this configuration in `~/.gemini/antigravity-cli/settings.json`:

```json
{
  "statusLine": {
    "type": "command",
    "command": "node C:\\path\\to\\antigravity-statusline-capture.js",
    "stack_with_default": true
  }
}
```

The official documentation states that the CLI executes the command whenever agent state changes, writes a JSON payload to its `stdin`, and renders the command's `stdout` as the custom status line.[^statusline] The official CLI changelog also documents `stack_with_default`, which allows a capture command to coexist with the default Antigravity status line instead of replacing it.[^cli-changelog]

The relevant documented fields are:

```json
{
  "version": "1.0.13",
  "product": "antigravity",
  "quota": {
    "<model-or-bucket-id>": {
      "remaining_fraction": 0.9378,
      "reset_time": "2026-07-06T07:50:32Z",
      "reset_in_seconds": 560580
    }
  },
  "plan_tier": "Pro"
}
```

The public example uses `gemini-weekly` as one bucket ID, but the documented contract only promises a map of model/bucket IDs; it does not publish a complete stable list.[^statusline] The implementation should therefore:

- allowlist safe bucket IDs rather than trusting arbitrary object keys;
- preserve unknown safe IDs in the sanitized cache;
- derive UI pairings only after a live payload confirms the account's current bucket names;
- calculate `usedPercent = (1 - remaining_fraction) * 100`, clamped to `[0, 100]`;
- prefer `reset_time` as the absolute reset instant, falling back to capture time plus `reset_in_seconds`.

The status-line payload also includes `email`, workspace paths, conversation IDs, transcript paths, and other data that the widget does not need.[^statusline] The capture command must discard them before writing anything to disk.

### Not a quota source: headless JSON

`agy -p ... --output-format json` and `stream-json` are official machine-readable interfaces, but they execute a model prompt. Their `usage` object is per-run token accounting, not subscription-quota state.[^headless] Using a periodic minimal prompt would consume quota, create conversations, and couple widget freshness to paid/limited model work. It is unsuitable for monitoring.

### No documented standalone usage API

No standalone personal-subscription quota endpoint, local service endpoint, or non-interactive quota JSON command appears in the official Plans, `/usage`, status-line, headless-mode, CLI reference, SDK, or public CLI repository documentation reviewed for this report.[^plans][^usage-command][^statusline][^headless][^cli-repo]

That negative result should be interpreted narrowly: Antigravity clients necessarily call a backend internally, but Google has not published that internal request as a supported API contract for Google AI Pro. Reverse-engineering it would require borrowing a user session token and would be materially less stable and less safe than the documented status-line channel.

## 3. Credentials and security boundary

Antigravity CLI uses the operating system's secure keyring. On Windows, it looks for a token profile in Windows Credential Manager and falls back to browser sign-in when none exists. `/logout` purges the saved profile from the keyring.[^auth]

The bridge should never:

- enumerate or read Windows Credential Manager entries;
- copy OAuth access or refresh tokens into project configuration;
- invoke an undocumented Google endpoint with a borrowed desktop or CLI token;
- expose account email, transcript paths, conversation IDs, workspace paths, or raw status-line payloads through `/usage.json`;
- log raw status-line input.

The recommended capture path requires no credential access. `agy` remains the OAuth client; it provides already-derived, display-safe quota metadata to the hook.

### Local Windows inspection

A read-only inspection on 2026-07-29 found:

- Antigravity IDE installed under `%LOCALAPPDATA%\Programs\Antigravity` and running.
- No `agy` executable on `PATH`, in `%LOCALAPPDATA%\agy\bin`, or in the documented Program Files fallback.
- `%APPDATA%\Antigravity\User\globalStorage\state.vscdb` exists.
- The same IDE database contains keys named `antigravityUnifiedStateSync.oauthToken`, `antigravityUnifiedStateSync.userStatus`, and `antigravityUnifiedStateSync.modelCredits`.
- The `modelCredits` record is private base64/protobuf-like serialization rather than ordinary JSON.
- The database's observed modification time was 2026-05-31 despite Antigravity processes running at inspection time.

No OAuth-token or `userStatus` value was read. This local evidence makes direct IDE-database parsing a poor trust boundary: quota-adjacent records share a store with an OAuth token, the encoding is private, and the cache may be stale. Even a carefully targeted SQLite query would remain an undocumented dependency on IDE internals.

## 4. Collection strategies

| Strategy | Security | Stability | Freshness | Recommendation |
| --- | --- | --- | --- | --- |
| Official CLI custom status-line JSON | Strong: no token access; allowlist fields | Documented payload contract; bucket IDs may evolve | Event-driven while CLI is active | **Use for MVP** |
| Interactive `/usage` TUI scrape | Does not require token extraction | Layout-dependent; not machine-readable | Fresh on demand | Do not automate; useful for manual verification |
| Headless `agy -p --output-format json` polling | CLI owns auth | Stable command, wrong metric | Fresh per prompt but consumes quota | Reject |
| IDE `state.vscdb` / local cache parsing | Secret-adjacent store | Private encoding/schema; version drift | Cache may be stale | Reject |
| Screen/OCR/DOM scraping of Settings → Models | Can expose identity/UI state | Very fragile | Only while UI is open | Reject |
| Reverse-engineered backend request | Requires session-token handling | Undocumented endpoint/schema | Potentially fresh | Reject |

## 5. Recommended MVP design

### Capture flow

1. Install the official Antigravity CLI and authenticate once. The CLI keeps authentication in Windows Credential Manager.[^auth]
2. Add a custom status-line command to `~/.gemini/antigravity-cli/settings.json`.
3. The command reads one JSON object from `stdin`, validates `product === "antigravity"`, and projects only:
   - `version`
   - `plan_tier`
   - `quota.<safe-bucket-id>.remaining_fraction`
   - `quota.<safe-bucket-id>.reset_time`
   - `quota.<safe-bucket-id>.reset_in_seconds`
4. Atomically write the projection plus a local `capturedAt` timestamp to `%LOCALAPPDATA%\ClaudeUsageHwinfoBridge\antigravity-statusline.json`.
5. Print a minimal status-line string and enable `stack_with_default` so the normal Antigravity status line remains visible.
6. The background bridge reads the sanitized sidecar, normalizes percentages/reset instants, and merges the provider into its existing sanitized snapshot.
7. The Nexus renderer continues to read only `http://127.0.0.1:17777/usage.json`.

The capture command must have a strict input-size limit, reject invalid JSON, reject non-finite numbers, clamp fractions, validate timestamps, and write atomically. It should never persist the original payload.

### Snapshot fields

Prefer a bucket-preserving provider shape because Google has multiple pools and does not document a fixed bucket enum:

```json
{
  "antigravity": {
    "status": "ok",
    "source": "agy_statusline",
    "fetchedAt": "2026-07-29T20:00:00.000Z",
    "planType": "Pro",
    "quotaBuckets": [
      {
        "id": "gemini-weekly",
        "usedPercent": 6.22,
        "remainingPercent": 93.78,
        "resetsAt": 1783324232
      }
    ]
  }
}
```

Minimum public fields:

- provider `status`
- `source`
- capture/fetch timestamp
- plan tier
- safe bucket ID
- used percentage
- remaining percentage
- reset timestamp

Do not publish email, account ID, model prompt counts, transcript/conversation metadata, filesystem paths, tokens, or raw payloads.

### Widget presentation

After a live payload confirms bucket IDs:

- Render one `AGY G` row for the shared Gemini five-hour and weekly buckets.
- Render a separate `AGY 3P` row only if the payload contains a distinct third-party five-hour/weekly pool.
- Omit a missing pool rather than substituting `0%`.
- Preserve the existing stale marker independently from Claude, Codex, and Kimi.
- Label values as usage percentages, converting from Google's remaining fraction.

If the account exposes only a weekly bucket, render only weekly data rather than inventing a five-hour value.

### Refresh and stale policy

- **Capture:** event-driven on every status-line invocation; do not debounce beyond a short atomic-write coalescing window.
- **Bridge sidecar check:** every 30 seconds, matching the existing Codex/Kimi bridge cadence.
- **Renderer poll:** retain the current 30-second loop.
- **Stale warning:** 10–15 minutes since the last captured payload. This intentionally warns when the CLI is closed or when only the desktop IDE is consuming shared quota.
- **Manual authoritative refresh:** open `/usage` or `/quota`; Google documents that this triggers a fresh disk/backend quota check.[^usage-command]

There is no evidence-backed way to guarantee a five-minute background refresh without either keeping an interactive CLI session active, scraping private state, or spending quota through headless prompts. The MVP should expose that limitation honestly.

## 6. Required live proof before implementation is considered complete

Because `agy` is not currently installed on this machine, the following account-specific checks remain:

1. Install the official Windows CLI and verify its version.
2. Authenticate with the same Google AI Pro account used by Antigravity.
3. Configure a temporary allowlisting status-line capture with `stack_with_default`.
4. Open `/usage` and capture one sanitized payload.
5. Verify:
   - actual five-hour and weekly bucket IDs;
   - whether Gemini and non-Gemini pools are separate;
   - whether `remaining_fraction` and reset fields change after `/usage`;
   - whether an initial payload is emitted at CLI startup;
   - whether the hook runs in an idle session without user activity;
   - whether `plan_tier` reports `Pro`.
6. Confirm the sidecar contains no email, paths, conversation identifiers, or secret-bearing fields.
7. Close the CLI and verify that the widget transitions to stale without affecting the other providers.

If these checks pass, the provider is suitable for an opt-in MVP. If the status-line payload does not contain both required windows or does not refresh during the user's normal Antigravity workflow, the widget should remain experimental rather than falling back to credential or database scraping.

## Sources

[^intro]: Google Developers Blog, ["Build with Google Antigravity, our new agentic development platform"](https://developers.googleblog.com/build-with-google-antigravity-our-new-agentic-development-platform), 2025-11-20.
[^plans]: Google Antigravity Docs, ["Plans"](https://antigravity.google/docs/plans), accessed 2026-07-29.
[^plan-changes]: Google Antigravity Blog, ["Changes to Antigravity Plans"](https://antigravity.google/blog/changes-to-antigravity-plans), 2026-05-19.
[^models]: Google Antigravity Docs, ["Models"](https://antigravity.google/docs/models), accessed 2026-07-29.
[^usage-command]: Google Antigravity Docs, ["Model Quotas (/usage, /quota)"](https://antigravity.google/docs/cli/commands/usage), accessed 2026-07-29.
[^statusline]: Google Antigravity Docs, ["Status line customization"](https://antigravity.google/docs/cli/statusline), accessed 2026-07-29.
[^credits]: Google Antigravity Docs, ["Managing AI Credits & Quotas"](https://antigravity.google/docs/cli/credits), accessed 2026-07-29.
[^headless]: Google Antigravity Docs, ["Headless mode"](https://antigravity.google/docs/cli/headless), accessed 2026-07-29.
[^auth]: Google Antigravity Docs, ["Installation & auth"](https://antigravity.google/docs/cli/install), accessed 2026-07-29.
[^cli-changelog]: Google Antigravity official GitHub repository, [`CHANGELOG.md`](https://github.com/google-antigravity/antigravity-cli/blob/main/CHANGELOG.md), accessed 2026-07-29. Relevant entries: 1.0.6 (`stack_with_default`), 1.0.8 (quota usage in status line), and 1.1.8 (structured headless output).
[^cli-repo]: Google Antigravity official GitHub repository, [`google-antigravity/antigravity-cli`](https://github.com/google-antigravity/antigravity-cli), accessed 2026-07-29.
