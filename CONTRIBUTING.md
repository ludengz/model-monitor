# Contributing

Contributions that improve compatibility, recovery, tests, accessibility, or
the credential boundary are welcome.

## Development

```powershell
npm run verify
npm run monitor:build
npm run monitor:preview -- busy
```

`npm run verify` needs Node.js 22.12+, PowerShell 7 and Rust. Without Rust, set
`RUST_BOOTSTRAP=1` to download a hash-verified copy into `.tools/`. `npm run
monitor:build` also needs the .NET 10 SDK, or downloads it in the same way, and the
Visual Studio C++ build tools.

## Pull requests

- Keep usage logic in `monitor/model.js` and cover it with tests in
  `test/monitor.test.js`; the pages and the host only render and validate.
- Keep the monitor pages free of credential access, inline scripts, and inline
  style attributes.
- The bridge binds to loopback only; do not add routes outside the asset
  allowlist.
- The bridge is `bridge/`. `codex-usage-bridge.js` is the one it replaced and the
  reference of `test/bridge-parity.test.js`; a deliberate difference gets a test there
  and a line in `docs/rust-bridge.md`.
- Notifications are for changes the user can act on, once per window. Prefer
  showing state on the card or tray icon.
- Do not commit a credential file, usage snapshot, device serial number, or
  other machine-specific data. Run `npm run scan` before pushing.
- Add or update tests for behavior changes.
- Keep code, comments, identifiers, and commit messages in English.

This is a best-effort community project, not an official HYTE, Anthropic,
OpenAI, Moonshot AI, or Google integration.
