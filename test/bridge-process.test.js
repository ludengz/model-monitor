"use strict";

// The Rust bridge as a program: how it starts, answers, recovers and ends. The program
// that ships is used wherever no provider is needed. Where one is, the same program is
// run with the stand-in providers (parity-driver run). Synthetic logins only.
const assert = require("node:assert/strict");
const fs = require("node:fs");
const http = require("node:http");
const net = require("node:net");
const path = require("node:path");
const { spawn, spawnSync } = require("node:child_process");
const test = require("node:test");

const { MockProviders, makeCertificates, PROGRAMS, ROOT, SECRET, environment, makeFolder, removeFolder } = require("../bridge/parity/driver");

if (!fs.existsSync(PROGRAMS.bridge)) {
  test("the Rust bridge runs as a program", () => {
    assert.fail(`Build it first: npm run bridge:build (${PROGRAMS.bridge} is missing)`);
  });
  return;
}

const WINDOWS = process.platform === "win32";
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const CODEX = {
  rateLimits: {
    limitId: "codex",
    primary: { usedPercent: 6, windowDurationMins: 300, resetsAt: 1_800_000_000 },
    secondary: { usedPercent: 4, windowDurationMins: 10080, resetsAt: 1_800_500_000 },
    planType: "pro",
  },
};
const CLAUDE = { status: 200, headers: { "anthropic-ratelimit-unified-7d-utilization": "0.4", "anthropic-ratelimit-unified-7d-reset": "1800500000" } };

async function until(what, check, ms = 15_000) {
  const end = Date.now() + ms;
  for (;;) {
    const value = await check();
    if (value) return value;
    if (Date.now() > end) assert.fail(`Timed out waiting for ${what}`);
    await sleep(25);
  }
}
async function freePort() {
  const server = net.createServer().listen(0, "127.0.0.1");
  await new Promise((resolve) => server.once("listening", resolve));
  const { port } = server.address();
  await new Promise((resolve) => server.close(resolve));
  return port;
}
// Windows soon gives the number of a program that ended to another one, so a program that
// said when it started is known by both.
function isAlive({ pid, started }) {
  try {
    process.kill(pid, 0);
  } catch {
    return false;
  }
  return started === undefined || spawnSync(PROGRAMS.fakeCodex, ["started", String(pid)], { encoding: "utf8" }).stdout === started;
}

// A folder, its settings and the bridges started in it.
class Run {
  static async create({ providers = false } = {}) {
    const run = new Run();
    run.folder = makeFolder();
    run.files = run.folder.files;
    run.port = await freePort();
    run.codex = Object.fromEntries(["result", "mode", "trace"].map((name) => [name, path.join(run.folder.directory, `codex-${name}`)]));
    fs.writeFileSync(run.codex.result, JSON.stringify(CODEX));
    run.children = [];
    if (providers) {
      run.providers = await new MockProviders().start();
      run.providers.set({ claude: CLAUDE, fable: { status: 200, body: { limits: [] } } });
    } else {
      // A login without a token: the released program never gets as far as a request.
      fs.writeFileSync(run.files.claude, "{}");
    }
    return run;
  }

  environment(extra = {}) {
    return environment(this.folder, {
      CODEX_COMMAND: PROGRAMS.fakeCodex,
      FAKE_CODEX_RESULT: this.codex.result,
      FAKE_CODEX_MODE: this.codex.mode,
      FAKE_CODEX_TRACE: this.codex.trace,
      ...(this.providers ? { PARITY_BASE: this.providers.base } : {}),
      ...extra,
    });
  }

  arguments(extra = []) {
    return ["--output", this.files.output, "--log", this.files.log, "--port", String(this.port), "--poll-ms", "5000", "--request-timeout-ms", "1000", "--no-antigravity", ...extra];
  }

  start({ args = [], env = {}, stdin = "ignore" } = {}) {
    const [command, leading] = this.providers ? [PROGRAMS.driver, ["run"]] : [PROGRAMS.bridge, []];
    const child = spawn(command, [...leading, ...this.arguments(args)], { env: this.environment(env), stdio: [stdin, "pipe", "pipe"] });
    child.output = "";
    child.errors = "";
    child.stdout.on("data", (chunk) => { child.output += chunk; });
    child.stderr.on("data", (chunk) => { child.errors += chunk; });
    child.ended = new Promise((resolve) => child.once("exit", (code, signal) => resolve({ code, signal })));
    this.children.push(child);
    return child;
  }

  async usage() {
    try {
      const response = await fetch(`http://127.0.0.1:${this.port}/usage.json`, { signal: AbortSignal.timeout(2_000) });
      return response.status === 200 ? await response.json() : null;
    } catch {
      return null;
    }
  }
  snapshot(what, check = () => true, ms) {
    return until(what, async () => {
      const usage = await this.usage();
      return usage && check(usage) ? usage : null;
    }, ms);
  }
  mode(word) { fs.writeFileSync(this.codex.mode, word); }
  trace() { return fs.existsSync(this.codex.trace) ? fs.readFileSync(this.codex.trace, "utf8").trim().split("\n").map((line) => line.split(" ")) : []; }
  pids(event = "start") { return this.trace().filter(([name]) => name === event).map(([, pid, , started]) => ({ pid: Number(pid), started })); }
  log() { return fs.existsSync(this.files.log) ? fs.readFileSync(this.files.log, "utf8") : ""; }
  events() { return this.log().trim().split("\n").filter(Boolean).map((line) => JSON.parse(line)); }
  lock() { return path.join(path.dirname(this.files.output), "bridge.lock"); }

  async close() {
    for (const child of this.children) if (child.exitCode === null && child.signalCode === null) child.kill("SIGKILL");
    await Promise.all(this.children.map((child) => child.ended));
    await this.providers?.stop();
    await removeFolder(this.folder.directory);
  }
}
// Each test has a run of its own, so they can go side by side.
function scenario(name, options, body) {
  test(name, { concurrency: true, timeout: 45_000, skip: options.skip }, async () => {
    const run = await Run.create(options);
    try {
      await body(run);
    } finally {
      await run.close();
    }
  });
}
// An HTTP request with exactly these headers, which fetch would not send.
function raw(port, text) {
  return new Promise((resolve, reject) => {
    const socket = net.connect(port, "127.0.0.1", () => socket.write(text));
    let answer = "";
    socket.setTimeout(8_000, () => socket.destroy(new Error("no answer")));
    socket.on("data", (chunk) => { answer += chunk; });
    socket.on("close", () => resolve(answer));
    // A request cut off in the middle is answered and then reset, and not every system
    // hands out an answer that a reset followed.
    socket.on("error", (error) => (error.code === "ECONNRESET" ? resolve(answer || "reset") : reject(error)));
  });
}
function ask(port, { method = "GET", target = "/usage.json", headers = {} } = {}) {
  return new Promise((resolve, reject) => {
    const request = http.request({ host: "127.0.0.1", port, method, path: target, headers, agent: false }, (response) => {
      const chunks = [];
      response.on("data", (chunk) => chunks.push(chunk));
      response.on("end", () => resolve({ status: response.statusCode, headers: response.headers, body: Buffer.concat(chunks) }));
    });
    request.on("error", reject);
    request.end();
  });
}

test.describe("the bridge as a program", { concurrency: 6 }, () => {
  scenario("serves readings of all providers and ends cleanly", { providers: true }, async (run) => {
    const bridge = run.start();
    const usage = await run.snapshot("a full snapshot", (usage) => usage.codex && usage.claude);
    assert.equal(usage.status, "ok");
    assert.equal(usage.codex.fiveHour.usedPercent, 6);
    assert.equal(usage.claude.weekly.usedPercent, 40);
    const lock = JSON.parse(fs.readFileSync(run.lock(), "utf8"));
    assert.equal(lock.pid, bridge.pid);
    assert.ok(Math.abs(Date.parse(lock.startedAt) - Date.now()) < 20_000);
    assert.equal(fs.readFileSync(path.join(path.dirname(run.lock()), "bridge.pid"), "utf8"), String(bridge.pid));

    const [codex] = run.pids();
    bridge.kill("SIGTERM");
    const asked = Date.now();
    assert.deepEqual(await bridge.ended, WINDOWS ? { code: null, signal: "SIGTERM" } : { code: 0, signal: null });
    if (WINDOWS) return;
    assert.ok(Date.now() - asked < 1_500, "it took too long to end");
    assert.equal(bridge.output + bridge.errors, "");
    assert.equal(isAlive(codex), false, "the app-server was left running");
    assert.deepEqual(fs.readdirSync(path.dirname(run.lock())).sort(), ["bridge.lock.guard", "bridge.log", "usage.json"]);
    // The last good reading stays for the next start.
    assert.equal(JSON.parse(fs.readFileSync(run.files.output, "utf8")).status, "ok");
  });

  scenario("the port is free for the next bridge at once", { skip: WINDOWS }, async (run) => {
    for (let round = 0; round < 3; round++) {
      const bridge = run.start();
      await run.snapshot(`round ${round}`);
      bridge.kill(round % 2 ? "SIGINT" : "SIGTERM");
      assert.deepEqual(await bridge.ended, { code: 0, signal: null });
      assert.equal(await run.usage(), null);
    }
  });

  scenario("ends with its parent only when supervised", {}, async (run) => {
    const supervised = run.start({ args: ["--exit-with-parent"], stdin: "pipe" });
    await run.snapshot("a snapshot");
    // Whatever the parent writes is ignored.
    supervised.stdin.write("ignored\n");
    await sleep(200);
    assert.equal(supervised.exitCode, null);
    const [codex] = run.pids();
    supervised.stdin.end();
    assert.deepEqual(await supervised.ended, { code: 0, signal: null });
    await until("the app-server to end", () => !isAlive(codex), 3_000);

    const alone = run.start({ stdin: "pipe" });
    await run.snapshot("a snapshot");
    alone.stdin.end();
    await sleep(1_000);
    assert.equal(alone.exitCode, null);
    assert.ok(await run.usage());
  });

  scenario("a parent that is killed takes the bridge and the app-server with it", { skip: WINDOWS }, async (run) => {
    // The middle process stands for the menu bar app: it holds the pipe and is killed.
    const script = `const { spawn } = require("node:child_process");
      const child = spawn(process.argv[1], process.argv.slice(2), { stdio: ["pipe", "ignore", "ignore"] });
      console.log(child.pid); setInterval(() => {}, 1000);`;
    const parent = spawn(process.execPath, ["-e", script, PROGRAMS.bridge, ...run.arguments(["--exit-with-parent"])], { env: run.environment(), stdio: ["ignore", "pipe", "inherit"] });
    parent.ended = new Promise((resolve) => parent.once("exit", resolve));
    run.children.push(parent);
    const pid = await new Promise((resolve) => parent.stdout.once("data", (chunk) => resolve(Number(chunk))));
    await run.snapshot("a snapshot");
    const [codex] = run.pids();
    parent.kill("SIGKILL");
    await until("the bridge to end", () => !isAlive({ pid }) && !isAlive(codex), 5_000);
    assert.equal(fs.existsSync(run.lock()), false);
    const next = run.start();
    await run.snapshot("the next bridge on the same port");
    assert.equal(next.exitCode, null);
  });

  scenario("a program that got the number of an ended app-server is not taken for it", {}, async (run) => {
    run.start();
    await run.snapshot("a snapshot");
    const [codex] = run.pids();
    assert.equal(isAlive(codex), true);
    assert.equal(isAlive({ ...codex, started: "1" }), false);
  });

  scenario("a bridge that was killed leaves a lock the next one takes over", {}, async (run) => {
    const first = run.start();
    await run.snapshot("a snapshot");
    const [codex] = run.pids();
    first.kill("SIGKILL");
    await first.ended;
    await until("the app-server to see the end of its input", () => !isAlive(codex), 5_000);
    assert.equal(JSON.parse(fs.readFileSync(run.lock(), "utf8")).pid, first.pid);
    const second = run.start();
    await run.snapshot("a snapshot");
    assert.equal(JSON.parse(fs.readFileSync(run.lock(), "utf8")).pid, second.pid);
  });

  scenario("of several bridges started at once one runs and the others step aside", {}, async (run) => {
    const bridges = Array.from({ length: 6 }, () => run.start());
    await run.snapshot("a snapshot");
    await until("the others to end", () => bridges.filter((bridge) => bridge.exitCode === null).length === 1);
    for (const bridge of bridges.filter((bridge) => bridge.exitCode !== null)) {
      assert.deepEqual([bridge.exitCode, bridge.output, bridge.errors], [0, "", ""]);
    }
    assert.ok(!run.log().includes("bridge_failed"));
  });

  scenario("the Node.js bridge and the Rust bridge keep each other out", {}, async (run) => {
    const node = (port) => {
      const child = spawn(
        process.execPath,
        ["--require", path.join(ROOT, "bridge", "parity", "node-preload.js"), path.join(ROOT, "codex-usage-bridge.js"), ...run.arguments().filter((argument, index, all) => argument !== "--port" && all[index - 1] !== "--port")],
        { env: run.environment({ PARITY_PORT: String(port), PARITY_BASE: "http://127.0.0.1:9" }), stdio: ["ignore", "ignore", "pipe"] },
      );
      child.ended = new Promise((resolve) => child.once("exit", (code, signal) => resolve({ code, signal })));
      run.children.push(child);
      return child;
    };
    const rust = run.start();
    await run.snapshot("the Rust bridge");
    assert.deepEqual(await node(run.port).ended, { code: 0, signal: null });
    rust.kill("SIGKILL");
    await rust.ended;

    const old = node(run.port);
    await run.snapshot("the Node.js bridge");
    await until("its lock", () => JSON.parse(fs.readFileSync(run.lock(), "utf8")).pid === old.pid);
    const second = run.start();
    assert.deepEqual(await second.ended, { code: 0, signal: null });
    assert.equal(second.errors, "");
  });

  scenario("a port in use ends the bridge with a reason and keeps the last values", {}, async (run) => {
    const other = http.createServer((_, response) => response.end("{}"));
    await new Promise((resolve) => other.listen(run.port, "127.0.0.1", resolve));
    try {
      fs.writeFileSync(run.files.output, JSON.stringify({ schemaVersion: 1, status: "ok", fetchedAt: "2027-01-01T00:00:00.000Z", codex: { status: "ok", weekly: { usedPercent: 5 } } }));
      const bridge = run.start();
      assert.deepEqual(await bridge.ended, { code: 1, signal: null });
      assert.equal(bridge.errors, `codex-usage-bridge: listen EADDRINUSE: address already in use 127.0.0.1:${run.port}\n`);
      const snapshot = JSON.parse(fs.readFileSync(run.files.output, "utf8"));
      assert.deepEqual([snapshot.status, snapshot.error, snapshot.codex.status, snapshot.codex.weekly.usedPercent], ["error", "bridge_unavailable", "error", 5]);
      assert.deepEqual(run.events().map((line) => [line.event, line.errorCode]), [["bridge_failed", "EADDRINUSE"]]);
      assert.equal(fs.existsSync(run.lock()), false);
      assert.deepEqual(run.pids(), [], "Codex was started without a port");
    } finally {
      await new Promise((resolve) => other.close(resolve));
    }
  });

  scenario("wrong arguments are refused before anything happens", {}, async (run) => {
    for (const [args, message] of [[["--host", "0.0.0.0"], "Unknown argument: --host"], [["--poll-ms", "10"], "--poll-ms must be at least 5000"], [["--port", "0"], "--port must be between 1 and 65535"]]) {
      const bridge = run.start({ args });
      assert.deepEqual(await bridge.ended, { code: 1, signal: null });
      assert.equal(bridge.errors, `codex-usage-bridge: ${message}\n`);
    }
    assert.deepEqual(fs.readdirSync(path.dirname(run.files.output)), []);
  });

  scenario("one reading: JSON on stdout when every provider answers, else none", { providers: true }, async (run) => {
    const good = run.start({ args: ["--once"] });
    assert.deepEqual(await good.ended, { code: 0, signal: null });
    const printed = JSON.parse(good.output);
    assert.equal(good.output.trim().split("\n").length, 1);
    assert.deepEqual(printed, JSON.parse(fs.readFileSync(run.files.output, "utf8")));
    assert.equal(printed.codex.limitId, "codex");
    assert.equal(fs.existsSync(run.lock()), false);

    run.providers.set({ claude: { status: 401, body: SECRET } });
    const bad = run.start({ args: ["--once"] });
    assert.deepEqual(await bad.ended, { code: 1, signal: null });
    assert.equal(bad.output, "");
    assert.equal(bad.errors, "codex-usage-bridge: Claude API request failed (claude_auth_failed, HTTP 401)\n");
    const kept = JSON.parse(fs.readFileSync(run.files.output, "utf8"));
    assert.deepEqual([kept.status, kept.error, kept.claude.weekly.usedPercent], ["error", "bridge_unavailable", 40]);
  });

  scenario("HTTP: what is served, to whom, and with which headers", {}, async (run) => {
    run.start();
    await run.snapshot("a snapshot");
    const here = `127.0.0.1:${run.port}`;
    // The Node.js server over the same file is the reference for every answer.
    const { startSnapshotServer } = require("../codex-usage-bridge");
    const reference = await startSnapshotServer({ outputPath: run.files.output, port: 0 });
    const there = `127.0.0.1:${reference.address().port}`;
    try {
      const pages = ["/monitor", "/monitor/", "/monitor/monitor.css", "/monitor/model.js", "/monitor/monitor.js", "/monitor/tray", "/monitor/tray.css", "/monitor/tray.js", "/monitor/fonts/Lexend.ttf"];
      const others = [
        "/", "/usage.json?x=1", "/usage.json/", "/USAGE.JSON", "/monitor?x", "/monitor//", "/monitor/index.html", "/monitor/fonts/", "/monitor/fonts/OFL.txt", "/monitor/../codex-usage-bridge.js",
        "/monitor/%2e%2e/package.json", "/monitor/tray.html", "/bridge.log", "/bridge.lock", "/favicon.ico", "//usage.json", "*",
      ];
      const cases = [
        ...["/usage.json", ...pages, ...others].map((target) => ({ target })),
        ...["POST", "PUT", "DELETE", "HEAD", "OPTIONS", "PATCH"].flatMap((method) => ["/usage.json", "/monitor"].map((target) => ({ method, target }))),
        ...["nexus-app://y70", "HERE", "https://example.com", "null", "nexus-app://y70/", `http://localhost:${run.port}`, "https://HERE"].flatMap((origin) => ["/usage.json", "/monitor", "/other"].map((target) => ({ target, headers: { Origin: origin } }))),
        { method: "OPTIONS", headers: { Origin: "nexus-app://y70", "Access-Control-Request-Method": "GET" } },
        ...["localhost", "example.com", "HERE.", "127.0.0.1", "127.0.0.1:1", "[::1]"].map((host) => ({ headers: { Host: host } })),
      ];
      const compared = ["cache-control", "content-type", "x-content-type-options", "access-control-allow-origin", "vary", "content-security-policy", "referrer-policy"];
      const filled = (address, { headers = {}, ...rest }) => ({ ...rest, headers: { Host: address, ...Object.fromEntries(Object.entries(headers).map(([name, value]) => [name, value.replace("HERE", address)])) } });
      for (const request of cases) {
        const [rust, node] = await Promise.all([ask(run.port, filled(here, request)), ask(reference.address().port, filled(there, request))]);
        const shown = ({ status, headers, body }, address) => ({
          status,
          headers: Object.fromEntries(compared.map((name) => [name, headers[name]?.replace(address, "HERE")])),
          body: body.toString("latin1"),
        });
        assert.deepEqual(shown(rust, here), shown(node, there), JSON.stringify(request));
      }
      for (const page of pages.slice(1)) {
        const file = { "/monitor/": "index.html", "/monitor/tray": "tray.html" }[page] ?? page.replace("/monitor/", "");
        const response = await ask(run.port, { target: page });
        assert.equal(response.status, 200);
        assert.ok(response.body.equals(fs.readFileSync(path.join(ROOT, "monitor", file))), page);
      }
      // What Node's HTTP library settles before the bridge is asked.
      const bare = await raw(run.port, "GET /usage.json HTTP/1.1\r\nConnection: close\r\n\r\n");
      assert.match(bare, /^HTTP\/1\.1 400 /);
      const absolute = await raw(run.port, `GET http://${here}/usage.json HTTP/1.1\r\nHost: ${here}\r\nConnection: close\r\n\r\n`);
      assert.match(absolute, /^HTTP\/1\.1 404 /);
      const long = await raw(run.port, `GET /usage.json HTTP/1.1\r\nHost: ${here}\r\nX: ${"x".repeat(20_000)}\r\n\r\n`);
      assert.match(long, /^(?:HTTP\/1\.1 431 |reset$)/);
      assert.match(await raw(run.port, "nonsense\r\n\r\n"), /^HTTP\/1\.1 400 /);
    } finally {
      reference.closeAllConnections();
      await new Promise((resolve) => reference.close(resolve));
    }
  });

  scenario("HTTP: only this machine is listened on, and idle clients do not block others", {}, async (run) => {
    run.start();
    await run.snapshot("a snapshot");
    const addresses = Object.values(require("node:os").networkInterfaces()).flat().filter((address) => !address.internal && address.family === "IPv4");
    for (const { address } of addresses) {
      await assert.rejects(new Promise((resolve, reject) => net.connect({ host: address, port: run.port, timeout: 1_000 }, resolve).on("error", reject).on("timeout", () => reject(new Error("timeout")))));
    }
    // More silent clients than the bridge has places for: they are let go after a while.
    const silent = Array.from({ length: 80 }, () => net.connect(run.port, "127.0.0.1").on("error", () => {}));
    await sleep(200);
    await until("an answer beside silent clients", () => run.usage(), 12_000);
    for (const socket of silent) socket.destroy();
  });

  scenario("a broken snapshot on disk is not served, and not trusted at the next start", {}, async (run) => {
    fs.writeFileSync(run.files.output, `{"schemaVersion":1,"accessToken":"${SECRET}`);
    run.mode("silent-at-start");
    run.start();
    const answer = await until("the server", () => ask(run.port, { headers: { Host: `127.0.0.1:${run.port}` } }).catch(() => null));
    assert.equal(answer.status, 503);
    assert.equal(answer.body.toString(), '{"error":"snapshot unavailable"}\n');
    run.mode("");
    await run.snapshot("a new snapshot", (usage) => usage.codex?.status === "ok");
  });

  for (const [mode, message] of [
    ["exit", /^Codex app-server exited \(code=7, signal=none\)$/],
    ["truncated", /^Codex app-server exited \(code=0, signal=none\)$/],
    ["silent", /^account\/rateLimits\/read timed out after 1000ms$/],
    ["garbage", /^account\/rateLimits\/read timed out after 1000ms$/],
    ["oversized", /^Codex app-server emitted an oversized JSONL record$/],
    ["error", /^not signed in, token="\[REDACTED\]"$/],
  ]) {
    scenario(`Codex recovers with a new session after: ${mode}`, { providers: true }, async (run) => {
      run.mode(mode);
      run.start();
      const failed = await run.snapshot("the failure", (usage) => usage.codex);
      assert.deepEqual([failed.status, failed.codex.status, failed.codex.error, failed.claude.status], ["partial", "error", "codex_unavailable", "ok"]);
      run.mode("");
      const recovered = await run.snapshot("the recovery", (usage) => usage.codex.status === "ok");
      assert.equal(recovered.status, "ok");
      assert.equal(recovered.codex.error, undefined);
      const [line] = run.events().filter((line) => line.provider === "codex");
      assert.equal(line.event, "provider_refresh_failed");
      assert.match(line.message, message);
      assert.ok(run.pids().length >= 2);
      await until("the earlier app-servers to end", () => run.pids().slice(0, -1).every((codex) => !isAlive(codex)), 5_000);
      assert.doesNotMatch(run.log() + JSON.stringify(recovered), new RegExp(SECRET));
    });
  }

  scenario("lines from Codex that are JSON and no message are passed over", {}, async (run) => {
    run.mode("odd");
    run.start();
    await run.snapshot("a reading", (usage) => usage.codex?.status === "ok");
    assert.equal(run.pids().length, 1);
  });

  scenario("Codex that closes its input ends the session and not the bridge", { providers: true, skip: WINDOWS }, async (run) => {
    const script = path.join(run.folder.directory, "codex.sh");
    fs.writeFileSync(script, `#!/bin/sh\nread -r line\nexec 0<&-\necho '{"id":1,"result":{}}'\nexec sleep 30\n`, { mode: 0o755 });
    const bridge = run.start({ env: { CODEX_COMMAND: script } });
    const usage = await run.snapshot("the failure", (usage) => usage.codex && usage.claude);
    assert.deepEqual([usage.codex.status, usage.claude.status], ["error", "ok"]);
    await sleep(1_500);
    assert.equal(bridge.exitCode, null);
  });

  scenario("Codex that cannot be started or does not greet is tried again and again", { providers: true }, async (run) => {
    run.start({ env: { CODEX_COMMAND: path.join(run.folder.directory, "no-such-codex") } });
    await run.snapshot("the failure", (usage) => usage.codex?.status === "error" && usage.claude);
    await sleep(1_500);
    const lines = run.events().filter((line) => line.provider === "codex");
    assert.equal(lines[0].event, "codex_session_failed");
    assert.equal(lines[0].errorCode, "ENOENT");
    // The home folder is not in the log, and the repeats are not either.
    assert.match(lines[0].message, /^spawn %USERPROFILE%.no-such-codex ENOENT$/);
    assert.ok(lines.filter((line) => line.event === "codex_session_failed").length === 1);
  });

  scenario("what Codex writes to stderr is counted and never kept", { providers: true }, async (run) => {
    run.mode("stderr");
    run.start();
    await run.snapshot("a snapshot", (usage) => usage.codex?.status === "ok");
    run.mode("exit");
    await run.snapshot("the failure", (usage) => usage.codex.status === "error", 8_000);
    const line = run.events().find((line) => line.provider === "codex");
    assert.deepEqual([line.codexStderrBytes, line.codexStderrTruncated], [4096, true]);
    assert.doesNotMatch(run.log(), new RegExp(`${SECRET}|xxx`));
  });

  scenario("what the app-server started ends with it", { skip: WINDOWS }, async (run) => {
    run.mode("tree");
    const bridge = run.start();
    await run.snapshot("a snapshot");
    const [grandchild] = await until("the grandchild", () => (run.pids("grandchild").length ? run.pids("grandchild") : null));
    assert.ok(isAlive(grandchild));
    bridge.kill("SIGTERM");
    await bridge.ended;
    await until("the grandchild to end", () => !isAlive(grandchild), 3_000);
  });

  scenario("what the app-server started ends also when the bridge stops before the greeting", { skip: WINDOWS }, async (run) => {
    run.mode("silent-tree");
    const bridge = run.start({ args: ["--request-timeout-ms", "20000"] });
    const [grandchild] = await until("the grandchild", () => (run.pids("grandchild").length ? run.pids("grandchild") : null));
    bridge.kill("SIGTERM");
    assert.deepEqual(await bridge.ended, { code: 0, signal: null });
    await until("both to end", () => !isAlive(grandchild) && !isAlive(run.pids()[0]), 1_000);
  });

  scenario("what an app-server that died left behind is ended, by force if need be", { providers: true, skip: WINDOWS }, async (run) => {
    run.mode("orphan");
    run.start();
    const [orphan] = await until("the orphan", () => (run.pids("stubborn").length ? run.pids("stubborn") : null));
    run.mode("");
    await run.snapshot("the recovery", (usage) => usage.codex?.status === "ok");
    assert.equal(isAlive(orphan), false);
  });

  scenario("a stubborn app-server does not hold up the port", { skip: WINDOWS }, async (run) => {
    const script = path.join(run.folder.directory, "codex.sh");
    fs.writeFileSync(script, `#!/bin/sh
trap '' TERM
read -r line; echo '{"id":1,"result":{}}'; read -r line; read -r line
echo '{"id":2,"result":${JSON.stringify(CODEX)}}'
while :; do sleep 1; done
`, { mode: 0o755 });
    const bridge = run.start({ env: { CODEX_COMMAND: script } });
    await run.snapshot("a reading", (usage) => usage.codex?.status === "ok");
    bridge.kill("SIGTERM");
    await until("the port", async () => (await run.usage()) === null, 500);
    assert.deepEqual(await bridge.ended, { code: 0, signal: null });
  });

  scenario("a second signal ends the bridge without waiting any longer", { providers: true, skip: WINDOWS }, async (run) => {
    fs.writeFileSync(run.files.kimi, JSON.stringify({ access_token: "old", refresh_token: "spent", expires_at: 1 }));
    let asked;
    const reached = new Promise((resolve) => { asked = resolve; });
    run.providers.set({ kimiToken: { status: 200, delayMs: 8_000, before: asked, body: {} } });
    const bridge = run.start({ args: ["--request-timeout-ms", "15000"] });
    await reached;
    bridge.kill("SIGTERM");
    await sleep(500);
    assert.equal(bridge.exitCode, null);
    bridge.kill("SIGTERM");
    const second = Date.now();
    assert.deepEqual(await bridge.ended, { code: 143, signal: null });
    assert.ok(Date.now() - second < 500);
  });

  scenario("a snapshot that cannot be written once does not end the bridge", { providers: true }, async (run) => {
    run.providers.set({ claude: { ...CLAUDE, delayMs: 1_000 } });
    const bridge = run.start({ args: ["--request-timeout-ms", "5000", "--claude-poll-ms", "5000"] });
    await run.snapshot("a reading", (usage) => usage.claude);
    // A folder in the way: nothing can take its place until it is gone again.
    fs.rmSync(run.files.output);
    fs.mkdirSync(path.join(run.files.output, "in-the-way"), { recursive: true });
    await until("the failure", () => run.log().includes("codex_session_failed"), 10_000);
    fs.rmSync(run.files.output, { recursive: true });
    await run.snapshot("the next reading", (usage) => usage.status === "ok", 12_000);
    assert.equal(bridge.exitCode, null);
  });

  scenario("a slow provider holds up neither the server nor the exit", { providers: true, skip: WINDOWS }, async (run) => {
    const bridge = run.start({ args: ["--request-timeout-ms", "15000"] });
    await run.snapshot("a snapshot", (usage) => usage.claude?.status === "ok");
    // Claude is due again only after minutes, so the next reading waits for Codex.
    run.mode("slow-9000");
    const requests = () => run.trace().filter(([event]) => event === "account/rateLimits/read").length;
    const before = requests();
    await until("the slow request", () => requests() > before, 8_000);
    for (let index = 0; index < 20; index++) {
      const started = performance.now();
      assert.ok(await run.usage());
      assert.ok(performance.now() - started < 250);
    }
    const asked = Date.now();
    bridge.kill("SIGTERM");
    assert.deepEqual(await bridge.ended, { code: 0, signal: null });
    assert.ok(Date.now() - asked < 2_500, `${Date.now() - asked} ms`);
    // Being stopped is no failure of Codex.
    const kept = JSON.parse(fs.readFileSync(run.files.output, "utf8"));
    assert.equal(kept.codex.status, "ok");
  });

  scenario("a provider is believed only with a certificate for its name from a known authority", { providers: true }, async (run) => {
    const { authority, tls } = makeCertificates(run.folder.directory);
    const secure = await new MockProviders().start({ tls });
    secure.set({ claude: CLAUDE, fable: { status: 200, body: { limits: [] } } });
    try {
      const reading = async (base, extra) => {
        const bridge = run.start({ args: ["--once"], env: { PARITY_BASE: base, ...extra } });
        const { code } = await bridge.ended;
        return [code, bridge.errors];
      };
      assert.deepEqual(await reading(secure.base, { NODE_EXTRA_CA_CERTS: authority }), [0, ""]);
      const asked = secure.requests.length;
      assert.ok(asked > 0);
      const refused = [1, "codex-usage-bridge: fetch failed\n"];
      assert.deepEqual(await reading(secure.base, {}), refused, "an unknown authority");
      assert.deepEqual(await reading(`https://localhost:${secure.port}`, { NODE_EXTRA_CA_CERTS: authority }), refused, "another name");
      assert.equal(secure.requests.length, asked, "the login was sent to a server that was not believed");
    } finally {
      await secure.stop();
    }
  });

  scenario("a Kimi login that is being rotated is saved before the bridge ends", { providers: true, skip: WINDOWS }, async (run) => {
    fs.writeFileSync(run.files.kimi, JSON.stringify({ access_token: "old", refresh_token: "spent", expires_at: 1 }));
    let asked;
    const reached = new Promise((resolve) => { asked = resolve; });
    run.providers.set({
      kimi: { status: 200, body: { usage: { limit: 100, remaining: 50 } } },
      kimiToken: { status: 200, delayMs: 700, before: asked, body: { access_token: "new", refresh_token: "next", expires_in: 900 } },
    });
    const bridge = run.start({ args: ["--request-timeout-ms", "5000"] });
    await reached;
    bridge.kill("SIGTERM");
    // The port goes at once, the process once the login is on disk.
    await until("the port", async () => (await run.usage()) === null, 500);
    assert.deepEqual(await bridge.ended, { code: 0, signal: null });
    assert.equal(JSON.parse(fs.readFileSync(run.files.kimi, "utf8")).refresh_token, "next");
    assert.equal(fs.existsSync(run.lock()), false);
  });

  scenario("the lock is kept fresh, and a log that is full starts over once", {}, async (run) => {
    fs.writeFileSync(run.files.log, `${"x".repeat(256 * 1024 - 10)}\n`);
    run.start();
    await run.snapshot("a snapshot");
    const touched = () => fs.statSync(run.lock()).mtimeMs;
    const before = touched();
    await until("the heartbeat", () => touched() > before, 8_000);
    const names = fs.readdirSync(path.dirname(run.files.log)).filter((name) => name.startsWith("bridge.log"));
    assert.deepEqual(names.sort(), ["bridge.log", "bridge.log.1"]);
    assert.ok(run.events().length > 0);
  });
});

test("both consumers read the Rust bridge's output as they read the Node.js bridge's", { timeout: 30_000 }, async () => {
  const run = await Run.create({ providers: true });
  try {
    run.providers.set({
      claude: { ...CLAUDE, headers: { ...CLAUDE.headers, "anthropic-organization-id": "01234567-89ab-cdef-0123-456789abcdef" } },
      fable: { status: 200, body: { limits: [{ kind: "weekly_scoped", percent: 91, resets_at: "2027-01-15T08:00:00Z", scope: { model: { display_name: "Fable" } } }] } },
      credits: { status: 200, body: { currency: "USD", balance: { credits: { amount_minor: 2500, exponent: 2 } }, next_expires_at: "2027-12-27T12:00:00Z" } },
    });
    run.start();
    const usage = await run.snapshot("a full snapshot", (usage) => usage.claude?.credits && usage.codex);
    // The pages and the menu bar both read it through monitor/model.js.
    const model = require("../monitor/model");
    const list = model.rows(usage, Date.now(), true);
    assert.deepEqual(list.map((row) => row.key), ["claude", "fable", "codex"]);
    assert.deepEqual(model.notes(list), ["Claude credits: $25.00 left, next expiry Dec 27, 2027"]);
    const menubar = require("../macos/menubar");
    const values = new Map();
    const storage = menubar.storageFrom((key) => values.get(key), (key, value) => Boolean(values.set(key, value)));
    const view = menubar.view(JSON.stringify(usage), true, storage, Date.now());
    assert.deepEqual(view.groups.flatMap((group) => group.items.map((item) => item.id)), ["claude.weekly", "fable.weekly", "codex.fiveHour", "codex.weekly"]);
    // The same document from the Node.js bridge's sanitizer gives the same view.
    const { startSnapshotServer } = require("../codex-usage-bridge");
    const reference = await startSnapshotServer({ outputPath: run.files.output, port: 0 });
    const old = await (await fetch(`http://127.0.0.1:${reference.address().port}/usage.json`)).json();
    reference.closeAllConnections();
    await new Promise((resolve) => reference.close(resolve));
    assert.deepEqual(usage, old);
  } finally {
    await run.close();
  }
});
