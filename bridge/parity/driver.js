"use strict";

// Starts either bridge for a comparison test, each in a folder of its own with
// synthetic credentials.
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const readline = require("node:readline");
const { spawn } = require("node:child_process");
const { MockProviders, makeCertificates } = require("./mock-providers");

const ROOT = path.join(__dirname, "..", "..");
const SUFFIX = process.platform === "win32" ? ".exe" : "";
const TARGET = path.join(process.env.CARGO_TARGET_DIR || path.join(ROOT, "bridge", "target"), process.env.BRIDGE_PROFILE || "debug");
const PROGRAMS = {
  bridge: path.join(TARGET, `model-monitor-bridge${SUFFIX}`),
  driver: path.join(TARGET, "examples", `parity-driver${SUFFIX}`),
  fakeCodex: path.join(TARGET, "examples", `fake-codex${SUFFIX}`),
};

// Markers that stand for secrets. No public response and no log line may hold one.
const SECRET = "synthetic-secret-marker";

function makeFolder() {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), "bridge-parity-"));
  const files = {
    output: path.join(directory, "data", "usage.json"),
    log: path.join(directory, "data", "bridge.log"),
    claude: path.join(directory, "claude.json"),
    kimi: path.join(directory, "kimi.json"),
    cache: path.join(directory, "usage-cache.json"),
  };
  fs.mkdirSync(path.join(directory, "data"));
  fs.writeFileSync(files.claude, JSON.stringify({ claudeAiOauth: { accessToken: `${SECRET}-claude` } }));
  return { directory, files };
}

// Removes a test's folder. A program that was started just before the end may still write
// a file there, and Windows keeps a deleted file for as long as a scanner has it open.
async function removeFolder(directory) {
  for (let tries = 0; ; tries++) {
    try {
      fs.rmSync(directory, { recursive: true, force: true });
      return;
    } catch (error) {
      if (tries === 100) throw error;
      await new Promise((resolve) => setTimeout(resolve, 50));
    }
  }
}

// What a bridge under test inherits. HOME is the test's own folder, so that a default
// path can never reach a real login.
function environment(folder, extra = {}) {
  const kept = ["PATH", "PATHEXT", "ComSpec", "SystemRoot", "TEMP", "TMP", "TMPDIR", "ProgramFiles"];
  return {
    ...Object.fromEntries(kept.filter((name) => process.env[name]).map((name) => [name, process.env[name]])),
    HOME: folder.directory,
    USERPROFILE: folder.directory,
    LOCALAPPDATA: path.join(folder.directory, "local"),
    CLAUDE_CREDENTIALS_PATH: folder.files.claude,
    CLAUDE_USAGE_CACHE_PATH: folder.files.cache,
    KIMI_CREDENTIALS_PATH: folder.files.kimi,
    ...extra,
  };
}

// For the tests in which a provider does not answer. Anywhere else a slow machine has
// time: the first request of Node.js alone took more than a second on one.
const SHORT_TIMEOUT = ["--request-timeout-ms", "3000"];

// One bridge, advanced a refresh at a time.
class Driver {
  static async start(kind, { args = [], env = {} } = {}) {
    const driver = new Driver();
    driver.kind = kind;
    driver.folder = makeFolder();
    driver.files = driver.folder.files;
    driver.providers = await new MockProviders().start();
    const [command, leading] = kind === "node" ? [process.execPath, [path.join(__dirname, "node-driver.js")]] : [PROGRAMS.driver, []];
    driver.child = spawn(
      command,
      [...leading, "--output", driver.files.output, "--log", driver.files.log, "--request-timeout-ms", "20000", ...args],
      { env: environment(driver.folder, { PARITY_BASE: driver.providers.base, ...env }), stdio: ["pipe", "pipe", "inherit"] },
    );
    driver.answers = readline.createInterface({ input: driver.child.stdout })[Symbol.asyncIterator]();
    return driver;
  }

  async send(cmd, args = {}) {
    this.child.stdin.write(`${JSON.stringify({ cmd, ...args })}\n`);
    const { value, done } = await this.answers.next();
    assert.equal(done, false, `the ${this.kind} driver ended early`);
    return JSON.parse(value);
  }

  // The public snapshot as a client gets it.
  async published() {
    this.port ??= (await this.send("serve")).port;
    const response = await fetch(`http://127.0.0.1:${this.port}/usage.json`, { signal: AbortSignal.timeout(20_000) });
    return { status: response.status, body: await response.text() };
  }

  log() {
    if (!fs.existsSync(this.files.log)) return [];
    return fs.readFileSync(this.files.log, "utf8").trim().split("\n").map((line) => JSON.parse(line));
  }

  async stop() {
    this.child.stdin.end();
    if (this.child.exitCode === null) await new Promise((resolve) => this.child.once("exit", resolve));
    await this.providers.stop();
    await removeFolder(this.folder.directory);
  }
}

module.exports = { Driver, SHORT_TIMEOUT, MockProviders, makeCertificates, PROGRAMS, ROOT, SECRET, environment, makeFolder, removeFolder };
