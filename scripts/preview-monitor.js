"use strict";

// Serves the monitor pages on a preview port, leaving the installed bridge alone.
//   node scripts/preview-monitor.js          the running bridge's own snapshot
//   node scripts/preview-monitor.js busy     synthetic usage, for working on the pages
//   node scripts/preview-monitor.js credits  Claude and Codex credit balances under the limits
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { startSnapshotServer } = require("../codex-usage-bridge");

const PORT = 17778;
const HOUR = 3600;
const DAY = 86400;

// A window with the given usage once the given share of its span has elapsed.
function usageWindow(now, usedPercent, elapsed, spanSeconds) {
  return {
    usedPercent,
    resetsAt: Math.round(now / 1000 + (1 - elapsed) * spanSeconds),
    windowDurationMins: spanSeconds / 60,
  };
}
function provider(now, windows, ageMs = 0, status = "ok") {
  return { status, fetchedAt: new Date(now - ageMs).toISOString(), ...windows };
}

const SCENARIOS = {
  // Plans without a 5-hour limit: weekly windows only, each ahead of its pace.
  weekly: (now) => ({
    claude: provider(now, {
      weekly: usageWindow(now, 66, 0.55, 7 * DAY),
      fable: { fetchedAt: new Date(now).toISOString(), weekly: usageWindow(now, 65, 0.55, 7 * DAY) },
    }),
    codex: provider(now, { weekly: usageWindow(now, 30, 0.2, 7 * DAY) }),
  }),
  // Both periods, with one limit near its end and one reached: alerts fire.
  busy: (now) => ({
    claude: provider(now, {
      fiveHour: usageWindow(now, 72, 0.4, 5 * HOUR),
      weekly: usageWindow(now, 44, 0.3, 7 * DAY),
      fable: { fetchedAt: new Date(now).toISOString(), weekly: usageWindow(now, 91, 0.6, 7 * DAY) },
    }),
    codex: provider(now, {
      fiveHour: usageWindow(now, 12, 0.5, 5 * HOUR),
      weekly: usageWindow(now, 100, 0.9, 7 * DAY),
    }),
  }),
  // Both periods, comfortably within pace.
  calm: (now) => ({
    claude: provider(now, { fiveHour: usageWindow(now, 8, 0.3, 5 * HOUR), weekly: usageWindow(now, 20, 0.5, 7 * DAY) }),
    codex: provider(now, { fiveHour: usageWindow(now, 3, 0.01, 5 * HOUR), weekly: usageWindow(now, 10, 0.4, 7 * DAY) }),
  }),
  // Codex failing and the Fable window retained past its freshness limit.
  stale: (now) => ({
    claude: provider(now, {
      weekly: usageWindow(now, 66, 0.55, 7 * DAY),
      fable: { fetchedAt: new Date(now - 7 * 60000).toISOString(), weekly: usageWindow(now, 65, 0.55, 7 * DAY) },
    }),
    codex: provider(now, { weekly: usageWindow(now, 30, 0.2, 7 * DAY) }, 11 * 60000, "error"),
  }),
  // Codex at its limit and drawing on its credits.
  credits: (now) => ({
    claude: provider(now, {
      fiveHour: usageWindow(now, 8, 0.3, 5 * HOUR),
      weekly: usageWindow(now, 41, 0.55, 7 * DAY),
      credits: { balance: 25, currency: "USD", expiresAt: Math.round(now / 1000) + 365 * DAY },
    }),
    codex: provider(now, {
      fiveHour: usageWindow(now, 100, 0.6, 5 * HOUR),
      weekly: usageWindow(now, 68, 0.3, 7 * DAY),
      credits: { balance: 67529 },
    }),
  }),
  // The bridge is up and has no provider data yet.
  waiting: () => ({}),
};

function fail(message) {
  process.stderr.write(`${message}\n`);
  process.exitCode = 1;
}

function main(argv) {
  const scenario = argv[0];
  if (argv.length > 1 || (scenario !== undefined && !Object.hasOwn(SCENARIOS, scenario))) {
    fail(`Usage: node scripts/preview-monitor.js [${Object.keys(SCENARIOS).join(" | ")}]`);
    return;
  }
  let outputPath = path.join(process.env.LOCALAPPDATA || os.homedir(), "ClaudeUsageHwinfoBridge", "usage.json");
  if (scenario) {
    const directory = fs.mkdtempSync(path.join(os.tmpdir(), "monitor-preview-"));
    outputPath = path.join(directory, "usage.json");
    // Rewritten every few seconds so readings stay fresh and countdowns keep their length.
    const write = () => {
      const now = Date.now();
      const snapshot = { schemaVersion: 1, status: "ok", fetchedAt: new Date(now).toISOString(), ...SCENARIOS[scenario](now) };
      fs.writeFileSync(outputPath, JSON.stringify(snapshot));
    };
    write();
    setInterval(write, 5000);
    process.on("exit", () => fs.rmSync(directory, { recursive: true, force: true }));
    for (const signal of ["SIGINT", "SIGTERM"]) process.on(signal, () => process.exit(0));
  }
  startSnapshotServer({ outputPath, port: PORT })
    .then(() => process.stdout.write(`Monitor preview${scenario ? ` (${scenario})` : ""}: http://127.0.0.1:${PORT}/monitor and /monitor/tray\n`))
    .catch((error) => { fail(error.code || error.name); process.exit(1); });
}

main(process.argv.slice(2));
