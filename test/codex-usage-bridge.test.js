const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { spawnSync } = require("node:child_process");
const { EventEmitter } = require("node:events");
const { PassThrough } = require("node:stream");
const test = require("node:test");

const {
  acquireLock,
  adoptSharedFable,
  CodexAppServer,
  JsonRpcConnection,
  diagnosticMessage,
  discoverAntigravityServers,
  errorMessage,
  fetchAntigravityUsage,
  fetchClaudeRateLimits,
  fetchKimiUsage,
  failureSnapshot,
  fableRetryDue,
  nextFableRetryDelayMs,
  normalizeAntigravityUsage,
  normalizeClaudeCredits,
  normalizeClaudeFableUsage,
  normalizeClaudeHeaders,
  normalizeKimiUsage,
  normalizeRateLimits,
  probeProcessIdentity,
  providerRefreshDue,
  nextKimiRetryDelayMs,
  readSharedClaudeUsage,
  refreshAfterCodexFailure,
  refreshSnapshot,
  resolveCodexLaunch,
  resolveClaudeCredentialsPath,
  resolveClaudeUsageCachePath,
  resolveKimiCredentialsPath,
  startSnapshotServer,
  shouldRestartCodex,
  successSnapshot,
  terminateChildProcess,
  writeDiagnostic,
  logBridgeError,
  logProviderRecovered,
  writeJsonAtomic,
} = require("../codex-usage-bridge");
const bridge = require("../codex-usage-bridge");
function rateLimitResult() {
  return {
    rateLimits: {
      limitId: "codex",
      primary: { usedPercent: 91, windowDurationMins: 300, resetsAt: 100 },
      secondary: { usedPercent: 82, windowDurationMins: 10080, resetsAt: 200 },
      planType: "pro",
    },
    rateLimitsByLimitId: {
      codex: {
        limitId: "codex",
        primary: { usedPercent: 6, windowDurationMins: 300, resetsAt: 300 },
        secondary: { usedPercent: 4, windowDurationMins: 10080, resetsAt: 400 },
        planType: "pro",
      },
      codex_extra: {
        limitId: "codex_extra",
        limitName: "Additional Codex Limit",
        primary: { usedPercent: 1, windowDurationMins: 300, resetsAt: 500 },
        secondary: { usedPercent: 2, windowDurationMins: 10080, resetsAt: 600 },
        planType: "pro",
      },
    },
  };
}

function writeClaudeCredentials(dir) {
  const credentialsPath = path.join(dir, "credentials.json");
  fs.writeFileSync(
    credentialsPath,
    JSON.stringify({ claudeAiOauth: { accessToken: "test-token" } }),
    "utf8",
  );
  return credentialsPath;
}

test("normalizes the main Codex 5h and weekly buckets", () => {
  const normalized = normalizeRateLimits(rateLimitResult());

  assert.deepEqual(normalized.fiveHour, {
    usedPercent: 6,
    windowDurationMins: 300,
    resetsAt: 300,
  });
  assert.deepEqual(normalized.weekly, {
    usedPercent: 4,
    windowDurationMins: 10080,
    resetsAt: 400,
  });
  assert.equal(normalized.planType, "pro");
  assert.deepEqual(normalized.additionalBuckets, [
    { limitId: "codex_extra", limitName: "Additional Codex Limit" },
  ]);
});

test("falls back to the backward-compatible rateLimits bucket", () => {
  const result = rateLimitResult();
  result.rateLimitsByLimitId = null;

  const normalized = normalizeRateLimits(result);

  assert.equal(normalized.fiveHour.usedPercent, 91);
  assert.equal(normalized.weekly.usedPercent, 82);
});

test("rejects Codex responses whose required windows have unknown durations", () => {
  const result = rateLimitResult();
  result.rateLimitsByLimitId.codex.primary.windowDurationMins = 60;
  result.rateLimitsByLimitId.codex.secondary = null;

  assert.throws(() => normalizeRateLimits(result), /recognized 5-hour or weekly window/);
});

test("accepts weekly-only Codex limits without inventing a five-hour window", () => {
  const result = rateLimitResult();
  result.rateLimitsByLimitId.codex.primary = {
    usedPercent: 1,
    windowDurationMins: 10080,
    resetsAt: 500,
  };
  result.rateLimitsByLimitId.codex.secondary = null;

  const normalized = normalizeRateLimits(result);

  assert.equal(normalized.fiveHour, null);
  assert.equal(normalized.weekly.usedPercent, 1);
});

test("rejects an oversized Codex JSONL record before the buffer can grow without bounds", () => {
  const child = new EventEmitter();
  child.stdout = new PassThrough();
  child.stdin = { write() {} };
  const rpc = new JsonRpcConnection(child, 1_000, 32);

  rpc.handleData("x".repeat(33));

  assert.equal(rpc.closedError.code, "codex_jsonl_too_large");
  assert.equal(rpc.buffer, "");
});

test("rejects a response with no Codex bucket", () => {
  assert.throws(
    () => normalizeRateLimits({ rateLimits: null, rateLimitsByLimitId: {} }),
    /Codex rate-limit bucket/,
  );
});

function withCredits(credits) {
  const result = rateLimitResult();
  result.rateLimitsByLimitId.codex.credits = credits;
  return result;
}

test("reads the Codex credit balance, a decimal string, as a number", () => {
  const normalized = normalizeRateLimits(
    withCredits({ hasCredits: true, unlimited: false, balance: "66279.1421215000" }),
  );

  assert.deepEqual(normalized.credits, { balance: 66279.1421215 });
});

test("leaves out Codex credits that are unlimited, absent or not a number", () => {
  for (const credits of [
    { hasCredits: true, unlimited: true, balance: "0" },
    { hasCredits: false, unlimited: false, balance: null },
    { hasCredits: true, unlimited: false, balance: "-5" },
    { hasCredits: true, unlimited: false, balance: "plenty" },
    null,
  ]) {
    assert.equal("credits" in normalizeRateLimits(withCredits(credits)), false);
  }
});

test("publishes the Codex credit balance and nothing else about the credits", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "credits-refresh-test-"));
  try {
    const options = {
      outputPath: path.join(dir, "usage.json"),
      logPath: path.join(dir, "bridge.log"),
      credentialsPath: writeClaudeCredentials(dir),
      fetchImpl: claudeFableFetch({ ok: false, status: 429 }),
    };
    const readRateLimits = async () => withCredits({ hasCredits: true, unlimited: false, balance: "66279.14" });
    const snapshot = await refreshSnapshot({ readRateLimits }, options, null, true);

    assert.deepEqual(snapshot.codex.credits, { balance: 66279.14 });
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("serves the credit balance as a plain number only", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "credits-server-test-"));
  const outputPath = path.join(dir, "usage.json");
  writeJsonAtomic(outputPath, {
    schemaVersion: 1,
    status: "ok",
    codex: {
      status: "ok",
      fetchedAt: new Date().toISOString(),
      weekly: { usedPercent: 68, resetsAt: 20 },
      credits: { balance: 66279.14, accountId: "account-must-not-leak", grants: [{ amount: 65000, expiresAt: 1798000000 }] },
    },
    kimi: { status: "ok", fetchedAt: new Date().toISOString(), weekly: { usedPercent: 5, resetsAt: 20 }, credits: { balance: "plenty" } },
  });

  const server = await startSnapshotServer({ outputPath, port: 0 });
  try {
    const response = await fetch(`http://127.0.0.1:${server.address().port}/usage.json`);
    const text = await response.text();

    assert.equal(response.status, 200);
    assert.doesNotMatch(text, /must-not-leak/);
    assert.deepEqual(JSON.parse(text).codex.credits, { balance: 66279.14 });
    assert.equal("credits" in JSON.parse(text).kimi, false);
  } finally {
    await new Promise((resolve, reject) =>
      server.close((error) => (error ? reject(error) : resolve())),
    );
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

const CREDITS_ORGANIZATION = "11111111-2222-4333-8444-555555555555";
const CREDITS_URL = `https://api.anthropic.com/api/oauth/organizations/${CREDITS_ORGANIZATION}/prepaid/credits`;

// The shape of a real response; the ids and names stand for what must stay private.
function claudeCreditsBody(minor = 2550, nextExpiresAt = "2027-12-27T00:00:00Z") {
  return {
    amount: minor,
    currency: "USD",
    balance: { money: null, credits: { amount_minor: minor, exponent: 2 } },
    balance_credits: Math.floor(minor / 100),
    auto_reload_settings: null,
    tranches: minor
      ? [{ id: "tranche-must-not-leak", name: "Purchase", remaining_amount_minor_units: minor, currency: "USD", expires_at: nextExpiresAt }]
      : [],
    promo_tranches: [],
    next_expires_at: nextExpiresAt,
  };
}

// Answers the usage probe with an organization, and that organization's credits.
function claudeCreditsFetch(creditsResponse, requests = [], organization = CREDITS_ORGANIZATION) {
  return async (url, init) => {
    requests.push({ url, init });
    if (url === "https://api.anthropic.com/api/oauth/usage") return { ok: false, status: 429 };
    if (url === "https://api.anthropic.com/v1/messages") {
      return {
        ok: true,
        headers: new Headers({
          "anthropic-ratelimit-unified-7d-utilization": "0.4",
          ...(organization ? { "anthropic-organization-id": organization } : {}),
        }),
      };
    }
    if (creditsResponse instanceof Error) throw creditsResponse;
    return creditsResponse;
  };
}

async function refreshClaudeWithCredits(creditsResponse, previousClaude = null) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "claude-credits-test-"));
  try {
    const previous = previousClaude
      ? successSnapshot(rateLimitResult(), new Date(Date.now() - 5 * 60_000), previousClaude)
      : null;
    const logPath = path.join(dir, "bridge.log");
    const snapshot = await refreshSnapshot(
      { readRateLimits: async () => rateLimitResult() },
      {
        credentialsPath: writeClaudeCredentials(dir),
        outputPath: path.join(dir, "usage.json"),
        logPath,
        pollMs: 30_000,
        claudePollMs: 5 * 60_000,
        fetchImpl: claudeCreditsFetch(creditsResponse),
      },
      previous,
      true,
    );
    return { snapshot, log: fs.existsSync(logPath) ? fs.readFileSync(logPath, "utf8") : "" };
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}
const creditsAnswer = (body) => ({ ok: true, text: async () => JSON.stringify(body) });

test("reads the Claude credit balance and its next expiry", () => {
  assert.deepEqual(normalizeClaudeCredits(claudeCreditsBody()), {
    balance: 25.5,
    currency: "USD",
    expiresAt: Date.parse("2027-12-27T00:00:00Z") / 1000,
  });
  // An account that never bought any answers with a zero and no date.
  assert.deepEqual(normalizeClaudeCredits(claudeCreditsBody(0, null)), { balance: 0, currency: "USD" });
});

test("does not guess at a Claude credit balance it cannot read", () => {
  const withCreditsAmount = (credits) => ({ ...claudeCreditsBody(), balance: { money: null, credits } });
  for (const body of [
    null,
    {},
    withCreditsAmount(null),
    withCreditsAmount({ amount_minor: "2550", exponent: 2 }),
    withCreditsAmount({ amount_minor: -1, exponent: 2 }),
    withCreditsAmount({ amount_minor: 2550 }),
    withCreditsAmount({ amount_minor: 2550, exponent: 40 }),
    { ...claudeCreditsBody(), currency: "dollars" },
  ]) {
    assert.throws(() => normalizeClaudeCredits(body), /no readable balance/);
  }
});

test("asks for the credits of the organization that answered the usage probe", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "claude-credits-request-test-"));
  try {
    const requests = [];
    const usage = await fetchClaudeRateLimits({
      credentialsPath: writeClaudeCredentials(dir),
      fetchImpl: claudeCreditsFetch(creditsAnswer(claudeCreditsBody()), requests),
      includeFable: false,
    });
    assert.equal(usage.credits.balance, 25.5);
    const request = requests.find(({ url }) => url === CREDITS_URL);
    assert.equal(request.init.method, "GET");
    assert.equal(request.init.headers.Authorization, "Bearer test-token");

    // Without a plain organization id there is no address to ask.
    for (const organization of [null, "../../v1/messages"]) {
      const others = [];
      const plain = await fetchClaudeRateLimits({
        credentialsPath: writeClaudeCredentials(dir),
        fetchImpl: claudeCreditsFetch(creditsAnswer(claudeCreditsBody()), others, organization),
        includeFable: false,
      });
      assert.equal("credits" in plain, false);
      assert.deepEqual(others.map(({ url }) => url), ["https://api.anthropic.com/v1/messages"]);
    }
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("a failed credits request keeps Claude healthy and the last balance for a day", async () => {
  const hoursAgo = (hours) => new Date(Date.now() - hours * 3600_000).toISOString();
  const previous = (hours) => ({ weekly: { usedPercent: 20 }, credits: { balance: 25.5, currency: "USD", fetchedAt: hoursAgo(hours) } });

  const recent = await refreshClaudeWithCredits({ ok: false, status: 403 }, previous(2));
  assert.equal(recent.snapshot.claude.status, "ok");
  assert.equal(recent.snapshot.claude.weekly.usedPercent, 40);
  assert.equal(recent.snapshot.claude.credits.balance, 25.5);
  assert.equal(Object.getOwnPropertySymbols(recent.snapshot.claude).length, 0);
  assert.match(recent.log, /claude_credits_unavailable/);
  assert.doesNotMatch(recent.log, /test-token|11111111-2222/);

  // An old balance is worse than none: nothing on the line would say how old it is.
  const old = await refreshClaudeWithCredits(new TypeError("fetch failed"), previous(25));
  assert.equal(old.snapshot.claude.status, "ok");
  assert.equal("credits" in old.snapshot.claude, false);

  const spent = await refreshClaudeWithCredits(creditsAnswer(claudeCreditsBody(0, null)), previous(2));
  assert.equal(spent.snapshot.claude.credits.balance, 0);
});

test("serves the Claude credit balance, currency and expiry and nothing else", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "claude-credits-server-test-"));
  const outputPath = path.join(dir, "usage.json");
  const claude = (credits) => ({ status: "ok", fetchedAt: new Date().toISOString(), weekly: { usedPercent: 3, resetsAt: 20 }, credits });
  const publish = (credits) => writeJsonAtomic(outputPath, { schemaVersion: 1, status: "ok", claude: claude(credits) });
  publish({ balance: 25.5, currency: "USD", expiresAt: 1829865600, fetchedAt: new Date().toISOString(), organization: "must-not-leak" });

  const server = await startSnapshotServer({ outputPath, port: 0 });
  const read = async () => (await fetch(`http://127.0.0.1:${server.address().port}/usage.json`)).json();
  try {
    assert.deepEqual((await read()).claude.credits, { balance: 25.5, currency: "USD", expiresAt: 1829865600 });
    publish({ balance: 25.5, currency: "must-not-leak", expiresAt: "soon" });
    assert.deepEqual((await read()).claude.credits, { balance: 25.5 });
  } finally {
    await new Promise((resolve, reject) =>
      server.close((error) => (error ? reject(error) : resolve())),
    );
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("preserves the last good usage values when a refresh fails", () => {
  const claude = {
    fiveHour: { usedPercent: 12, resetsAt: 100 },
    weekly: { usedPercent: 34, resetsAt: 200 },
  };
  const previous = successSnapshot(
    rateLimitResult(),
    new Date("2026-07-12T01:00:00Z"),
    claude,
  );
  const failed = failureSnapshot(
    previous,
    new Date("2026-07-12T01:01:00Z"),
  );

  assert.equal(failed.status, "error");
  assert.equal(failed.fetchedAt, previous.fetchedAt);
  assert.equal(failed.claude.fiveHour.usedPercent, claude.fiveHour.usedPercent);
  assert.equal(failed.claude.status, "error");
  assert.equal(failed.claude.fetchedAt, previous.fetchedAt);
  assert.equal(failed.codex.fiveHour.usedPercent, previous.codex.fiveHour.usedPercent);
  assert.equal(failed.codex.status, "error");
  assert.equal(failed.codex.fetchedAt, previous.fetchedAt);
  assert.equal(failed.lastAttemptAt, "2026-07-12T01:01:00.000Z");
  assert.equal(failed.error, "bridge_unavailable");
});

test("reports an error after both providers fail in sequence", () => {
  const previous = successSnapshot(
    rateLimitResult(),
    new Date("2026-07-12T01:00:00Z"),
    { fiveHour: { usedPercent: 10 }, weekly: { usedPercent: 20 } },
  );
  const claudeFailed = failureSnapshot(
    previous,
    new Date("2026-07-12T01:01:00Z"),
    "claude_unavailable",
    "claude",
  );
  const bothFailed = failureSnapshot(
    claudeFailed,
    new Date("2026-07-12T01:02:00Z"),
    "codex_unavailable",
    "codex",
  );

  assert.equal(claudeFailed.status, "partial");
  assert.equal(bothFailed.status, "error");
  assert.equal(bothFailed.claude.status, "error");
  assert.equal(bothFailed.codex.status, "error");
});

test("redacts the current home directory from snapshot errors", () => {
  assert.equal(
    errorMessage(
      new Error("Cannot read C:\\Users\\alice\\.claude\\.credentials.json"),
      "C:\\Users\\alice",
    ),
    "Cannot read %USERPROFILE%\\.claude\\.credentials.json",
  );
});

test("redacts secrets and absolute paths from diagnostic messages", () => {
  const message = diagnosticMessage(
    new Error(
      'Authorization: Bearer secret-token-123456 {"accessToken":"oauth-secret",' +
        '"refresh_token":"refresh-secret","id_token":"id-secret","api_key":"api-secret"} ' +
        "url=https://example.test/?access_token=query-secret " +
        "at D:\\Program Files\\Claude\\credentials.json and " +
        "\\\\server\\private share\\credentials.json and " +
        "C:\\Users\\alice\\.claude\\credentials.json",
    ),
    "C:\\Users\\alice",
  );

  assert.doesNotMatch(
    message,
    /secret-token|oauth-secret|refresh-secret|id-secret|api-secret|query-secret|Program Files|private share|C:\\Users\\alice/i,
  );
  assert.match(message, /REDACTED/);
});

test("records Codex stderr metadata without retaining its contents", () => {
  const server = new CodexAppServer();
  server.stderrBuffer = '{"accessToken":"oauth-secret-123456"} at D:\\Program Files\\Codex';

  const enriched = server.withDiagnostics(new Error("account/rateLimits/read failed"));

  assert.equal(enriched.message, "account/rateLimits/read failed");
  assert.equal(enriched.codexStderrBytes, Buffer.byteLength(server.stderrBuffer));
  assert.equal(enriched.codexStderrTruncated, false);
  assert.doesNotMatch(JSON.stringify(enriched), /oauth-secret|Program Files/i);
});

test("persists Codex stderr metadata without persisting stderr contents", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "bridge-log-test-"));
  const logPath = path.join(dir, "bridge.log");
  const server = new CodexAppServer();
  server.stderrBuffer = '{"refresh_token":"refresh-secret-123456"}';

  try {
    writeDiagnostic(logPath, "codex_session_failed", server.withDiagnostics(new Error("failed")));
    const record = JSON.parse(fs.readFileSync(logPath, "utf8"));
    assert.equal(record.codexStderrBytes, Buffer.byteLength(server.stderrBuffer));
    assert.equal(record.codexStderrTruncated, false);
    assert.doesNotMatch(JSON.stringify(record), /refresh-secret/i);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("writes bounded rotating diagnostic logs", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "bridge-log-test-"));
  const logPath = path.join(dir, "bridge.log");

  try {
    for (let index = 0; index < 12; index++) {
      writeDiagnostic(
        logPath,
        "provider_refresh_failed",
        new Error(`Bearer secret-token-${index} D:\\private\\credentials.json`),
        { provider: "claude" },
        { maxBytes: 512, now: new Date(`2026-07-12T01:00:${String(index).padStart(2, "0")}Z`) },
      );
    }

    const files = fs.readdirSync(dir).sort();
    assert.deepEqual(files, ["bridge.log", "bridge.log.1"]);
    for (const file of files) {
      const source = fs.readFileSync(path.join(dir, file), "utf8");
      assert.ok(Buffer.byteLength(source) <= 512);
      assert.doesNotMatch(source, /secret-token|D:\\private/i);
      for (const line of source.trim().split("\n")) assert.doesNotThrow(() => JSON.parse(line));
    }
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("reclaims a stale lock whose PID belongs to another process", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "bridge-lock-test-"));
  const lockPath = path.join(dir, "bridge.lock");
  const scriptPath = "C:\\bridge\\codex-usage-bridge.js";
  fs.writeFileSync(
    lockPath,
    JSON.stringify({ pid: 42, startedAt: "2026-07-12T00:00:00.000Z", scriptPath }),
    "utf8",
  );

  try {
    acquireLock(lockPath, {
      pid: 99,
      startedAt: "2026-07-12T01:00:00.000Z",
      scriptPath,
      probeProcess: () => ({
        commandLine: "C:\\Windows\\System32\\svchost.exe",
        startedAt: "2026-07-12T00:00:00.000Z",
      }),
    });
    assert.deepEqual(JSON.parse(fs.readFileSync(lockPath, "utf8")), {
      pid: 99,
      startedAt: "2026-07-12T01:00:00.000Z",
      scriptPath,
    });
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("keeps a lock owned by the same bridge process", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "bridge-lock-test-"));
  const lockPath = path.join(dir, "bridge.lock");
  const scriptPath = "C:\\bridge\\codex-usage-bridge.js";
  const startedAt = "2026-07-12T00:00:00.000Z";
  fs.writeFileSync(lockPath, JSON.stringify({ pid: 42, startedAt, scriptPath }), "utf8");

  try {
    assert.throws(
      () =>
        acquireLock(lockPath, {
          pid: 99,
          startedAt: "2026-07-12T01:00:00.000Z",
          scriptPath,
          probeProcess: () => ({
            commandLine: `node.exe "${scriptPath}"`,
            startedAt,
          }),
        }),
      /already running \(pid 42\)/,
    );
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("treats an already-running daemon as a successful no-op", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "bridge-lock-test-"));
  const bridgePath = path.resolve(__dirname, "../codex-usage-bridge.js");
  const outputPath = path.join(dir, "usage.json");
  const logPath = path.join(dir, "bridge.log");
  const lockPath = path.join(dir, "bridge.lock");
  const existingSnapshot = '{"status":"ok","marker":"unchanged"}\n';
  fs.writeFileSync(outputPath, existingSnapshot);
  acquireLock(lockPath, { scriptPath: bridgePath });

  try {
    const result = spawnSync(
      process.execPath,
      [
        bridgePath,
        "--output",
        outputPath,
        "--log",
        logPath,
        "--poll-ms",
        "5000",
        "--claude-poll-ms",
        "5000",
      ],
      { encoding: "utf8", timeout: 10_000 },
    );

    assert.equal(result.status, 0);
    assert.equal(result.stderr, "");
    assert.equal(fs.existsSync(logPath), false);
    assert.equal(fs.readFileSync(outputPath, "utf8"), existingSnapshot);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("keeps a legacy PID lock owned by the same process instance", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "bridge-lock-test-"));
  const lockPath = path.join(dir, "bridge.lock");
  fs.writeFileSync(lockPath, "42", "utf8");
  const lockCreatedAt = fs.statSync(lockPath).birthtime.toISOString();

  try {
    assert.throws(
      () =>
        acquireLock(lockPath, {
          pid: 99,
          probeProcess: () => ({ startedAt: lockCreatedAt }),
        }),
      /already running \(pid 42\)/,
    );
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("reclaims a legacy PID lock after the PID is reused", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "bridge-lock-test-"));
  const lockPath = path.join(dir, "bridge.lock");
  fs.writeFileSync(lockPath, "42", "utf8");
  const lockCreatedAt = fs.statSync(lockPath).birthtimeMs;

  try {
    acquireLock(lockPath, {
      pid: 99,
      probeProcess: () => ({ startedAt: new Date(lockCreatedAt + 60_000).toISOString() }),
    });
    assert.equal(JSON.parse(fs.readFileSync(lockPath, "utf8")).pid, 99);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("reclaims an old lock when Windows process identity cannot be verified", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "bridge-lock-test-"));
  const lockPath = path.join(dir, "bridge.lock");
  fs.writeFileSync(
    lockPath,
    JSON.stringify({
      pid: 42,
      startedAt: "2026-07-12T00:00:00.000Z",
      scriptPath: "C:\\bridge\\codex-usage-bridge.js",
    }),
    "utf8",
  );
  const old = new Date(Date.now() - 10 * 60_000);
  fs.utimesSync(lockPath, old, old);

  try {
    acquireLock(lockPath, {
      pid: 99,
      probeProcess: () => ({ unverified: true }),
      unverifiedLockTtlMs: 120_000,
    });
    assert.equal(JSON.parse(fs.readFileSync(lockPath, "utf8")).pid, 99);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("throttles provider refreshes independently during Codex restart backoff", () => {
  const provider = { fetchedAt: "2026-07-12T01:00:00.000Z", status: "ok" };

  assert.equal(providerRefreshDue(provider, new Date("2026-07-12T01:00:29.999Z"), 30_000), false);
  assert.equal(providerRefreshDue(provider, new Date("2026-07-12T01:00:30.000Z"), 30_000), true);
  assert.equal(providerRefreshDue(null, new Date("2026-07-12T01:00:00.000Z"), 30_000), true);
});

test("retries transient Claude failures while recent data remains usable", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "claude-retry-test-"));
  const credentialsPath = writeClaudeCredentials(dir);
  const outputPath = path.join(dir, "usage.json");
  const previous = successSnapshot(
    rateLimitResult(),
    new Date(Date.now() - 5 * 60_000),
    { fiveHour: { usedPercent: 10 }, weekly: { usedPercent: 20 } },
  );
  let claudeRequests = 0;
  const options = {
    credentialsPath,
    outputPath,
    pollMs: 30_000,
    claudePollMs: 5 * 60_000,
    fetchImpl: async (url) => {
      if (url.endsWith("/v1/messages")) claudeRequests++;
      throw new TypeError("fetch failed");
    },
  };
  const server = { readRateLimits: async () => rateLimitResult() };

  try {
    const firstFailure = await refreshSnapshot(server, options, previous, true);
    const firstAttemptAt = Date.parse(firstFailure.claude.lastAttemptAt);

    assert.equal(claudeRequests, 1);
    assert.equal(firstFailure.claude.status, "ok");
    assert.equal(firstFailure.claude.fetchedAt, previous.claude.fetchedAt);
    assert.equal(firstFailure.claude.error, undefined);
    assert.equal(
      providerRefreshDue(firstFailure.claude, new Date(firstAttemptAt + 29_999), 5 * 60_000),
      false,
    );
    assert.equal(
      providerRefreshDue(firstFailure.claude, new Date(firstAttemptAt + 30_000), 5 * 60_000),
      true,
    );

    const retryable = structuredClone(firstFailure);
    retryable.claude.lastAttemptAt = new Date(Date.now() - 30_001).toISOString();
    const secondFailure = await refreshSnapshot(server, options, retryable, true);
    const secondAttemptAt = Date.parse(secondFailure.claude.lastAttemptAt);

    assert.equal(claudeRequests, 2);
    assert.equal(
      providerRefreshDue(secondFailure.claude, new Date(secondAttemptAt + 59_999), 5 * 60_000),
      false,
    );
    assert.equal(
      providerRefreshDue(secondFailure.claude, new Date(secondAttemptAt + 60_000), 5 * 60_000),
      true,
    );

    const recoverable = structuredClone(secondFailure);
    recoverable.claude.lastAttemptAt = new Date(Date.now() - 60_001).toISOString();
    options.fetchImpl = async () => ({
      ok: true,
      headers: new Headers({
        "anthropic-ratelimit-unified-5h-utilization": "0.3",
        "anthropic-ratelimit-unified-7d-utilization": "0.4",
      }),
    });
    const recovered = await refreshSnapshot(server, options, recoverable, true);
    const recoveredAt = Date.parse(recovered.claude.fetchedAt);

    assert.equal(recovered.claude.status, "ok");
    assert.equal(recovered.claude._retryDelayMs, undefined);
    assert.equal(
      providerRefreshDue(recovered.claude, new Date(recoveredAt + 30_000), 5 * 60_000),
      false,
    );
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("keeps the normal Claude interval for non-transient failures", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "claude-retry-test-"));
  const credentialsPath = writeClaudeCredentials(dir);
  const outputPath = path.join(dir, "usage.json");
  const previous = successSnapshot(
    rateLimitResult(),
    new Date(Date.now() - 5 * 60_000),
    { fiveHour: { usedPercent: 10 }, weekly: { usedPercent: 20 } },
  );

  try {
    const snapshot = await refreshSnapshot(
      { readRateLimits: async () => rateLimitResult() },
      {
        credentialsPath,
        outputPath,
        pollMs: 30_000,
        claudePollMs: 5 * 60_000,
        fetchImpl: async () => ({
          ok: false,
          status: 401,
          headers: new Headers(),
        }),
      },
      previous,
      true,
    );
    const failedAt = Date.parse(snapshot.claude.lastAttemptAt);

    assert.equal(snapshot.claude.status, "error");
    assert.equal(
      providerRefreshDue(snapshot.claude, new Date(failedAt + 30_000), 5 * 60_000),
      false,
    );
    assert.equal(
      providerRefreshDue(snapshot.claude, new Date(failedAt + 5 * 60_000), 5 * 60_000),
      true,
    );
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("does not call Claude again before its poll interval during Codex restart backoff", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "partial-usage-test-"));
  const credentialsPath = writeClaudeCredentials(dir);
  const outputPath = path.join(dir, "usage.json");
  const previous = successSnapshot(
    rateLimitResult(),
    new Date("2026-07-12T01:00:00Z"),
    { fiveHour: { usedPercent: 10 }, weekly: { usedPercent: 20 } },
  );
  let claudeRequests = 0;
  const options = {
    credentialsPath,
    outputPath,
    pollMs: 30_000,
    claudePollMs: 30_000,
    fetchImpl: async (url) => {
      if (url.endsWith("/v1/messages")) claudeRequests++;
      return {
        ok: true,
        headers: new Headers({
          "anthropic-ratelimit-unified-5h-utilization": "0.3",
          "anthropic-ratelimit-unified-7d-utilization": "0.4",
        }),
      };
    },
  };

  try {
    const throttled = await refreshAfterCodexFailure(
      options,
      previous,
      new Error("Codex startup failed"),
      new Date("2026-07-12T01:00:01Z"),
    );
    assert.equal(claudeRequests, 0);
    assert.equal(throttled.claude.fetchedAt, previous.claude.fetchedAt);

    const refreshed = await refreshAfterCodexFailure(
      options,
      throttled,
      new Error("Codex startup failed"),
      new Date("2026-07-12T01:00:30Z"),
    );
    assert.equal(claudeRequests, 1);
    assert.equal(refreshed.claude.status, "ok");
    assert.equal(refreshed.codex.status, "error");
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test(
  "reads the current Windows process identity for lock validation",
  { skip: process.platform !== "win32" },
  () => {
    const identity = probeProcessIdentity(process.pid);

    assert.ok(Number.isFinite(Date.parse(identity.startedAt)));
  },
);

test("resolves the installed npm Codex entrypoint without a command shell", () => {
  const appData = path.join("C:", "Users", "test", "AppData", "Roaming");
  const expected = path.join(
    appData,
    "npm",
    "node_modules",
    "@openai",
    "codex",
    "bin",
    "codex.js",
  );

  const launch = resolveCodexLaunch({
    env: { APPDATA: appData },
    execPath: "C:\\Program Files\\nodejs\\node.exe",
    existsSync: (candidate) => candidate === expected,
    platform: "win32",
  });

  assert.equal(launch.command, "C:\\Program Files\\nodejs\\node.exe");
  assert.deepEqual(launch.args, [expected, "app-server", "--stdio"]);
});

test("terminates the full Windows process tree for shell-launched Codex commands", () => {
  const calls = [];
  let killedDirectly = false;
  const child = { pid: 42, killed: false, kill() { killedDirectly = true; } };

  terminateChildProcess(child, {
    platform: "win32",
    tree: true,
    spawnSyncImpl(command, args) {
      calls.push({ command, args });
      return { status: 0 };
    },
  });

  assert.equal(killedDirectly, false);
  assert.deepEqual(calls, [
    { command: "taskkill.exe", args: ["/PID", "42", "/T", "/F"] },
  ]);
});

test("writes snapshots atomically", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "codex-usage-bridge-test-"));
  const output = path.join(dir, "codex-usage.json");

  try {
    writeJsonAtomic(output, { schemaVersion: 1, status: "ok" });
    writeJsonAtomic(output, { schemaVersion: 1, status: "error" });
    assert.deepEqual(JSON.parse(fs.readFileSync(output, "utf8")), {
      schemaVersion: 1,
      status: "error",
    });
    assert.deepEqual(fs.readdirSync(dir), ["codex-usage.json"]);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("normalizes Claude utilization headers", () => {
  const headers = new Headers({
    "anthropic-ratelimit-unified-5h-utilization": "0.126",
    "anthropic-ratelimit-unified-7d-utilization": "0.734",
    "anthropic-ratelimit-unified-5h-reset": "100",
    "anthropic-ratelimit-unified-7d-reset": "200",
  });

  assert.deepEqual(normalizeClaudeHeaders(headers), {
    fiveHour: { usedPercent: 13, resetsAt: 100 },
    weekly: { usedPercent: 73, resetsAt: 200 },
  });
});

test("accepts Claude plans without a 5-hour window but rejects a response with no window", () => {
  // Ultra plans drop the whole 5h header group; the 7d window alone is a healthy probe.
  const weeklyOnly = new Headers({
    "anthropic-ratelimit-unified-7d-utilization": "0.17",
    "anthropic-ratelimit-unified-7d-reset": "1794628800",
    "anthropic-ratelimit-unified-representative-claim": "seven_day",
  });
  assert.deepEqual(normalizeClaudeHeaders(weeklyOnly), {
    weekly: { usedPercent: 17, resetsAt: 1794628800 },
  });
  assert.throws(
    () => normalizeClaudeHeaders(new Headers({ "anthropic-ratelimit-unified-status": "allowed" })),
    /missing the unified 5h and 7d/,
  );
});

function claudeUsageBody(limits) {
  return {
    five_hour: { utilization: 7, resets_at: "2026-11-13T05:30:00.997043+00:00" },
    seven_day: { utilization: 15, resets_at: "2026-11-14T04:00:00.997066+00:00" },
    limits: limits ?? [
      {
        kind: "session",
        group: "session",
        percent: 7,
        resets_at: "2026-11-13T05:30:00.997043+00:00",
        scope: null,
      },
      {
        kind: "weekly_all",
        group: "weekly",
        percent: 15,
        resets_at: "2026-11-14T04:00:00.997066+00:00",
        scope: null,
      },
      {
        kind: "weekly_scoped",
        group: "weekly",
        percent: 23,
        resets_at: "2026-11-14T04:00:00.997212+00:00",
        scope: { model: { id: "model-id-must-not-leak", display_name: "Fable" }, surface: null },
        is_active: true,
      },
    ],
  };
}

test("extracts only the Fable weekly window from the Claude usage limits", () => {
  assert.deepEqual(normalizeClaudeFableUsage(claudeUsageBody()), {
    weekly: { usedPercent: 23, resetsAt: Date.parse("2026-11-14T04:00:00Z") / 1000 },
  });
  // No model-scoped entry: the unscoped session/weekly windows must not be mistaken for Fable.
  assert.equal(normalizeClaudeFableUsage(claudeUsageBody(claudeUsageBody().limits.slice(0, 2))), null);
  assert.equal(normalizeClaudeFableUsage({}), null);
  assert.equal(normalizeClaudeFableUsage({ limits: "not-an-array" }), null);
  assert.equal(
    normalizeClaudeFableUsage(
      claudeUsageBody([
        { kind: "weekly_scoped", percent: 40, scope: { model: { display_name: "Opus" } } },
      ]),
    ),
    null,
  );
});

test("keeps Claude healthy when only the Fable usage request fails", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "claude-usage-test-"));
  const credentialsPath = writeClaudeCredentials(dir);
  const logPath = path.join(dir, "bridge.log");

  try {
    const usage = await fetchClaudeRateLimits({
      credentialsPath,
      logPath,
      fetchImpl: async (url) =>
        url === "https://api.anthropic.com/api/oauth/usage"
          ? { ok: false, status: 429 }
          : {
              ok: true,
              headers: new Headers({
                "anthropic-ratelimit-unified-5h-utilization": "0.2",
                "anthropic-ratelimit-unified-7d-utilization": "0.4",
              }),
            },
    });
    assert.equal(usage.fiveHour.usedPercent, 20);
    assert.equal(usage.fable, undefined);
    const diagnostic = JSON.parse(fs.readFileSync(logPath, "utf8"));
    assert.equal(diagnostic.event, "claude_fable_unavailable");
    assert.doesNotMatch(JSON.stringify(diagnostic), /test-token/);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

function claudeFableFetch(usageResponse) {
  return async (url) =>
    url === "https://api.anthropic.com/api/oauth/usage"
      ? usageResponse
      : {
          ok: true,
          headers: new Headers({
            "anthropic-ratelimit-unified-5h-utilization": "0.3",
            "anthropic-ratelimit-unified-7d-utilization": "0.4",
          }),
        };
}

async function refreshClaudeWithFable(previousClaude, usageResponse) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "claude-fable-retain-test-"));
  try {
    const previous = successSnapshot(
      rateLimitResult(),
      new Date(Date.now() - 5 * 60_000),
      previousClaude,
    );
    return await refreshSnapshot(
      { readRateLimits: async () => rateLimitResult() },
      {
        credentialsPath: writeClaudeCredentials(dir),
        outputPath: path.join(dir, "usage.json"),
        pollMs: 30_000,
        claudePollMs: 5 * 60_000,
        fetchImpl: claudeFableFetch(usageResponse),
      },
      previous,
      true,
    );
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

test("keeps the last good Fable window with its own timestamp when only Fable fails", async () => {
  const previousFable = {
    fetchedAt: "2026-11-13T02:30:20.000Z",
    weekly: { usedPercent: 25, resetsAt: 1794628800 },
  };
  const snapshot = await refreshClaudeWithFable(
    { fiveHour: { usedPercent: 10 }, weekly: { usedPercent: 20 }, fable: previousFable },
    { ok: false, status: 429 },
  );

  assert.equal(snapshot.claude.status, "ok");
  assert.equal(snapshot.claude.fiveHour.usedPercent, 30);
  assert.deepEqual(snapshot.claude.fable, previousFable);
  assert.notEqual(snapshot.claude.fetchedAt, previousFable.fetchedAt);
  assert.equal(Object.getOwnPropertySymbols(snapshot.claude).length, 0);
  // The failure schedules a Fable-only retry on the base poll interval.
  assert.equal(snapshot.claude._fableRetryDelayMs, 30_000);
  assert.ok(Number.isFinite(Date.parse(snapshot.claude._fableAttemptAt)));
});

test("dates a retained legacy Fable window by the previous Claude refresh", async () => {
  const snapshot = await refreshClaudeWithFable(
    { fiveHour: { usedPercent: 10 }, weekly: { usedPercent: 20 }, fable: { weekly: { usedPercent: 25 } } },
    { ok: false, status: 429 },
  );
  const previousFetchedAt = new Date(Date.now() - 5 * 60_000).toISOString();

  assert.equal(snapshot.claude.fable.weekly.usedPercent, 25);
  assert.ok(Date.parse(snapshot.claude.fable.fetchedAt) <= Date.parse(previousFetchedAt));
});

test("clears the Fable window when the usage response no longer reports one", async () => {
  const body = claudeUsageBody(claudeUsageBody().limits.slice(0, 2));
  const snapshot = await refreshClaudeWithFable(
    {
      fiveHour: { usedPercent: 10 },
      weekly: { usedPercent: 20 },
      fable: { fetchedAt: "2026-11-13T02:30:20.000Z", weekly: { usedPercent: 25 } },
    },
    { ok: true, text: async () => JSON.stringify(body) },
  );

  assert.equal(snapshot.claude.status, "ok");
  assert.equal(snapshot.claude.fable, undefined);
});

test("backs off Fable retries from the poll interval to at most two minutes", () => {
  assert.equal(nextFableRetryDelayMs(undefined, 30_000), 30_000);
  assert.equal(nextFableRetryDelayMs(30_000, 30_000), 60_000);
  assert.equal(nextFableRetryDelayMs(60_000, 30_000), 120_000);
  assert.equal(nextFableRetryDelayMs(120_000, 30_000), 120_000);
  assert.equal(nextFableRetryDelayMs(undefined, 5 * 60_000), 120_000);

  const now = new Date("2026-11-13T03:00:00.000Z");
  const claude = { status: "ok", _fableRetryDelayMs: 120_000 };
  const attemptedAgo = (ms) => ({ ...claude, _fableAttemptAt: new Date(now - ms).toISOString() });
  assert.equal(fableRetryDue(attemptedAgo(90_000), now), false);
  // Within a second of the delay counts as due so a retry never slips a whole poll tick.
  assert.equal(fableRetryDue(attemptedAgo(119_500), now), true);
  assert.equal(fableRetryDue({ ...attemptedAgo(600_000), status: "error" }, now), false);
  assert.equal(fableRetryDue({ status: "ok" }, now), false);
});

async function refreshFableBetweenClaudeProbes(claudeRetryState, usageResponse) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "claude-fable-retry-test-"));
  const logPath = path.join(dir, "bridge.log");
  const calls = [];
  try {
    // Claude was probed a minute ago, so only the Fable retry can be due.
    const previous = successSnapshot(rateLimitResult(), new Date(Date.now() - 60_000), {
      fiveHour: { usedPercent: 10 },
      weekly: { usedPercent: 20 },
      fable: { fetchedAt: "2026-11-13T02:30:20.000Z", weekly: { usedPercent: 25 } },
      ...claudeRetryState,
    });
    const fetchFable = claudeFableFetch(usageResponse);
    const snapshot = await refreshSnapshot(
      { readRateLimits: async () => rateLimitResult() },
      {
        credentialsPath: writeClaudeCredentials(dir),
        outputPath: path.join(dir, "usage.json"),
        logPath,
        pollMs: 30_000,
        claudePollMs: 5 * 60_000,
        fetchImpl: async (url) => {
          calls.push(url);
          return fetchFable(url);
        },
      },
      previous,
      true,
    );
    const log = fs.existsSync(logPath) ? fs.readFileSync(logPath, "utf8") : "";
    return { previous, snapshot, calls, log };
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

test("retries only the Fable request between Claude probes once its delay elapses", async () => {
  const { previous, snapshot, calls } = await refreshFableBetweenClaudeProbes(
    { _fableAttemptAt: new Date(Date.now() - 31_000).toISOString(), _fableRetryDelayMs: 30_000 },
    { ok: true, text: async () => JSON.stringify(claudeUsageBody()) },
  );

  assert.deepEqual(calls, ["https://api.anthropic.com/api/oauth/usage"]);
  assert.equal(snapshot.claude.status, "ok");
  assert.equal(snapshot.claude.fetchedAt, previous.claude.fetchedAt);
  assert.equal(snapshot.claude.fiveHour.usedPercent, 10);
  assert.equal(snapshot.claude.fable.weekly.usedPercent, 23);
  assert.ok(Date.parse(snapshot.claude.fable.fetchedAt) > Date.parse(previous.claude.fetchedAt));
  assert.equal(snapshot.claude._fableRetryDelayMs, undefined);
  assert.equal(snapshot.claude._fableAttemptAt, undefined);
});

test("waits for the Fable retry delay and backs off when the retry fails again", async () => {
  const early = await refreshFableBetweenClaudeProbes(
    { _fableAttemptAt: new Date(Date.now() - 10_000).toISOString(), _fableRetryDelayMs: 30_000 },
    { ok: false, status: 429 },
  );
  assert.deepEqual(early.calls, []);
  assert.deepEqual(early.snapshot.claude, early.previous.claude);

  const { previous, snapshot, calls, log } = await refreshFableBetweenClaudeProbes(
    { _fableAttemptAt: new Date(Date.now() - 61_000).toISOString(), _fableRetryDelayMs: 60_000 },
    { ok: false, status: 429 },
  );
  assert.deepEqual(calls, ["https://api.anthropic.com/api/oauth/usage"]);
  assert.equal(snapshot.claude.status, "ok");
  assert.equal(snapshot.claude.fetchedAt, previous.claude.fetchedAt);
  assert.deepEqual(snapshot.claude.fable, previous.claude.fable);
  assert.equal(snapshot.claude._fableRetryDelayMs, 120_000);
  assert.ok(Date.parse(snapshot.claude._fableAttemptAt) > Date.parse(previous.claude._fableAttemptAt));
  assert.match(log, /claude_fable_unavailable/);
  assert.doesNotMatch(log, /test-token/);
});

test("retries Fable while Codex is down even when Claude is not due", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "claude-fable-codex-down-test-"));
  const calls = [];
  try {
    const now = new Date();
    const previous = successSnapshot(rateLimitResult(), new Date(now - 60_000), {
      fiveHour: { usedPercent: 10 },
      weekly: { usedPercent: 20 },
      _fableAttemptAt: new Date(now - 31_000).toISOString(),
      _fableRetryDelayMs: 30_000,
    });
    const fetchFable = claudeFableFetch({
      ok: true,
      text: async () => JSON.stringify(claudeUsageBody()),
    });
    const snapshot = await refreshAfterCodexFailure(
      {
        credentialsPath: writeClaudeCredentials(dir),
        outputPath: path.join(dir, "usage.json"),
        pollMs: 30_000,
        claudePollMs: 5 * 60_000,
        antigravityEnabled: false,
        fetchImpl: async (url) => {
          calls.push(url);
          return fetchFable(url);
        },
      },
      previous,
      new Error("codex down"),
      now,
    );

    assert.deepEqual(calls, ["https://api.anthropic.com/api/oauth/usage"]);
    assert.equal(snapshot.codex.status, "error");
    assert.equal(snapshot.claude.fable.weekly.usedPercent, 23);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

function writeSharedUsageCache(dir, body, ageMs) {
  const cachePath = path.join(dir, "shared-usage.json");
  fs.writeFileSync(cachePath, typeof body === "string" ? body : JSON.stringify(body), "utf8");
  const modifiedAt = new Date(Date.now() - ageMs);
  fs.utimesSync(cachePath, modifiedAt, modifiedAt);
  return cachePath;
}

test("resolves the shared Claude usage cache path and lets it be turned off", () => {
  const fakeOs = { homedir: () => "C:\\Users\\example" };
  assert.equal(
    resolveClaudeUsageCachePath({}, fakeOs),
    path.join("C:\\Users\\example", ".claude", ".statusline-usage-cache.json"),
  );
  assert.equal(resolveClaudeUsageCachePath({ CLAUDE_USAGE_CACHE_PATH: "D:\\usage.json" }, fakeOs), "D:\\usage.json");
  assert.equal(resolveClaudeUsageCachePath({ CLAUDE_USAGE_CACHE_PATH: "0" }, fakeOs), null);
});

test("reads only a valid shared usage cache and dates it by its modification time", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "claude-shared-usage-test-"));
  try {
    const now = new Date();
    assert.equal(readSharedClaudeUsage(null, now), null);
    assert.equal(readSharedClaudeUsage(path.join(dir, "missing.json"), now), null);
    assert.equal(readSharedClaudeUsage(writeSharedUsageCache(dir, "{not json", 0), now), null);
    assert.equal(readSharedClaudeUsage(writeSharedUsageCache(dir, { error: "rate_limited" }, 0), now), null);

    const cachePath = writeSharedUsageCache(dir, claudeUsageBody(), 90_000);
    const shared = readSharedClaudeUsage(cachePath, now);
    assert.equal(shared.fable.weekly.usedPercent, 23);
    assert.ok(Math.abs(Date.parse(shared.fetchedAt) - (now - 90_000)) < 2_000);
    // A response without a Fable entry is still a valid reading that removes the row.
    const withoutFable = writeSharedUsageCache(dir, claudeUsageBody(claudeUsageBody().limits.slice(0, 2)), 0);
    assert.equal(readSharedClaudeUsage(withoutFable, now).fable, null);
    // A timestamp ahead of the bridge clock is capped so it cannot stay fresh forever.
    assert.equal(readSharedClaudeUsage(writeSharedUsageCache(dir, claudeUsageBody(), -60_000), now).fetchedAt, now.toISOString());
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

async function refreshWithSharedUsage({ claudeAgeMs, previousClaude, cacheBody, cacheAgeMs, usageResponse }) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "claude-shared-refresh-test-"));
  const calls = [];
  try {
    const previous = successSnapshot(rateLimitResult(), new Date(Date.now() - claudeAgeMs), previousClaude);
    const fetchClaude = claudeFableFetch(usageResponse ?? { ok: false, status: 429 });
    const snapshot = await refreshSnapshot(
      { readRateLimits: async () => rateLimitResult() },
      {
        credentialsPath: writeClaudeCredentials(dir),
        claudeUsageCachePath: writeSharedUsageCache(dir, cacheBody, cacheAgeMs),
        outputPath: path.join(dir, "usage.json"),
        pollMs: 30_000,
        claudePollMs: 5 * 60_000,
        fetchImpl: async (url) => {
          calls.push(url);
          return fetchClaude(url);
        },
      },
      previous,
      true,
    );
    return { previous, snapshot, calls };
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

test("probes Claude without a Fable request while the shared usage cache is fresh", async () => {
  const { snapshot, calls } = await refreshWithSharedUsage({
    claudeAgeMs: 5 * 60_000,
    previousClaude: {
      fiveHour: { usedPercent: 10 },
      weekly: { usedPercent: 20 },
      fable: { fetchedAt: "2026-11-13T02:30:20.000Z", weekly: { usedPercent: 25 } },
    },
    cacheBody: claudeUsageBody(),
    cacheAgeMs: 60_000,
  });

  assert.deepEqual(calls, ["https://api.anthropic.com/v1/messages"]);
  assert.equal(snapshot.claude.status, "ok");
  assert.equal(snapshot.claude.fiveHour.usedPercent, 30);
  assert.equal(snapshot.claude.fable.weekly.usedPercent, 23);
  assert.ok(Math.abs(Date.parse(snapshot.claude.fable.fetchedAt) - (Date.now() - 60_000)) < 2_000);
  // The bridge's own Fable request resumes when the cache turns five minutes old.
  assert.equal(snapshot.claude._fableAttemptAt, snapshot.claude.fable.fetchedAt);
  assert.equal(snapshot.claude._fableRetryDelayMs, 5 * 60_000);
});

test("adopts a fresh shared Fable reading between probes instead of retrying", async () => {
  const { previous, snapshot, calls } = await refreshWithSharedUsage({
    claudeAgeMs: 60_000,
    previousClaude: {
      fiveHour: { usedPercent: 10 },
      weekly: { usedPercent: 20 },
      fable: { fetchedAt: "2026-11-13T02:30:20.000Z", weekly: { usedPercent: 25 } },
      _fableAttemptAt: new Date(Date.now() - 31_000).toISOString(),
      _fableRetryDelayMs: 30_000,
    },
    cacheBody: claudeUsageBody(),
    cacheAgeMs: 10_000,
  });

  assert.deepEqual(calls, []);
  assert.equal(snapshot.claude.fetchedAt, previous.claude.fetchedAt);
  assert.equal(snapshot.claude.fiveHour.usedPercent, 10);
  assert.equal(snapshot.claude.fable.weekly.usedPercent, 23);
  assert.equal(snapshot.claude._fableRetryDelayMs, 5 * 60_000);
});

test("requests Fable itself once the shared cache is stale but keeps the newer cached window", async () => {
  const { snapshot, calls } = await refreshWithSharedUsage({
    claudeAgeMs: 60_000,
    previousClaude: {
      fiveHour: { usedPercent: 10 },
      weekly: { usedPercent: 20 },
      fable: { fetchedAt: "2026-11-13T02:30:20.000Z", weekly: { usedPercent: 25 } },
      _fableAttemptAt: new Date(Date.now() - 61_000).toISOString(),
      _fableRetryDelayMs: 60_000,
    },
    cacheBody: claudeUsageBody(),
    cacheAgeMs: 6 * 60_000,
  });

  assert.deepEqual(calls, ["https://api.anthropic.com/api/oauth/usage"]);
  assert.equal(snapshot.claude.fable.weekly.usedPercent, 23);
  assert.ok(Math.abs(Date.parse(snapshot.claude.fable.fetchedAt) - (Date.now() - 6 * 60_000)) < 2_000);
  // The failed request still backs off; the stale cache does not reset the schedule.
  assert.equal(snapshot.claude._fableRetryDelayMs, 120_000);
});

test("keeps the bridge's own Fable reading when it is newer than the shared cache", () => {
  const now = new Date("2026-11-13T03:00:00.000Z");
  const claude = {
    status: "ok",
    fable: { fetchedAt: "2026-11-13T02:59:00.000Z", weekly: { usedPercent: 30 } },
  };
  const shared = { fetchedAt: "2026-11-13T02:58:00.000Z", fable: { weekly: { usedPercent: 29 } } };
  assert.equal(adoptSharedFable(claude, shared, now), claude);
  assert.equal(adoptSharedFable(claude, null, now), claude);
  // A stale cache never invents a row the bridge does not already show.
  const stale = { fetchedAt: "2026-11-13T02:00:00.000Z", fable: { weekly: { usedPercent: 29 } } };
  assert.deepEqual(adoptSharedFable({ status: "ok" }, stale, now), { status: "ok" });
});

test("resolves the Claude credentials path without embedding a username", () => {
  assert.equal(
    resolveClaudeCredentialsPath({ CLAUDE_CREDENTIALS_PATH: "D:\\secrets\\claude.json" }),
    "D:\\secrets\\claude.json",
  );
  assert.equal(
    resolveClaudeCredentialsPath({}, { homedir: () => "C:\\Users\\test" }),
    path.join("C:\\Users\\test", ".claude", ".credentials.json"),
  );
});

test("fetches Claude usage from the bridge process", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "claude-usage-test-"));
  const credentialsPath = writeClaudeCredentials(dir);

  const requests = new Map();
  const fetchImpl = async (url, options) => {
    requests.set(url, options);
    if (url === "https://api.anthropic.com/api/oauth/usage") {
      return { ok: true, text: async () => JSON.stringify(claudeUsageBody()) };
    }
    return {
      ok: true,
      headers: new Headers({
        "anthropic-ratelimit-unified-5h-utilization": "0.2",
        "anthropic-ratelimit-unified-7d-utilization": "0.4",
        "anthropic-ratelimit-unified-5h-reset": "300",
        "anthropic-ratelimit-unified-7d-reset": "400",
      }),
    };
  };

  try {
    const usage = await fetchClaudeRateLimits({
      credentialsPath,
      fetchImpl,
      claudeModel: "claude-test-model",
    });
    const request = requests.get("https://api.anthropic.com/v1/messages");
    assert.equal(request.headers.Authorization, "Bearer test-token");
    assert.equal(request.headers["anthropic-beta"], undefined);
    assert.equal(request.signal instanceof AbortSignal, true);
    assert.equal(JSON.parse(request.body).model, "claude-test-model");
    const usageRequest = requests.get("https://api.anthropic.com/api/oauth/usage");
    assert.equal(usageRequest.method, "GET");
    assert.equal(usageRequest.headers.Authorization, "Bearer test-token");
    assert.equal(usageRequest.body, undefined);
    assert.deepEqual(usage.fiveHour, { usedPercent: 20, resetsAt: 300 });
    assert.deepEqual(usage.weekly, { usedPercent: 40, resetsAt: 400 });
    assert.deepEqual(usage.fable.weekly, {
      usedPercent: 23,
      resetsAt: Date.parse("2026-11-14T04:00:00Z") / 1000,
    });
    assert.ok(Number.isFinite(Date.parse(usage.fable.fetchedAt)));
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("classifies Claude HTTP failures before reading rate-limit headers", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "claude-usage-test-"));
  const credentialsPath = writeClaudeCredentials(dir);

  try {
    for (const [status, code] of [
      [401, "claude_auth_failed"],
      [403, "claude_auth_failed"],
      [429, "claude_rate_limited"],
      [500, "claude_service_unavailable"],
    ]) {
      await assert.rejects(
        fetchClaudeRateLimits({
          credentialsPath,
          fetchImpl: async () => ({
            ok: false,
            status,
            headers: new Headers({ "request-id": "request-123" }),
          }),
        }),
        (error) =>
          error.code === code &&
          error.httpStatus === status &&
          error.requestId === "request-123" &&
          !error.message.includes("rate-limit-unified"),
      );
    }
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("keeps a healthy Codex session when only Claude refresh fails", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "partial-usage-test-"));
  const credentialsPath = writeClaudeCredentials(dir);
  const outputPath = path.join(dir, "usage.json");
  const previous = successSnapshot(
    rateLimitResult(),
    new Date("2026-07-12T01:00:00Z"),
    { fiveHour: { usedPercent: 10 }, weekly: { usedPercent: 20 } },
  );
  let codexReads = 0;
  const current = rateLimitResult();
  current.rateLimitsByLimitId.codex.primary.usedPercent = 66;
  current.rateLimitsByLimitId.codex.secondary.usedPercent = 44;
  const server = {
    async readRateLimits() {
      codexReads++;
      return current;
    },
  };

  try {
    const snapshot = await refreshSnapshot(
      server,
      {
        credentialsPath,
        fetchImpl: async () => {
          throw new Error("Claude temporarily unavailable");
        },
        outputPath,
      },
      previous,
      true,
    );
    assert.equal(codexReads, 1);
    assert.equal(snapshot.status, "partial");
    assert.equal(snapshot.error, "claude_unavailable");
    assert.equal(snapshot.claude.status, "error");
    assert.equal(snapshot.claude.fiveHour.usedPercent, 10);
    assert.equal(snapshot.codex.status, "ok");
    assert.equal(snapshot.codex.fiveHour.usedPercent, 66);
    assert.equal(snapshot.codex.weekly.usedPercent, 44);
    assert.deepEqual(JSON.parse(fs.readFileSync(outputPath, "utf8")), snapshot);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("refreshes Codex without charging another Claude request before the Claude interval", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "partial-usage-test-"));
  const credentialsPath = writeClaudeCredentials(dir);
  const outputPath = path.join(dir, "usage.json");
  const now = new Date();
  const previous = successSnapshot(
    rateLimitResult(),
    now,
    { fiveHour: { usedPercent: 10 }, weekly: { usedPercent: 20 } },
  );
  const current = rateLimitResult();
  current.rateLimitsByLimitId.codex.primary.usedPercent = 77;
  let claudeRequests = 0;

  try {
    const snapshot = await refreshSnapshot(
      { readRateLimits: async () => current },
      {
        credentialsPath,
        outputPath,
        claudePollMs: 5 * 60_000,
        fetchImpl: async () => {
          claudeRequests++;
          throw new Error("Claude should not have been called");
        },
      },
      previous,
      true,
    );

    assert.equal(claudeRequests, 0);
    assert.equal(snapshot.status, "ok");
    assert.equal(snapshot.codex.fiveHour.usedPercent, 77);
    assert.equal(snapshot.claude.fiveHour.usedPercent, 10);
    assert.equal(snapshot.claude.fetchedAt, previous.claude.fetchedAt);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("keeps a healthy Claude session when only Codex refresh fails", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "partial-usage-test-"));
  const credentialsPath = writeClaudeCredentials(dir);
  const outputPath = path.join(dir, "usage.json");
  const logPath = path.join(dir, "bridge.log");
  const previous = successSnapshot(
    rateLimitResult(),
    new Date("2026-07-12T01:00:00Z"),
    { fiveHour: { usedPercent: 10 }, weekly: { usedPercent: 20 } },
  );
  const server = new CodexAppServer();
  server.stderrBuffer = '{"accessToken":"codex-stderr-secret"}';
  server.readRateLimits = async () => {
    throw new Error("Codex temporarily unavailable");
  };

  try {
    const snapshot = await refreshSnapshot(
      server,
      {
        credentialsPath,
        fetchImpl: async () => ({
          ok: true,
          headers: new Headers({
            "anthropic-ratelimit-unified-5h-utilization": "0.7",
            "anthropic-ratelimit-unified-7d-utilization": "0.8",
          }),
        }),
        outputPath,
        logPath,
      },
      previous,
      true,
    );

    assert.equal(snapshot.status, "partial");
    assert.equal(snapshot.error, "codex_unavailable");
    assert.equal(snapshot.claude.status, "ok");
    assert.equal(snapshot.claude.fiveHour.usedPercent, 70);
    assert.equal(snapshot.claude.weekly.usedPercent, 80);
    assert.equal(snapshot.codex.status, "error");
    assert.equal(snapshot.codex.fiveHour.usedPercent, 6);
    assert.equal(shouldRestartCodex(snapshot), true);
    assert.deepEqual(JSON.parse(fs.readFileSync(outputPath, "utf8")), snapshot);
    const log = fs.readFileSync(logPath, "utf8");
    const diagnostic = log
      .trim()
      .split("\n")
      .map((line) => JSON.parse(line))
      .find((entry) => entry.provider === "codex");
    assert.equal(diagnostic.codexStderrBytes, Buffer.byteLength(server.stderrBuffer));
    assert.doesNotMatch(log, /codex-stderr-secret/i);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("serves the sanitized snapshot only on loopback", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "usage-server-test-"));
  const outputPath = path.join(dir, "usage.json");
  writeJsonAtomic(outputPath, {
    schemaVersion: 1,
    status: "ok",
    claude: { fiveHour: { usedPercent: 1 } },
  });

  const server = await startSnapshotServer({ outputPath, port: 0 });
  try {
    const address = server.address();
    assert.equal(address.address, "127.0.0.1");
    const response = await fetch(`http://127.0.0.1:${address.port}/usage.json`);
    assert.equal(response.status, 200);
    assert.equal(response.headers.get("access-control-allow-origin"), null);
    assert.equal(response.headers.get("cache-control"), "no-store");
    assert.equal((await response.json()).schemaVersion, 1);

    writeJsonAtomic(outputPath, {
      schemaVersion: 1,
      status: "ok",
      accessToken: "must-not-leak",
      claude: {
        status: "ok",
        fetchedAt: new Date().toISOString(),
        _retryDelayMs: 30_000,
        fiveHour: { usedPercent: 1, resetsAt: 2, secret: "must-not-leak" },
        weekly: { usedPercent: 3, resetsAt: 4 },
      },
    });
    const sanitized = await fetch(`http://127.0.0.1:${address.port}/usage.json`);
    const sanitizedText = await sanitized.text();
    assert.equal(sanitized.status, 200);
    assert.doesNotMatch(sanitizedText, /must-not-leak|accessToken|secret|_retryDelayMs/);

    fs.writeFileSync(outputPath, "not-json", "utf8");
    const corrupted = await fetch(`http://127.0.0.1:${address.port}/usage.json`);
    assert.equal(corrupted.status, 503);
    writeJsonAtomic(outputPath, { schemaVersion: 1, status: "ok" });

    const missing = await fetch(`http://127.0.0.1:${address.port}/other`);
    assert.equal(missing.status, 404);

    const renderer = await fetch(`http://127.0.0.1:${address.port}/usage.json`, {
      headers: { Origin: "nexus-app://y70" },
    });
    assert.equal(renderer.status, 200);
    assert.equal(renderer.headers.get("access-control-allow-origin"), "nexus-app://y70");

    const untrusted = await fetch(`http://127.0.0.1:${address.port}/usage.json`, {
      headers: { Origin: "https://example.com" },
    });
    assert.equal(untrusted.status, 403);
    assert.equal(untrusted.headers.get("access-control-allow-origin"), null);
  } finally {
    await new Promise((resolve, reject) =>
      server.close((error) => (error ? reject(error) : resolve())),
    );
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

function kimiAccessToken(clientId = "test-client-id") {
  const payload = Buffer.from(JSON.stringify({ client_id: clientId }), "utf8").toString(
    "base64url",
  );
  return `header.${payload}.signature`;
}

function writeKimiCredentials(dir, overrides = {}) {
  const credentialsPath = path.join(dir, "kimi-code.json");
  fs.writeFileSync(
    credentialsPath,
    JSON.stringify({
      access_token: kimiAccessToken(),
      refresh_token: "refresh-token",
      expires_at: Math.floor(Date.now() / 1000) + 3600,
      scope: "kimi-code",
      token_type: "Bearer",
      ...overrides,
    }),
    "utf8",
  );
  return credentialsPath;
}

function kimiUsageBody() {
  return {
    user: { userId: "user-1", membership: { level: "LEVEL_ADVANCED" } },
    usage: { limit: "100", remaining: "75", resetTime: "2026-07-26T07:35:48.849911Z" },
    limits: [
      {
        window: { duration: 300, timeUnit: "TIME_UNIT_MINUTE" },
        detail: { limit: "100", used: "25", remaining: "75", resetTime: "2026-07-19T12:35:48.849911Z" },
      },
    ],
  };
}

function kimiFetchOk(body = kimiUsageBody()) {
  return async () => ({ ok: true, json: async () => body });
}

test("normalizes Kimi 5h and weekly quota windows", () => {
  const usage = normalizeKimiUsage(kimiUsageBody());

  assert.equal(usage.fiveHour.usedPercent, 25);
  assert.equal(usage.fiveHour.windowDurationMins, 300);
  assert.equal(usage.fiveHour.resetsAt, Math.floor(Date.parse("2026-07-19T12:35:48.849911Z") / 1000));
  assert.equal(usage.weekly.usedPercent, 25);
  assert.equal(usage.weekly.windowDurationMins, 10080);
  assert.equal(usage.weekly.resetsAt, Math.floor(Date.parse("2026-07-26T07:35:48.849911Z") / 1000));
});

test("reports an idle Kimi five-hour window when the limiter is absent", () => {
  const body = kimiUsageBody();
  body.limits = [];
  const usage = normalizeKimiUsage(body);

  assert.equal(usage.fiveHour.usedPercent, 0);
  assert.equal(usage.fiveHour.resetsAt, null);
  assert.equal(usage.fiveHour.windowDurationMins, 300);
});

test("clamps an over-returned Kimi weekly quota to zero percent", () => {
  const body = kimiUsageBody();
  body.usage.remaining = "120";

  assert.equal(normalizeKimiUsage(body).weekly.usedPercent, 0);
});

test("rejects a Kimi response without the weekly quota", () => {
  assert.throws(() => normalizeKimiUsage({ limits: [] }), /missing the weekly quota/);
});

test("resolves the Kimi credentials path without embedding a username", () => {
  const fakeHome = path.join(os.tmpdir(), "kimi-home-test");
  const resolved = resolveKimiCredentialsPath({}, { homedir: () => fakeHome });

  assert.equal(resolved, path.join(fakeHome, ".kimi-code", "credentials", "kimi-code.json"));
  assert.equal(resolveKimiCredentialsPath({ KIMI_CREDENTIALS_PATH: "custom.json" }), "custom.json");
});

test("uses the fresh Kimi access token without a refresh grant", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "kimi-usage-test-"));
  const credentialsPath = writeKimiCredentials(dir);
  const calls = [];

  try {
    const body = await fetchKimiUsage({
      credentialsPath,
      fetchImpl: async (url, init) => {
        calls.push({ url, init });
        return { ok: true, json: async () => kimiUsageBody() };
      },
    });

    assert.equal(body.usage.remaining, "75");
    assert.equal(calls.length, 1);
    assert.equal(calls[0].url, "https://api.kimi.com/coding/v1/usages");
    assert.match(calls[0].init.headers.Authorization, /^Bearer header\./);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("refreshes an expired Kimi token and writes the rotated credentials back", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "kimi-usage-test-"));
  const credentialsPath = writeKimiCredentials(dir, {
    expires_at: Math.floor(Date.now() / 1000) - 10,
    custom_field: "keep-me",
  });
  const calls = [];

  try {
    const body = await fetchKimiUsage({
      credentialsPath,
      fetchImpl: async (url, init) => {
        calls.push({ url, init });
        if (url === "https://auth.kimi.com/api/oauth/token") {
          return {
            ok: true,
            json: async () => ({
              access_token: "new-access-token",
              refresh_token: "new-refresh-token",
              expires_in: 900,
            }),
          };
        }
        return { ok: true, json: async () => kimiUsageBody() };
      },
    });

    assert.equal(body.usage.remaining, "75");
    assert.equal(calls.length, 2);
    assert.equal(calls[0].url, "https://auth.kimi.com/api/oauth/token");
    assert.match(
      calls[0].init.headers["Content-Type"],
      /^application\/x-www-form-urlencoded/,
    );
    const grant = new URLSearchParams(calls[0].init.body);
    assert.equal(grant.get("grant_type"), "refresh_token");
    assert.equal(grant.get("refresh_token"), "refresh-token");
    assert.equal(grant.get("client_id"), "test-client-id");
    assert.equal(calls[1].init.headers.Authorization, "Bearer new-access-token");

    const written = JSON.parse(fs.readFileSync(credentialsPath, "utf8"));
    assert.equal(written.access_token, "new-access-token");
    assert.equal(written.refresh_token, "new-refresh-token");
    assert.equal(written.custom_field, "keep-me");
    assert.equal(written.scope, "kimi-code");
    assert.ok(written.expires_at > Math.floor(Date.now() / 1000) + 800);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("proactively refreshes a Kimi token with under ten minutes remaining", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "kimi-usage-test-"));
  const credentialsPath = writeKimiCredentials(dir, {
    expires_at: Math.floor(Date.now() / 1000) + 8 * 60,
  });
  const calls = [];

  try {
    const body = await fetchKimiUsage({
      credentialsPath,
      fetchImpl: async (url, init) => {
        calls.push({ url, init });
        if (url === "https://auth.kimi.com/api/oauth/token") {
          return {
            ok: true,
            json: async () => ({ access_token: "rotated-access-token", expires_in: 900 }),
          };
        }
        return { ok: true, json: async () => kimiUsageBody() };
      },
    });

    assert.equal(body.usage.remaining, "75");
    assert.equal(calls.length, 2);
    assert.equal(calls[0].url, "https://auth.kimi.com/api/oauth/token");
    assert.equal(calls[1].init.headers.Authorization, "Bearer rotated-access-token");
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("retries a rejected Kimi token with the credentials rotated on disk", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "kimi-usage-test-"));
  const credentialsPath = writeKimiCredentials(dir);
  const seen = [];

  try {
    const body = await fetchKimiUsage({
      credentialsPath,
      fetchImpl: async (url, init) => {
        seen.push(init.headers.Authorization);
        if (seen.length === 1) {
          writeKimiCredentials(dir, { access_token: "rotated-access-token" });
          return { ok: false, status: 401 };
        }
        return { ok: true, json: async () => kimiUsageBody() };
      },
    });

    assert.equal(body.usage.remaining, "75");
    assert.deepEqual(seen, [seen[0], "Bearer rotated-access-token"]);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("surfaces a coded error when the Kimi refresh grant is rejected", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "kimi-usage-test-"));
  const credentialsPath = writeKimiCredentials(dir, {
    expires_at: Math.floor(Date.now() / 1000) - 10,
  });

  try {
    await assert.rejects(
      fetchKimiUsage({
        credentialsPath,
        fetchImpl: async () => ({ ok: false, status: 400 }),
      }),
      (error) => {
        assert.equal(error.code, "kimi_auth_failed");
        assert.equal(error.httpStatus, 400);
        return true;
      },
    );
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("omits the Kimi provider without degrading the snapshot when credentials are absent", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "kimi-disabled-test-"));
  const credentialsPath = writeClaudeCredentials(dir);
  const outputPath = path.join(dir, "usage.json");
  const logPath = path.join(dir, "bridge.log");
  const options = {
    credentialsPath,
    kimiCredentialsPath: path.join(dir, "missing-kimi.json"),
    outputPath,
    logPath,
    pollMs: 30_000,
    claudePollMs: 5 * 60_000,
    fetchImpl: async () => ({
      ok: true,
      headers: new Headers({
        "anthropic-ratelimit-unified-5h-utilization": "0.1",
        "anthropic-ratelimit-unified-7d-utilization": "0.2",
      }),
    }),
  };
  const server = { readRateLimits: async () => rateLimitResult() };

  try {
    const snapshot = await refreshSnapshot(server, options, null, true);
    assert.equal(snapshot.status, "ok");
    assert.equal(snapshot.kimi, undefined);

    await refreshSnapshot(server, options, snapshot, true);
    const diagnostics = fs
      .readFileSync(logPath, "utf8")
      .trim()
      .split("\n")
      .map((line) => JSON.parse(line));
    const disabledEvents = diagnostics.filter((entry) => entry.event === "kimi_provider_disabled");
    assert.equal(disabledEvents.length, 1);
    assert.equal(disabledEvents[0].provider, "kimi");
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("keeps the last good Kimi usage when a refresh fails", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "kimi-failure-test-"));
  const credentialsPath = writeClaudeCredentials(dir);
  const kimiCredentialsPath = writeKimiCredentials(dir);
  const outputPath = path.join(dir, "usage.json");
  const previous = successSnapshot(
    rateLimitResult(),
    new Date("2026-07-12T01:00:00Z"),
    { fiveHour: { usedPercent: 10 }, weekly: { usedPercent: 20 } },
  );
  previous.kimi = {
    status: "ok",
    fetchedAt: "2026-07-12T01:00:00.000Z",
    fiveHour: { usedPercent: 11, resetsAt: 111, windowDurationMins: 300 },
    weekly: { usedPercent: 22, resetsAt: 222, windowDurationMins: 10080 },
  };

  try {
    const snapshot = await refreshSnapshot(
      { readRateLimits: async () => rateLimitResult() },
      {
        credentialsPath,
        kimiCredentialsPath,
        outputPath,
        pollMs: 30_000,
        claudePollMs: 5 * 60_000,
        fetchImpl: async () => ({
          ok: true,
          headers: new Headers({
            "anthropic-ratelimit-unified-5h-utilization": "0.3",
            "anthropic-ratelimit-unified-7d-utilization": "0.4",
          }),
        }),
        kimiFetchImpl: async () => ({ ok: false, status: 500 }),
      },
      previous,
      true,
    );

    assert.equal(snapshot.status, "partial");
    assert.equal(snapshot.error, "kimi_unavailable");
    assert.equal(snapshot.claude.status, "ok");
    assert.equal(snapshot.codex.status, "ok");
    assert.equal(snapshot.kimi.status, "error");
    assert.equal(snapshot.kimi.error, "kimi_unavailable");
    assert.equal(snapshot.kimi.fiveHour.usedPercent, 11);
    assert.equal(snapshot.kimi.weekly.usedPercent, 22);
    assert.equal(snapshot.kimi.fetchedAt, previous.kimi.fetchedAt);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("serves the sanitized Kimi provider on loopback without leaking account fields", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "usage-server-test-"));
  const outputPath = path.join(dir, "usage.json");
  writeJsonAtomic(outputPath, {
    schemaVersion: 1,
    status: "ok",
    kimi: {
      status: "ok",
      fetchedAt: new Date().toISOString(),
      fiveHour: { usedPercent: 5, resetsAt: 10, windowDurationMins: 300, secret: "must-not-leak" },
      weekly: { usedPercent: 15, resetsAt: 20, windowDurationMins: 10080 },
      userId: "must-not-leak",
    },
  });

  const server = await startSnapshotServer({ outputPath, port: 0 });
  try {
    const address = server.address();
    const response = await fetch(`http://127.0.0.1:${address.port}/usage.json`);
    const text = await response.text();

    assert.equal(response.status, 200);
    assert.doesNotMatch(text, /must-not-leak|userId|secret/);
    const kimi = JSON.parse(text).kimi;
    assert.equal(kimi.fiveHour.usedPercent, 5);
    assert.equal(kimi.fiveHour.windowDurationMins, 300);
    assert.equal(kimi.weekly.usedPercent, 15);
  } finally {
    await new Promise((resolve, reject) =>
      server.close((error) => (error ? reject(error) : resolve())),
    );
    fs.rmSync(dir, { recursive: true, force: true });
  }
});
function antigravityQuotaBody() {
  return {
    response: {
      groups: [
        {
          displayName: "Gemini Models",
          buckets: [
            {
              bucketId: "gemini-weekly",
              remainingFraction: 0.75,
              resetTime: "2026-08-06T05:24:15Z",
            },
            {
              bucketId: "gemini-5h",
              remainingFraction: 0.6,
              resetTime: "2026-07-30T11:22:22Z",
            },
          ],
        },
        {
          displayName: "Claude and GPT models",
          buckets: [
            {
              bucketId: "3p-weekly",
              remainingFraction: 1,
              resetTime: "2026-08-06T06:33:03Z",
            },
            {
              bucketId: "3p-5h",
              remainingFraction: 0.25,
              resetTime: "2026-07-30T11:33:03Z",
            },
          ],
        },
      ],
    },
  };
}

test("normalizes Antigravity Gemini and third-party quota pools", () => {
  const usage = normalizeAntigravityUsage(antigravityQuotaBody());

  assert.deepEqual(usage.fiveHour, {
    usedPercent: 40,
    resetsAt: Math.floor(Date.parse("2026-07-30T11:22:22Z") / 1000),
    windowDurationMins: 300,
  });
  assert.deepEqual(usage.weekly, {
    usedPercent: 25,
    resetsAt: Math.floor(Date.parse("2026-08-06T05:24:15Z") / 1000),
    windowDurationMins: 10080,
  });
  assert.equal(usage.thirdParty.fiveHour.usedPercent, 75);
  assert.equal(usage.thirdParty.weekly.usedPercent, 0);
});

test("discovers Antigravity loopback ports without embedding machine paths", () => {
  let invocation;
  const servers = discoverAntigravityServers({
    env: { SYSTEMROOT: "C:\\Windows" },
    spawnSyncImpl: (file, args, options) => {
      invocation = { file, args, options };
      return {
        status: 0,
        stdout: JSON.stringify([
          {
            pid: 1234,
            csrfToken: "ephemeral-session-token",
            ports: [9467, 9466, 9466],
            extensionServerPort: null,
            extensionServerCsrfToken: null,
          },
          {
            pid: 5678,
            csrfToken: "extension-fallback-token",
            ports: [],
            extensionServerPort: 9468,
            extensionServerCsrfToken: "extension-server-token",
          },
        ]),
      };
    },
  });

  assert.equal(invocation.file, "pwsh.exe");
  assert.equal(invocation.options.windowsHide, true);
  assert.match(invocation.args.at(-1), /Get-NetTCPConnection/);
  assert.deepEqual(servers, [
    {
      pid: 1234,
      csrfToken: "ephemeral-session-token",
      ports: [9467, 9466],
      extensionServerPort: null,
      extensionServerCsrfToken: null,
    },
    {
      pid: 5678,
      csrfToken: "extension-fallback-token",
      ports: [],
      extensionServerPort: 9468,
      extensionServerCsrfToken: "extension-server-token",
    },
  ]);
});

test("resolves PowerShell 7 outside the scheduled task PATH", () => {
  let executable;
  const expected = "C:\\Program Files\\PowerShell\\7\\pwsh.exe";
  const servers = discoverAntigravityServers({
    env: {
      PROGRAMFILES: "C:\\Program Files",
      PATH: "C:\\Windows\\System32",
    },
    existsSyncImpl: (candidate) => candidate === expected,
    spawnSyncImpl: (file) => {
      executable = file;
      return {
        status: 0,
        stdout: JSON.stringify([
          {
            pid: 1234,
            csrfToken: "ephemeral-session-token",
            ports: [9467],
            extensionServerPort: null,
            extensionServerCsrfToken: null,
          },
        ]),
      };
    },
  });

  assert.equal(executable, expected);
  assert.equal(servers.length, 1);
});

test("probes Antigravity API ports until quota summary succeeds", async () => {
  const calls = [];
  const body = antigravityQuotaBody();
  const result = await fetchAntigravityUsage({
    discoverImpl: () => [
      {
        pid: 1234,
        csrfToken: "ephemeral-session-token",
        ports: [9467, 9466],
        extensionServerPort: null,
        extensionServerCsrfToken: null,
      },
    ],
    requestImpl: async (options) => {
      calls.push(options);
      if (options.port === 9467) {
        const error = new Error("not the connect port");
        error.code = "antigravity_endpoint_unavailable";
        throw error;
      }
      return body;
    },
  });

  assert.equal(result, body);
  assert.deepEqual(calls.map(({ protocol, port }) => ({ protocol, port })), [
    { protocol: "https:", port: 9467 },
    { protocol: "https:", port: 9466 },
  ]);
  assert.equal(calls[1].csrfToken, "ephemeral-session-token");
});

test("omits Antigravity without degrading the snapshot when the app is not running", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "antigravity-disabled-test-"));
  const credentialsPath = writeClaudeCredentials(dir);
  const outputPath = path.join(dir, "usage.json");
  const logPath = path.join(dir, "bridge.log");
  let attempts = 0;
  const options = {
    credentialsPath,
    outputPath,
    logPath,
    pollMs: 30_000,
    claudePollMs: 5 * 60_000,
    antigravityPollMs: 5 * 60_000,
    antigravityEnabled: true,
    fetchImpl: async () => ({
      ok: true,
      headers: new Headers({
        "anthropic-ratelimit-unified-5h-utilization": "0.1",
        "anthropic-ratelimit-unified-7d-utilization": "0.2",
      }),
    }),
    antigravityFetchImpl: async () => {
      attempts += 1;
      const error = new Error("not running");
      error.code = "antigravity_not_running";
      throw error;
    },
  };
  const server = { readRateLimits: async () => rateLimitResult() };

  try {
    const snapshot = await refreshSnapshot(server, options, null, true);
    assert.equal(snapshot.status, "ok");
    assert.equal(snapshot.antigravity, undefined);

    await refreshSnapshot(server, options, snapshot, true);
    const diagnostics = fs
      .readFileSync(logPath, "utf8")
      .trim()
      .split("\n")
      .map((line) => JSON.parse(line));
    assert.equal(attempts, 2);
    assert.equal(
      diagnostics.filter((entry) => entry.event === "antigravity_provider_disabled").length,
      1,
    );
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("keeps the last good Antigravity quota when the local API fails", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "antigravity-failure-test-"));
  const credentialsPath = writeClaudeCredentials(dir);
  const outputPath = path.join(dir, "usage.json");
  const previous = successSnapshot(
    rateLimitResult(),
    new Date("2026-07-12T01:00:00Z"),
    { fiveHour: { usedPercent: 10 }, weekly: { usedPercent: 20 } },
  );
  previous.antigravity = {
    status: "ok",
    fetchedAt: "2026-07-12T01:00:00.000Z",
    fiveHour: { usedPercent: 11, resetsAt: 111, windowDurationMins: 300 },
    weekly: { usedPercent: 22, resetsAt: 222, windowDurationMins: 10080 },
    thirdParty: {
      fiveHour: { usedPercent: 33, resetsAt: 333, windowDurationMins: 300 },
      weekly: { usedPercent: 44, resetsAt: 444, windowDurationMins: 10080 },
    },
  };

  try {
    const snapshot = await refreshSnapshot(
      { readRateLimits: async () => rateLimitResult() },
      {
        credentialsPath,
        outputPath,
        pollMs: 30_000,
        claudePollMs: 5 * 60_000,
        antigravityPollMs: 5 * 60_000,
        antigravityEnabled: true,
        fetchImpl: async () => ({
          ok: true,
          headers: new Headers({
            "anthropic-ratelimit-unified-5h-utilization": "0.3",
            "anthropic-ratelimit-unified-7d-utilization": "0.4",
          }),
        }),
        antigravityFetchImpl: async () => {
          const error = new Error("temporarily unavailable");
          error.code = "antigravity_service_unavailable";
          throw error;
        },
      },
      previous,
      true,
    );

    assert.equal(snapshot.status, "partial");
    assert.equal(snapshot.error, "antigravity_unavailable");
    assert.equal(snapshot.antigravity.status, "error");
    assert.equal(snapshot.antigravity.error, "antigravity_unavailable");
    assert.equal(snapshot.antigravity.fiveHour.usedPercent, 11);
    assert.equal(snapshot.antigravity.thirdParty.weekly.usedPercent, 44);
    assert.equal(snapshot.antigravity.fetchedAt, previous.antigravity.fetchedAt);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("serves sanitized Antigravity pools without exposing local API metadata", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "antigravity-server-test-"));
  const outputPath = path.join(dir, "usage.json");
  writeJsonAtomic(outputPath, {
    schemaVersion: 1,
    status: "ok",
    antigravity: {
      status: "ok",
      fetchedAt: new Date().toISOString(),
      fiveHour: { usedPercent: 5, resetsAt: 10, windowDurationMins: 300 },
      weekly: { usedPercent: 15, resetsAt: 20, windowDurationMins: 10080 },
      thirdParty: {
        fiveHour: { usedPercent: 25, resetsAt: 30, windowDurationMins: 300 },
        weekly: { usedPercent: 35, resetsAt: 40, windowDurationMins: 10080 },
        csrfToken: "must-not-leak",
      },
      pid: 1234,
      ports: [9466],
    },
  });

  const server = await startSnapshotServer({ outputPath, port: 0 });
  try {
    const address = server.address();
    const response = await fetch(`http://127.0.0.1:${address.port}/usage.json`);
    const text = await response.text();

    assert.equal(response.status, 200);
    assert.doesNotMatch(text, /must-not-leak|csrfToken|pid|ports|9466/);
    const antigravity = JSON.parse(text).antigravity;
    assert.equal(antigravity.fiveHour.usedPercent, 5);
    assert.equal(antigravity.thirdParty.fiveHour.usedPercent, 25);
    assert.equal(antigravity.thirdParty.weekly.usedPercent, 35);
  } finally {
    await new Promise((resolve, reject) =>
      server.close((error) => (error ? reject(error) : resolve())),
    );
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("serves the Claude Fable window without leaking upstream model metadata", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "claude-fable-server-test-"));
  const outputPath = path.join(dir, "usage.json");
  writeJsonAtomic(outputPath, {
    schemaVersion: 1,
    status: "ok",
    claude: {
      status: "ok",
      fetchedAt: new Date().toISOString(),
      fiveHour: { usedPercent: 7, resetsAt: 10 },
      weekly: { usedPercent: 15, resetsAt: 20 },
      _fableAttemptAt: "2026-11-13T02:31:20.000Z",
      _fableRetryDelayMs: 60_000,
      fable: {
        fetchedAt: "2026-11-13T02:30:20.000Z",
        weekly: { usedPercent: 23, resetsAt: 30 },
        modelId: "model-id-must-not-leak",
      },
    },
  });

  const server = await startSnapshotServer({ outputPath, port: 0 });
  try {
    const address = server.address();
    const response = await fetch(`http://127.0.0.1:${address.port}/usage.json`);
    const text = await response.text();

    assert.equal(response.status, 200);
    assert.doesNotMatch(text, /must-not-leak|modelId|_fable/);
    assert.deepEqual(JSON.parse(text).claude.fable, {
      fetchedAt: "2026-11-13T02:30:20.000Z",
      weekly: { usedPercent: 23, resetsAt: 30 },
    });
  } finally {
    await new Promise((resolve, reject) =>
      server.close((error) => (error ? reject(error) : resolve())),
    );
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("a failure that repeats on every poll is logged once an hour with a count", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "bridge-log-test-"));
  const logPath = path.join(dir, "bridge.log");
  const options = { logPath };
  const start = Date.parse("2026-11-27T00:00:00.000Z");
  const at = (minutes) => new Date(start + minutes * 60_000);
  const down = () => Object.assign(new Error("Kimi response is missing the weekly quota"), { code: "kimi_request_failed" });
  const records = () => fs.readFileSync(logPath, "utf8").trim().split("\n").map((line) => JSON.parse(line));

  try {
    for (let minute = 0; minute < 30; minute++) {
      logBridgeError(options, "provider_refresh_failed", down(), { provider: "kimi" }, at(minute));
    }
    assert.equal(records().length, 1);
    assert.equal(records()[0].repeated, undefined);

    // Another provider, or a different failure of the same one, is never held back.
    logBridgeError(options, "provider_refresh_failed", new Error("offline"), { provider: "claude" }, at(30));
    logBridgeError(options, "provider_refresh_failed", new Error("Kimi rejected the token"), { provider: "kimi" }, at(31));
    assert.deepEqual(records().map((record) => [record.provider, record.repeated]), [
      ["kimi", undefined],
      ["claude", undefined],
      ["kimi", 29],
    ]);

    // The same failure is written again once the hour has passed.
    logBridgeError(options, "provider_refresh_failed", new Error("Kimi rejected the token"), { provider: "kimi" }, at(60));
    logBridgeError(options, "provider_refresh_failed", new Error("Kimi rejected the token"), { provider: "kimi" }, at(91));
    assert.deepEqual(records().slice(3).map((record) => [record.timestamp, record.repeated]), [[at(91).toISOString(), 1]]);

    // The record belongs to the log file, so a caller holding its own options object is covered too.
    logBridgeError({ logPath }, "claude_fable_unavailable", new Error("rate limited"), { provider: "claude" }, at(92));
    logBridgeError({ logPath }, "claude_fable_unavailable", new Error("rate limited"), { provider: "claude" }, at(93));
    assert.equal(records().length, 5);
    assert.doesNotThrow(() => logBridgeError(null, "bridge_failed", new Error("no log")));

    // A provider that answers again closes its run: the skipped count is written
    // out, and the same failure afterwards is logged afresh.
    logBridgeError(options, "provider_refresh_failed", new Error("Kimi rejected the token"), { provider: "kimi" }, at(94));
    logProviderRecovered(options, "kimi", at(95));
    logBridgeError(options, "provider_refresh_failed", new Error("Kimi rejected the token"), { provider: "kimi" }, at(96));
    assert.deepEqual(records().slice(5).map((record) => [record.event, record.provider, record.repeated]), [
      ["provider_recovered", "kimi", 1],
      ["provider_refresh_failed", "kimi", undefined],
    ]);
    // Without anything skipped a recovery writes nothing.
    logProviderRecovered(options, "kimi", at(97));
    logProviderRecovered(options, "codex", at(97));
    assert.equal(records().length, 7);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("a failing Kimi is asked again on a doubling delay while its last usage is kept", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "kimi-backoff-test-"));
  const outputPath = path.join(dir, "usage.json");
  let kimiRequests = 0;
  let kimiHealthy = false;
  const options = {
    credentialsPath: writeClaudeCredentials(dir),
    kimiCredentialsPath: writeKimiCredentials(dir),
    outputPath,
    pollMs: 30_000,
    claudePollMs: 5 * 60_000,
    fetchImpl: async () => ({
      ok: true,
      headers: new Headers({ "anthropic-ratelimit-unified-7d-utilization": "0.4" }),
    }),
    kimiFetchImpl: async () => {
      kimiRequests += 1;
      return kimiHealthy ? { ok: true, status: 200, json: async () => kimiUsageBody() } : { ok: false, status: 500 };
    },
  };
  const server = { readRateLimits: async () => rateLimitResult() };
  const previous = successSnapshot(rateLimitResult(), new Date("2026-07-12T01:00:00Z"), { weekly: { usedPercent: 20 } });
  previous.kimi = { status: "ok", fetchedAt: "2026-07-12T01:00:00.000Z", weekly: { usedPercent: 22, resetsAt: 222, windowDurationMins: 10080 } };

  try {
    const failed = await refreshSnapshot(server, options, previous, true);
    assert.equal(kimiRequests, 1);
    assert.equal(failed.kimi.status, "error");
    assert.equal(options._kimiRetry.delayMs, 30_000);
    // The hold really lasts one poll, just short of it so the next poll still asks.
    const firstWait = options._kimiRetry.at - Date.now();
    assert.ok(firstWait > 27_000 && firstWait <= 29_000, String(firstWait));

    // A poll inside the delay carries the failed snapshot forward without a request.
    const held = await refreshSnapshot(server, options, failed, true);
    assert.equal(kimiRequests, 1);
    assert.deepEqual(held.kimi, failed.kimi);
    assert.equal(held.status, "partial");
    assert.equal(held.kimi.weekly.usedPercent, 22);

    // Once the delay has passed Kimi is asked again; a second failure doubles the wait.
    options._kimiRetry.at = 0;
    const again = await refreshSnapshot(server, options, held, true);
    assert.equal(kimiRequests, 2);
    assert.equal(options._kimiRetry.delayMs, 60_000);
    const secondWait = options._kimiRetry.at - Date.now();
    assert.ok(secondWait > 57_000 && secondWait <= 59_000, String(secondWait));

    // A success clears the delay, so the next failure starts over at one poll.
    kimiHealthy = true;
    options._kimiRetry.at = 0;
    const recovered = await refreshSnapshot(server, options, again, true);
    assert.equal(recovered.kimi.status, "ok");
    assert.equal(options._kimiRetry, undefined);
    assert.equal(JSON.parse(fs.readFileSync(outputPath, "utf8")).kimi.status, "ok");
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
  assert.deepEqual(
    [undefined, 30_000, 60_000, 480_000, 600_000].map((delay) => nextKimiRetryDelayMs(delay, 30_000)),
    [30_000, 60_000, 120_000, 600_000, 600_000],
  );
});

test("reads Claude credentials from the macOS Keychain when no credentials file exists", () => {
  const calls = [];
  const options = {
    platform: "darwin",
    existsSync: () => false,
    execFileSyncImpl: (command, args, spawnOptions) => {
      calls.push({ command, args, spawnOptions });
      return JSON.stringify({ claudeAiOauth: { accessToken: "keychain-token" } });
    },
  };

  const { credentials, source } = bridge.readClaudeCredentials("/nowhere/.credentials.json", options);

  assert.equal(credentials.claudeAiOauth.accessToken, "keychain-token");
  assert.equal(source, "the macOS Keychain");
  assert.deepEqual(calls.map((call) => [call.command, call.args]), [
    ["/usr/bin/security", ["find-generic-password", "-s", "Claude Code-credentials", "-w"]],
  ]);
  // stderr is dropped and the call is bounded, so a locked Keychain cannot hang a poll.
  assert.deepEqual(calls[0].spawnOptions.stdio, ["ignore", "pipe", "ignore"]);
  assert.ok(calls[0].spawnOptions.timeout <= 5_000);
});

test("a credentials file comes before the macOS Keychain, and other platforms never ask it", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "claude-usage-test-"));
  const credentialsPath = writeClaudeCredentials(dir);
  const refuse = () => {
    throw new Error("the Keychain must not be read");
  };

  try {
    const fromFile = bridge.readClaudeCredentials(credentialsPath, { platform: "darwin", execFileSyncImpl: refuse });
    assert.equal(fromFile.credentials.claudeAiOauth.accessToken, "test-token");
    assert.equal(fromFile.source, credentialsPath);
    assert.throws(
      () => bridge.readClaudeCredentials(path.join(dir, "missing.json"), { platform: "linux", execFileSyncImpl: refuse }),
      { code: "ENOENT" },
    );
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("Keychain failures name neither the command nor the secret", () => {
  const missing = {
    platform: "darwin",
    existsSync: () => false,
    execFileSyncImpl: () => {
      throw new Error("Command failed: /usr/bin/security find-generic-password -s Claude Code-credentials -w");
    },
  };
  assert.throws(() => bridge.readClaudeCredentials("/nowhere", missing), (error) => {
    assert.equal(error.message, "Claude Code credentials were not found in the macOS Keychain");
    return true;
  });

  // A JSON parse error quotes its input, which here would be the credential itself.
  const malformed = { ...missing, execFileSyncImpl: () => "secret-token-not-json" };
  assert.throws(() => bridge.readClaudeCredentials("/nowhere", malformed), (error) => {
    assert.equal(error.message, "Claude Code credentials in the macOS Keychain are not valid JSON");
    assert.doesNotMatch(error.message, /secret-token/);
    return true;
  });
});

test("keeps bridge data under Application Support on macOS and unchanged elsewhere", () => {
  assert.equal(
    bridge.getAppDir({}, "darwin", "/Users/example"),
    path.join("/Users/example", "Library", "Application Support", "ModelMonitor"),
  );
  assert.equal(
    bridge.getAppDir({ LOCALAPPDATA: "D:\\Local" }, "win32", "D:\\Home"),
    path.join("D:\\Local", "ClaudeUsageHwinfoBridge"),
  );
  assert.equal(
    bridge.getAppDir({}, "linux", "/home/example"),
    path.join("/home/example", "AppData", "Local", "ClaudeUsageHwinfoBridge"),
  );
});
