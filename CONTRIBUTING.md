# Contributing

Contributions that improve compatibility, recovery, tests, accessibility, or
the credential boundary are welcome.

## Development

```powershell
npm run verify
npm run monitor:build
npm run monitor:preview -- busy
```

`npm run verify` needs Node.js 22.12+ and PowerShell 7. `npm run monitor:build`
also needs the .NET 10 SDK, or downloads a hash-verified copy into `.tools/`.

## Pull requests

- Keep usage logic in `monitor/model.js` and cover it with tests in
  `test/monitor.test.js`; the pages and the host only render and validate.
- Keep the monitor pages free of credential access, inline scripts, and inline
  style attributes.
- The bridge binds to loopback only; do not add routes outside the asset
  allowlist.
- Notifications are for changes the user can act on, once per window. Prefer
  showing state on the card or tray icon.
- Do not commit a credential file, usage snapshot, device serial number, or
  other machine-specific data. Run `npm run scan` before pushing.
- Add or update tests for behavior changes.
- Keep code, comments, identifiers, and commit messages in English.

This is a best-effort community project, not an official HYTE, Anthropic,
OpenAI, Moonshot AI, or Google integration.
