#!/usr/bin/env node
"use strict";

// Compares the Node.js bridge and the Rust bridge on this Mac, one after the other, under
// the same conditions: stand-in providers over TLS on loopback, the same Codex stand-in as
// a child, the same polling. One poll in the middle waits for a slow provider.
//
//   node scripts/cargo.js build --release --bins --examples
//   npm run bridge:benchmark                       about a minute and a half
//   npm run bridge:benchmark -- --cycles 30        a longer run
//   npm run bridge:benchmark -- --app              with the menu bar app, built before
//   npm run bridge:benchmark -- --json out.json    every number
//
// Time is real throughout; nothing is simulated but the providers. The polling is faster
// than in use (every 5 seconds, all providers each time, where the installed bridge has
// 30 seconds and asks Claude every 5 minutes), so processor time is given per poll.
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const readline = require("node:readline");
const { spawn, spawnSync } = require("node:child_process");

process.env.BRIDGE_PROFILE = "release";
const { MockProviders, PROGRAMS, ROOT, environment, makeCertificates, makeFolder } = require("../bridge/parity/driver");

const POLL_MS = 5_000;
const WARM_UP_CYCLES = 3;
const SLOW_MS = 3_000;
const SAMPLE_MS = 100;
const STATS = path.join(path.dirname(PROGRAMS.driver), "process-stats");
const APP = path.join(ROOT, "macos", "build", "Model Monitor.app");

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const sorted = (values) => [...values].sort((a, b) => a - b);
const quantile = (values, share) => sorted(values)[Math.min(values.length - 1, Math.floor(values.length * share))];
const median = (values) => quantile(values, 0.5);
const mib = (bytes) => bytes / 1024 / 1024;

function parse(argv) {
  const options = { cycles: 7, app: false, json: null };
  for (let index = 0; index < argv.length; index++) {
    if (argv[index] === "--cycles") options.cycles = Number(argv[++index]);
    else if (argv[index] === "--app") options.app = true;
    else if (argv[index] === "--json") options.json = argv[++index];
    else throw new Error(`Unknown argument: ${argv[index]}`);
  }
  if (!Number.isInteger(options.cycles) || options.cycles < 4) throw new Error("--cycles must be at least 4");
  if (options.app && !fs.existsSync(APP)) throw new Error("Build the app first: npm run mac:build");
  return options;
}

function answers() {
  const organization = "01234567-89ab-cdef-0123-456789abcdef";
  const inHours = (hours) => Math.floor(Date.now() / 1000) + hours * 3600;
  return {
    claude: {
      status: 200,
      headers: {
        "anthropic-ratelimit-unified-5h-utilization": "0.42", "anthropic-ratelimit-unified-5h-reset": String(inHours(2)),
        "anthropic-ratelimit-unified-7d-utilization": "0.31", "anthropic-ratelimit-unified-7d-reset": String(inHours(90)), "anthropic-organization-id": organization,
      },
      body: { content: [] },
    },
    fable: { status: 200, body: { limits: [{ kind: "weekly_scoped", percent: 23, resets_at: new Date(inHours(90) * 1000).toISOString(), scope: { model: { display_name: "Fable" } } }] } },
    credits: { status: 200, body: { currency: "USD", balance: { credits: { amount_minor: 2500, exponent: 2 } } } },
    kimi: { status: 200, body: { usage: { limit: 100, remaining: 74 }, limits: [] } },
  };
}

// Notes when each poll began (Codex is asked first) and when its snapshot was in place.
function watchPolls(output, trace) {
  const written = [];
  const timer = setInterval(() => {
    const at = Number(fs.statSync(output, { bigint: true, throwIfNoEntry: false })?.mtimeNs ?? 0n) / 1e6;
    if (at && at !== written.at(-1)) written.push(at);
  }, 10);
  return () => {
    clearInterval(timer);
    const asked = fs.readFileSync(trace, "utf8").split("\n").filter((line) => line.startsWith("account/rateLimits/read")).map((line) => Number(line.split(" ")[2]) / 1000);
    return asked.map((start) => ({ start, ms: written.find((at) => at > start) - start })).filter(({ ms }) => ms > 0);
  };
}

// The built app under another identifier, reading this bridge. It is the same app for
// both bridges, so that it can be left out of the difference.
function startApp(directory, url) {
  const copy = path.join(directory, "Model Monitor.app");
  const identifier = "io.github.ludengz.ModelMonitor.Benchmark";
  const run = (command, ...args) => {
    const result = spawnSync(command, args, { encoding: "utf8" });
    if (result.status !== 0) throw new Error(result.stderr);
  };
  run("cp", "-R", APP, copy);
  run("plutil", "-replace", "CFBundleIdentifier", "-string", identifier, path.join(copy, "Contents", "Info.plist"));
  run("codesign", "--force", "--sign", "-", "--identifier", identifier, copy);
  return spawn(path.join(copy, "Contents", "MacOS", "ModelMonitor"), ["--url", url], { stdio: "ignore" });
}

async function measure(kind, options) {
  const folder = makeFolder();
  const { directory, files } = folder;
  const { authority, tls } = makeCertificates(directory);
  const providers = await new MockProviders().start({ tls });
  providers.set(answers());
  fs.writeFileSync(files.kimi, JSON.stringify({ access_token: "a.b.c", refresh_token: "r", expires_at: Date.now() + 86_400_000 }));
  const codex = { result: path.join(directory, "codex.json"), trace: path.join(directory, "trace") };
  fs.writeFileSync(codex.result, JSON.stringify({ rateLimits: { limitId: "codex", planType: "pro", primary: { usedPercent: 6, windowDurationMins: 300, resetsAt: 1_900_000_000 }, secondary: { usedPercent: 4, windowDurationMins: 10080, resetsAt: 1_900_000_000 } } }));
  const port = 18_600 + Math.floor(Math.random() * 300);
  const args = ["--output", files.output, "--log", files.log, "--poll-ms", String(POLL_MS), "--claude-poll-ms", String(POLL_MS), "--no-antigravity"];
  const env = environment(folder, {
    PARITY_BASE: providers.base, PARITY_PORT: String(port), NODE_EXTRA_CA_CERTS: authority,
    CODEX_COMMAND: PROGRAMS.fakeCodex, FAKE_CODEX_RESULT: codex.result, FAKE_CODEX_TRACE: codex.trace,
  });
  const launched = performance.now();
  // Each as its host starts it, held by a pipe.
  const bridge = kind === "node"
    ? spawn(process.execPath, ["--require", path.join(ROOT, "macos", "exit-with-parent.js"), "--require", path.join(ROOT, "bridge", "parity", "node-preload.js"), path.join(ROOT, "codex-usage-bridge.js"), ...args], { env, stdio: ["pipe", "ignore", "inherit"] })
    : spawn(PROGRAMS.driver, ["run", ...args, "--port", String(port), "--exit-with-parent"], { env, stdio: ["pipe", "ignore", "inherit"] });
  const ended = new Promise((resolve) => bridge.once("exit", resolve));
  const url = `http://127.0.0.1:${port}`;
  let app;
  let stats;
  try {
    while (!(await fetch(`${url}/usage.json`).then((response) => response.ok, () => false))) {
      if (performance.now() - launched > 20_000) throw new Error(`The ${kind} bridge did not start`);
      await sleep(5);
    }
    const firstReadingMs = performance.now() - launched;
    const first = await (await fetch(`${url}/usage.json`)).json();
    if (first.status !== "ok" || !first.claude?.credits || !first.kimi) throw new Error(`Not every provider answered the ${kind} bridge`);
    if (options.app) app = startApp(directory, url);

    await sleep(WARM_UP_CYCLES * POLL_MS);
    const child = Number(fs.readFileSync(codex.trace, "utf8").split("\n").find((line) => line.startsWith("start ")).split(" ")[1]);
    const pids = { bridge: bridge.pid, codex: child, ...(app ? { app: app.pid } : {}) };
    stats = spawn(STATS, [String(SAMPLE_MS), ...Object.values(pids).map(String)], { stdio: ["ignore", "pipe", "inherit"] });
    const samples = [];
    readline.createInterface({ input: stats.stdout }).on("line", (line) => samples.push(JSON.parse(line)));
    const polls = watchPolls(files.output, codex.trace);
    const from = Date.now();
    const slowAt = Math.floor(options.cycles / 2);
    // A page or the menu bar asks now and then; here once a poll.
    const duringSlow = [];
    for (let cycle = 0; cycle < options.cycles; cycle++) {
      if (cycle === slowAt) providers.set({ claude: { ...answers().claude, delayMs: SLOW_MS } });
      if (cycle === slowAt + 1) providers.set({ claude: answers().claude });
      for (let part = 0; part < 5; part++) {
        await sleep(POLL_MS / 5);
        if (cycle === slowAt || part === 0) {
          const started = performance.now();
          await (await fetch(`${url}/usage.json`)).text();
          if (cycle === slowAt) duringSlow.push(performance.now() - started);
        }
      }
    }
    const measured = (Date.now() - from) / 1000;
    const cycles = polls().filter(({ start }) => start >= from);
    stats.kill();

    // Then how fast a request is answered, which would count as load above.
    const requests = [];
    for (let index = 0; index < 300; index++) {
      const started = performance.now();
      await (await fetch(`${url}/usage.json`)).text();
      requests.push(performance.now() - started);
    }
    const ofProcess = (name) => {
      const own = samples.map((sample) => sample[pids[name]]).filter(Boolean);
      const footprints = own.map((sample) => mib(sample.footprint));
      return {
        medianMiB: median(footprints), peakMiB: Math.max(...footprints), lifetimePeakMiB: mib(own.at(-1).peak),
        cpuMsPerPoll: (own.at(-1).cpuMs - own[0].cpuMs) / cycles.length, samples: own.length,
      };
    };
    const processes = Object.fromEntries(Object.keys(pids).map((name) => [name, ofProcess(name)]));
    // Summed sample by sample: the peaks of single processes need not fall together.
    const sums = samples.map((sample) => mib(Object.values(pids).reduce((sum, pid) => sum + (sample[pid]?.footprint ?? 0), 0)));
    const normal = cycles.filter(({ ms }) => ms < SLOW_MS).map(({ ms }) => ms);
    const slow = cycles.filter(({ ms }) => ms >= SLOW_MS).map(({ ms }) => ms);
    return {
      firstReadingMs, measuredSeconds: measured, polls: cycles.length, processes, total: { medianMiB: median(sums), peakMiB: Math.max(...sums) },
      refreshMs: { median: median(normal), peak: Math.max(...normal) }, slowRefreshMs: slow[0] ?? null, slowProviderDelayMs: SLOW_MS,
      requestMs: { median: median(requests), p99: quantile(requests, 0.99) }, requestDuringSlowRefreshMs: Math.max(...duringSlow),
    };
  } finally {
    stats?.kill();
    app?.kill("SIGKILL");
    bridge.stdin.end();
    await ended;
    await providers.stop();
    await sleep(100);
    fs.rmSync(directory, { recursive: true, force: true });
    if (app) spawnSync("defaults", ["delete", "io.github.ludengz.ModelMonitor.Benchmark"]);
  }
}

async function main() {
  const options = parse(process.argv.slice(2));
  if (process.platform !== "darwin") throw new Error("The physical footprint is read from macOS");
  for (const program of [PROGRAMS.driver, PROGRAMS.fakeCodex, STATS]) {
    if (!fs.existsSync(program)) throw new Error(`Build it first: node scripts/cargo.js build --release --bins --examples (${program} is missing)`);
  }
  const results = { machine: `${os.cpus()[0].model}, macOS ${spawnSync("sw_vers", ["-productVersion"], { encoding: "utf8" }).stdout.trim()}`, nodeVersion: process.version, pollMs: POLL_MS };
  for (const kind of ["node", "rust"]) results[kind] = await measure(kind, options);
  if (options.json) fs.writeFileSync(options.json, `${JSON.stringify(results, null, 2)}\n`);

  const { node, rust } = results;
  const rows = [["", "Node.js", "Rust", "change"]];
  const row = (name, value, digits = 1) => {
    const [before, after] = [value(node), value(rust)];
    rows.push([name, before.toFixed(digits), after.toFixed(digits), `${after <= before ? "-" : "+"}${Math.abs(100 * (1 - after / before)).toFixed(0)}%`]);
  };
  row("bridge footprint, median MiB", (run) => run.processes.bridge.medianMiB);
  row("bridge footprint, peak MiB", (run) => run.processes.bridge.peakMiB);
  row("bridge footprint, peak since start MiB", (run) => run.processes.bridge.lifetimePeakMiB);
  row("bridge processor time, ms per poll", (run) => run.processes.bridge.cpuMsPerPoll, 2);
  row("Codex stand-in footprint, median MiB", (run) => run.processes.codex.medianMiB);
  if (options.app) {
    row("menu bar app footprint, median MiB", (run) => run.processes.app.medianMiB);
    row("menu bar app processor time, ms per poll", (run) => run.processes.app.cpuMsPerPoll, 2);
  }
  row(`all of it, median MiB`, (run) => run.total.medianMiB);
  row(`all of it, peak MiB`, (run) => run.total.peakMiB);
  row("refresh, median ms", (run) => run.refreshMs.median, 2);
  row("refresh, longest ms", (run) => run.refreshMs.peak, 2);
  row(`refresh with a provider ${SLOW_MS} ms late, ms`, (run) => run.slowRefreshMs ?? NaN, 0);
  row("usage.json, median ms", (run) => run.requestMs.median, 3);
  row("usage.json, 99th percentile ms", (run) => run.requestMs.p99, 3);
  row("usage.json during the slow refresh, longest ms", (run) => run.requestDuringSlowRefreshMs, 2);
  row("start to first reading, ms", (run) => run.firstReadingMs, 0);
  const widths = rows[0].map((_, column) => Math.max(...rows.map((cells) => cells[column].length)));
  process.stdout.write(`${results.machine}, Node.js ${results.nodeVersion}; ${node.polls} and ${rust.polls} polls of ${POLL_MS / 1000} s measured after ${WARM_UP_CYCLES} of warm-up\n\n`);
  for (const cells of rows) process.stdout.write(`${cells.map((cell, column) => (column ? cell.padStart(widths[column]) : cell.padEnd(widths[column]))).join("  ")}\n`);
}

main().catch((error) => {
  process.stderr.write(`${error.message}\n`);
  process.exitCode = 1;
});
