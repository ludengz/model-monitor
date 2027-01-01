# Security Policy

## Supported versions

This project is experimental and tracks the current `main` branch. Older
releases are not guaranteed to receive security fixes.

## Reporting a vulnerability

Use GitHub private vulnerability reporting for issues that could expose a
credential, weaken the monitor's WebView2 lockdown or Content Security Policy,
or allow non-loopback access to usage data. Do not include credentials,
credential files, usage snapshots, or personal machine data in a public issue.

If private vulnerability reporting is unavailable, contact the maintainer
through the address on the `ludengz` GitHub profile before opening an issue.

## Security boundary

- Claude and Kimi OAuth credentials are read only by the local background bridge.
- Antigravity OAuth credentials stay inside Antigravity. The bridge reads the running language server's ephemeral CSRF token and listener ports from Windows process metadata, uses them only in memory for `127.0.0.1`, and never persists or serves them.
- Antigravity's self-signed TLS certificate is accepted only for dynamically discovered loopback listeners; arbitrary hosts and configured remote endpoints are not supported.
- Codex authentication stays inside the Codex CLI/app-server process.
- The monitor pages receive only utilization percentages, reset timestamps, and
  non-secret plan/bucket metadata. Antigravity PIDs, ports, CSRF tokens, and raw
  quota responses are removed by an explicit allowlist.
- The HTTP server binds to `127.0.0.1` and validates the loopback Host header.
  Browser requests are allowed only from the same origin or the legacy
  `nexus-app://y70` origin; local non-browser processes can still read the
  sanitized usage data without authentication.
- Public snapshot errors are fixed status codes; upstream filesystem, account,
  and app-server error text is never served.
- Local diagnostics are size-bounded and redact known bearer-token,
  token-like credential, and absolute-path patterns before writing
  `%LOCALAPPDATA%\ClaudeUsageHwinfoBridge\bridge.log`; response bodies and Codex
  child-process stderr contents are not logged.
- Logins are sent only to the providers' fixed HTTPS addresses, whose certificates are
  checked; redirects are not followed, and no setting changes the addresses.

## Monitor window

The monitor loads only `http://127.0.0.1:17777/monitor` and `/monitor/tray`. Its WebView2 host blocks external navigation, network origins, downloads, new windows, permissions, host objects, and developer tools. The bridge serves a fixed allowlist of display assets and the font, which are part of its program, and sanitized `/usage.json`. No filesystem route is exposed. The pages run under a Content Security Policy that forbids inline scripts and style attributes.

Installation uses the existing Nexus bearer credential in memory only for the local preferences API, to change `panel.reserveMonitor` for window coexistence. The credential is not sent to the monitor, persisted in its installation record, or logged. Rollback records retain only the prior boolean setting. Provider authentication remains in the bridge.

Before publishing a fork, scan every commit and generated artifact for secrets
and personal data (`npm run scan` covers the working tree). If a credential is
ever committed, revoke or rotate it; deleting it from the latest commit is not
sufficient.
