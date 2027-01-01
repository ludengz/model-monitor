"use strict";

// Drives the Node.js bridge one refresh at a time, for comparison with
// bridge/examples/parity-driver.rs, which speaks the same protocol: one JSON command
// per line on stdin, one JSON answer per line on stdout.
const readline = require("node:readline");
const { spawnSync } = require("node:child_process");
const { holdClock } = require("./node-preload");
const bridge = require("../../codex-usage-bridge");

const options = bridge.parseArgs(process.argv.slice(2));
if (process.env.PARITY_DISCOVERY) {
  options.antigravitySpawnSyncImpl = () => spawnSync(`"${process.env.PARITY_DISCOVERY}"`, { encoding: "utf8", shell: true });
}
let previous = null;
let server = null;

function codexError({ message, code, httpStatus }) {
  return Object.assign(new Error(message), code ? { code } : {}, httpStatus ? { httpStatus } : {});
}

const COMMANDS = {
  // One turn of the daemon's loop, with the answer of the Codex app-server given.
  async tick({ now, codex, session, strict }) {
    holdClock(now);
    const readRateLimits = async () => {
      if (codex.error) throw codexError(codex.error);
      return codex.result;
    };
    try {
      previous = session === "failed"
        ? await bridge.refreshAfterCodexFailure(options, previous, codexError(codex.error), new Date())
        : await bridge.refreshSnapshot({ readRateLimits }, options, strict ? null : previous, !strict);
      return { snapshot: previous };
    } catch (error) {
      return { error: error.message };
    }
  },
  async load() {
    try {
      const parsed = JSON.parse(require("node:fs").readFileSync(options.outputPath, "utf8"));
      previous = parsed?.schemaVersion === 1 ? parsed : null;
    } catch {
      previous = null;
    }
    return { snapshot: previous };
  },
  async serve() {
    server = await bridge.startSnapshotServer({ outputPath: options.outputPath, port: 0 });
    return { port: server.address().port };
  },
  async redact({ messages, home }) {
    return { messages: messages.map((message) => bridge.diagnosticMessage(message, home)) };
  },
  async dates({ values }) {
    return { values: values.map((value) => (Number.isFinite(Date.parse(value)) ? Date.parse(value) : null)) };
  },
};

(async () => {
  for await (const line of readline.createInterface({ input: process.stdin })) {
    const { cmd, ...args } = JSON.parse(line);
    process.stdout.write(`${JSON.stringify(await COMMANDS[cmd](args))}\n`);
  }
  process.exit(0);
})();
