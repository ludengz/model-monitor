"use strict";

// The Rust bridge against the Node.js bridge it replaces. Both get the same provider
// responses over loopback HTTP, the same clock and the same snapshot to start from;
// what they keep, publish, ask for and log has to be the same. Everything is
// synthetic: no provider, login or Keychain is reached.
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { spawnSync } = require("node:child_process");
const test = require("node:test");

const { Driver, MockProviders, PROGRAMS, SECRET, SHORT_TIMEOUT } = require("../bridge/parity/driver");

// Without the Rust build this file says so once, and the other suites still run.
if (!fs.existsSync(PROGRAMS.driver)) {
  test("the Rust bridge matches the Node.js bridge", () => {
    assert.fail(`Build it first: npm run bridge:build (${PROGRAMS.driver} is missing)`);
  });
  return;
}

const START = Date.parse("2027-01-01T00:00:00.000Z");
const HOUR = 3600;
const iso = (seconds) => new Date(START + seconds * 1000).toISOString();
const epoch = (seconds) => START / 1000 + seconds;

const ORGANIZATION = "01234567-89ab-cdef-0123-456789abcdef";
const claudeHeaders = (extra = {}) => ({
  "anthropic-ratelimit-unified-5h-utilization": "0.42",
  "anthropic-ratelimit-unified-5h-reset": String(epoch(2 * HOUR)),
  "anthropic-ratelimit-unified-7d-utilization": "0.115",
  "anthropic-ratelimit-unified-7d-reset": String(epoch(90 * HOUR)),
  ...extra,
});
const claudeOk = (extra) => ({ status: 200, headers: claudeHeaders(extra), body: { content: SECRET } });
const fableEntry = (percent, name = "Fable", extra = {}) => ({
  kind: "weekly_scoped",
  group: "weekly",
  percent,
  resets_at: "2027-01-05T04:00:00.997212+00:00",
  scope: { model: { id: SECRET, display_name: name }, surface: null },
  is_active: true,
  ...extra,
});
const fableBody = (...entries) => ({ limits: [{ kind: "session", percent: 3, scope: null }, ...entries], account: SECRET });
const fableOk = (percent = 23) => ({ status: 200, body: fableBody(fableEntry(percent)) });
const creditsOk = (minor = 2550, extra = {}) => ({
  status: 200,
  body: { amount: minor, currency: "USD", balance: { money: null, credits: { amount_minor: minor, exponent: 2 } }, next_expires_at: "2027-12-27T00:00:00Z", tranches: [SECRET], ...extra },
});
const codexWindow = (usedPercent, windowDurationMins, resetsIn) => ({ usedPercent, windowDurationMins, resetsAt: epoch(resetsIn) });
const codexBucket = (extra = {}) => ({
  limitId: "codex",
  primary: codexWindow(6, 300, 3 * HOUR),
  secondary: codexWindow(4.5, 10080, 50 * HOUR),
  planType: "pro",
  ...extra,
});
const codexOk = (extra) => ({ result: { rateLimits: codexBucket(), rateLimitsByLimitId: { codex: codexBucket(extra) } } });
const codexDown = (message = "account/rateLimits/read timed out after 15000ms", extra = {}) => ({ error: { message, ...extra } });
const kimiToken = (client = "client-from-token") => `h.${Buffer.from(JSON.stringify({ client_id: client })).toString("base64url")}.${SECRET}`;
const kimiLogin = (extra = {}) => ({ access_token: kimiToken(), refresh_token: `${SECRET}-refresh`, expires_at: epoch(24 * HOUR), scope: "kimi-code", note: "kept", ...extra });
const kimiOk = (extra = {}) => ({
  status: 200,
  body: {
    user: { userId: SECRET },
    usage: { limit: "100", remaining: "74", resetTime: "2027-01-06T07:35:48.849911Z" },
    limits: [{ window: { duration: 300, timeUnit: "TIME_UNIT_MINUTE" }, detail: { limit: "200", used: "25", resetTime: "2027-01-01T03:35:48.849911Z" } }],
    ...extra,
  },
});
const bucket = (bucketId, remainingFraction, extra = {}) => ({ bucketId, remainingFraction, resetTime: "2027-01-02T00:00:00Z", ...extra });
const antigravityOk = (buckets = [bucket("gemini-5h", 0.6), bucket("gemini-weekly", 0.75), bucket("3p-5h", 0.25), bucket("3p-weekly", 1)]) => ({
  status: 200,
  body: { response: { groups: [{ buckets, label: SECRET }] } },
});

const HEALTHY = { claude: claudeOk(), fable: fableOk(), codex: codexOk() };

// Writes a file for a step: text as it is, anything else as JSON, null for no file.
function place(file, content) {
  if (content === null) fs.rmSync(file, { force: true });
  else fs.writeFileSync(file, typeof content === "string" ? content : JSON.stringify(content));
}

// Runs the steps on one bridge and returns everything that can be seen of it. A step is
// { at, codex, claude, fable, ... }: the time, the provider answers from then on, and
// the files the bridge reads.
async function observe(driver, steps) {
  const trace = [];
  for (const step of steps) {
    const { at = 0, codex, session, strict, previous, kimiLogin: login, cache, cacheAge = 0, ...script } = step;
    if (previous !== undefined) {
      place(driver.files.output, previous);
      await driver.send("load");
    }
    if (login !== undefined) place(driver.files.kimi, login);
    if (cache !== undefined) {
      place(driver.files.cache, cache);
      if (cache !== null) {
        const modified = new Date(START + (at - cacheAge) * 1000);
        fs.utimesSync(driver.files.cache, modified, modified);
      }
    }
    driver.providers.set(typeof script.with === "function" ? script.with(driver) : script);
    driver.providers.requests = [];
    const answer = await driver.send("tick", { now: START + at * 1000, codex, session, strict });
    const published = await driver.published();
    assert.doesNotMatch(published.body, new RegExp(SECRET), `the ${driver.kind} bridge published a secret`);
    trace.push({
      answer,
      // Both keep the snapshot on disk as well as in memory.
      onDisk: answer.snapshot ? JSON.parse(fs.readFileSync(driver.files.output, "utf8")) : null,
      published: { status: published.status, body: JSON.parse(published.body) },
      // Providers are asked at the same time, so only the set of requests is fixed.
      requests: driver.providers.requests.map((request) => JSON.stringify(request)).sort(),
      login: fs.existsSync(driver.files.kimi) ? fs.readFileSync(driver.files.kimi, "utf8") : null,
    });
  }
  return { trace, log: driver.log() };
}

// The observations of the Rust bridge, after checking that Node's are equal.
async function compare(steps, options) {
  const [node, rust] = await Promise.all(
    ["node", "rust"].map(async (kind) => {
      const driver = await Driver.start(kind, options);
      try {
        return await observe(driver, steps);
      } finally {
        await driver.stop();
      }
    }),
  );
  // Lines written for the same moment by providers asked at the same time.
  const byLine = (log) => log.map((line) => JSON.stringify(line)).sort();
  assert.deepEqual(rust.trace, node.trace);
  assert.deepEqual(byLine(rust.log), byLine(node.log));
  assert.doesNotMatch(JSON.stringify(rust.log), new RegExp(SECRET));
  return rust;
}
const last = (run) => run.trace.at(-1).answer.snapshot;
const events = (run) => run.log.map((line) => line.event);

test("healthy providers over several polls: Claude keeps its own slower pace", { concurrency: true }, async () => {
  const run = await compare([
    { at: 0, ...HEALTHY, kimi: kimiOk(), kimiLogin: kimiLogin() },
    { at: 30, codex: codexOk({ primary: codexWindow(7, 300, 3 * HOUR) }) },
    { at: 299 },
    { at: 300, claude: claudeOk({ "anthropic-ratelimit-unified-7d-utilization": "0.125" }) },
  ].map((step) => ({ codex: codexOk(), ...step })));
  assert.equal(last(run).status, "ok");
  assert.equal(last(run).claude.weekly.usedPercent, 13);
  assert.equal(last(run).kimi.weekly.usedPercent, 26);
  assert.deepEqual(run.trace.map((step) => step.requests.filter((line) => line.includes('"claude"')).length), [1, 0, 0, 1]);
  assert.deepEqual(run.log.map((line) => line.event), ["antigravity_provider_disabled"]);
});

test("Claude headers: optional windows, odd numbers, and none at all", async () => {
  const variants = [
    { "anthropic-ratelimit-unified-5h-utilization": null, "anthropic-ratelimit-unified-5h-reset": null },
    { "anthropic-ratelimit-unified-5h-utilization": "1.7", "anthropic-ratelimit-unified-7d-utilization": "-0.2" },
    { "anthropic-ratelimit-unified-5h-utilization": " .005abc", "anthropic-ratelimit-unified-5h-reset": "12.9 soon" },
    { "anthropic-ratelimit-unified-7d-utilization": "n/a", "anthropic-ratelimit-unified-5h-reset": "-5" },
    { "anthropic-ratelimit-unified-7d-utilization": "4.5e-1", "anthropic-ratelimit-unified-7d-reset": "" },
    { "anthropic-ratelimit-unified-5h-utilization": null, "anthropic-ratelimit-unified-7d-utilization": null },
  ];
  const run = await compare(
    variants.map((variant, index) => {
      const headers = Object.fromEntries(Object.entries(claudeHeaders(variant)).filter(([, value]) => value !== null));
      return { at: index * 300, ...HEALTHY, claude: { status: 200, headers } };
    }),
  );
  assert.equal(run.trace[0].answer.snapshot.claude.fiveHour, undefined);
  assert.equal(run.trace[1].answer.snapshot.claude.fiveHour.usedPercent, 100);
  assert.equal(run.trace[2].answer.snapshot.claude.fiveHour.usedPercent, 1);
  assert.equal(last(run).claude.status, "error");
});

test("Claude HTTP failures keep the last good values and the normal interval", async () => {
  for (const status of [400, 401, 403, 404, 429]) {
    const run = await compare([
      { at: 0, ...HEALTHY },
      { at: 300, codex: codexOk(), claude: { status, headers: { "request-id": "req_synthetic" }, body: SECRET } },
      { at: 330, codex: codexOk() },
      { at: 600, ...HEALTHY },
    ]);
    const failed = run.trace[1].answer.snapshot;
    assert.equal(failed.status, "partial");
    assert.equal(failed.claude.error, "claude_unavailable");
    assert.equal(failed.claude.fetchedAt, iso(0));
    assert.equal(failed.claude.weekly.usedPercent, 12);
    assert.equal(run.trace[2].requests.length, 0);
    assert.equal(last(run).status, "ok");
  }
});

test("a transient Claude failure is retried on a doubling delay while the values stay healthy", async () => {
  const run = await compare([
    { at: 0, ...HEALTHY },
    ...[300, 330, 360, 390, 450, 480, 510, 570, 690, 930].map((at) => ({ at, codex: codexOk(), claude: { status: 503 } })),
    { at: 1230, ...HEALTHY },
  ]);
  assert.deepEqual(
    run.trace.map((step) => step.answer.snapshot.claude._retryDelayMs),
    [undefined, 30_000, 60_000, 60_000, 120_000, 120_000, 120_000, 240_000, 240_000, 240_000, 300_000, undefined],
  );
  assert.ok(run.trace.every((step) => step.answer.snapshot.claude.status === "ok"));
});

test("a transient failure without earlier values is an error", async () => {
  const run = await compare([{ at: 0, codex: codexOk(), claude: { status: 500 }, fable: fableOk() }, { at: 30, codex: codexOk() }]);
  assert.equal(last(run).claude.status, "error");
  assert.equal(last(run).claude._retryDelayMs, 60_000);
});

test("timeouts, dropped connections and garbage from Claude", async () => {
  const run = await compare([
    { at: 0, ...HEALTHY },
    { at: 300, codex: codexOk(), claude: { hang: true } },
    { at: 330, codex: codexOk(), claude: { reset: true } },
    { at: 390, codex: codexOk(), claude: { garbage: true } },
    { at: 510, codex: codexOk(), claude: claudeOk(), fable: { hang: true } },
    { at: 540, codex: codexOk(), fable: { truncated: true, body: { limits: [] } } },
  ], { args: SHORT_TIMEOUT });
  assert.equal(run.trace[1].answer.snapshot.claude._retryDelayMs, 30_000);
  assert.equal(run.trace[3].answer.snapshot.claude._retryDelayMs, 120_000);
  assert.ok(events(run).includes("claude_fable_unavailable"));
});

test("Fable: kept with its own time when it fails, retried on its own, dropped when it is gone", async () => {
  const run = await compare([
    { at: 0, ...HEALTHY },
    { at: 300, ...HEALTHY, fable: { status: 429 } },
    { at: 329, codex: codexOk() },
    { at: 330, codex: codexOk() },
    { at: 360, codex: codexOk() },
    { at: 390, codex: codexOk() },
    { at: 420, codex: codexOk() },
    { at: 510, codex: codexOk(), fable: fableOk(31) },
    { at: 600, ...HEALTHY, fable: { status: 200, body: fableBody() } },
  ]);
  assert.equal(run.trace[1].answer.snapshot.claude.status, "ok");
  assert.equal(run.trace[1].answer.snapshot.claude.fable.fetchedAt, iso(0));
  assert.equal(run.trace[7].answer.snapshot.claude.fable.weekly.usedPercent, 31);
  assert.equal(last(run).claude.fable, undefined);
});

test("Fable: which entry is read, and how", async () => {
  const bodies = [
    fableBody(fableEntry(10), fableEntry(64, " fable 5.2 "), fableEntry(64.5, "FABLE-mini")),
    fableBody(fableEntry("77"), fableEntry("x"), fableEntry(99, "Fabled")),
    fableBody(fableEntry(null, "Fable", { resets_at: null })),
    fableBody(fableEntry(140, "Fable", { resets_at: "2027-01-05T06:00:00+02:00" })),
    fableBody(fableEntry(-3, "Fable", { resets_at: "soon" })),
    fableBody({ kind: "weekly_scoped", percent: 5 }, null, 7, "text", { kind: "weekly_scoped", percent: 5, scope: { model: { display_name: 5 } } }),
    { limits: "none" },
    [],
    null,
  ];
  const run = await compare(bodies.map((body, index) => ({ at: index * 300, ...HEALTHY, fable: { status: 200, body: JSON.stringify(body) } })));
  assert.deepEqual(
    run.trace.map((step) => step.answer.snapshot.claude.fable?.weekly.usedPercent),
    [65, 77, 0, 100, 0, undefined, undefined, undefined, undefined],
  );
});

test("a Fable window from before it had its own time is dated by Claude's", async () => {
  const run = await compare([
    { at: 0, previous: { schemaVersion: 1, status: "ok", fetchedAt: iso(-700), claude: { status: "ok", fetchedAt: iso(-600), weekly: { usedPercent: 5, resetsAt: 9 }, fable: { weekly: { usedPercent: 44, resetsAt: 9 } } } }, ...HEALTHY, fable: { status: 500 } },
  ]);
  assert.equal(last(run).claude.fable.fetchedAt, iso(-600));
});

test("Claude credits: asked of the organization that answered, kept for a day when they fail", async () => {
  const answered = claudeOk({ "anthropic-organization-id": ORGANIZATION });
  const run = await compare([
    { at: 0, ...HEALTHY, claude: answered, credits: creditsOk() },
    { at: 300, ...HEALTHY, claude: answered, credits: { status: 500 } },
    { at: 24 * HOUR - 1, ...HEALTHY, claude: answered, credits: { status: 500 } },
    { at: 24 * HOUR + 299, ...HEALTHY, claude: answered, credits: { status: 500 } },
    { at: 25 * HOUR, ...HEALTHY, claude: answered, credits: creditsOk(0, { next_expires_at: null }) },
    { at: 26 * HOUR, ...HEALTHY, claude: claudeOk({ "anthropic-organization-id": `${ORGANIZATION}/../..` }) },
  ]);
  assert.deepEqual(run.trace.map((step) => step.answer.snapshot.claude.credits?.balance), [25.5, 25.5, 25.5, undefined, 0, undefined]);
  assert.deepEqual(run.trace[0].published.body.claude.credits, { balance: 25.5, currency: "USD", expiresAt: Date.parse("2027-12-27") / 1000 });
});

test("a credit balance that cannot be read is not guessed at", async () => {
  const answered = claudeOk({ "anthropic-organization-id": ORGANIZATION.toUpperCase() });
  const shapes = [
    { balance: { credits: { amount_minor: 1234, exponent: 0 } }, currency: "JPY" },
    { balance: { credits: { amount_minor: 1, exponent: 6 } }, currency: "USD", next_expires_at: "2027-02-30" },
    { balance: { credits: { amount_minor: 1.5, exponent: 2 } }, currency: "USD" },
    { balance: { credits: { amount_minor: -1, exponent: 2 } }, currency: "USD" },
    { balance: { credits: { amount_minor: 1, exponent: 7 } }, currency: "USD" },
    { balance: { credits: { amount_minor: "100", exponent: 2 } }, currency: "USD" },
    { balance: { credits: { amount_minor: 100, exponent: 2 } }, currency: "usd" },
    { balance: null, currency: "USD" },
    null,
  ];
  const run = await compare(shapes.map((body, index) => ({ at: index * 300, ...HEALTHY, claude: answered, credits: { status: 200, body: JSON.stringify(body) } })));
  assert.equal(run.trace[0].answer.snapshot.claude.credits.balance, 1234);
  assert.equal(run.trace[1].answer.snapshot.claude.credits.balance, 0.000001);
  assert.equal(last(run).claude.credits.balance, 0.000001);
});

test("another client's usage cache: fresh it replaces the request, stale it only fills in", async () => {
  const cached = (percent) => fableBody(fableEntry(percent));
  const run = await compare([
    { at: 0, ...HEALTHY, cache: cached(51), cacheAge: 60 },
    { at: 30, codex: codexOk() },
    { at: 60, codex: codexOk(), cache: cached(52) },
    { at: 90, codex: codexOk(), cache: fableBody() },
    { at: 300, ...HEALTHY, cache: cached(53), cacheAge: 10 },
    { at: 620, codex: codexOk(), claude: claudeOk(), fable: { status: 429 } },
    { at: 650, codex: codexOk(), cache: cached(54), cacheAge: 310 },
    { at: 710, codex: codexOk(), cache: null, fable: fableOk(60) },
    { at: 740, codex: codexOk() },
    { at: 770, codex: codexOk(), cache: cached(61), cacheAge: -5000 },
  ]);
  assert.deepEqual(
    run.trace.map((step) => step.answer.snapshot.claude.fable?.weekly.usedPercent),
    [51, 51, 52, undefined, 53, 53, 54, 54, 60, 61],
  );
  assert.ok(run.trace.slice(0, 5).every((step) => !step.requests.some((line) => line.includes('"fable"'))));
});

test("a usage cache that is broken, too large or something else is ignored", async () => {
  await compare(
    ["not json", { limits: {} }, [], `{"limits":[],"padding":"${"x".repeat(256 * 1024)}"}`, "null"].map((cache, index) => ({ at: index * 300, ...HEALTHY, cache })),
  );
});

test("Codex: which bucket and windows are read", async () => {
  const results = [
    { rateLimits: codexBucket({ limitId: undefined, planType: undefined }) },
    { rateLimits: codexBucket(), rateLimitsByLimitId: { codex: codexBucket({ primary: null }), codex_extra: { limitName: "Extra", primary: null }, other: null } },
    { rateLimits: codexBucket({ primary: codexWindow(50, 10080, HOUR), secondary: null }) },
    { rateLimits: codexBucket({ primary: { usedPercent: 130, windowDurationMins: 300 }, secondary: { usedPercent: -4, windowDurationMins: 10080, resetsAt: null } }) },
    { rateLimits: codexBucket({ primary: { usedPercent: "12", windowDurationMins: 300 }, secondary: codexWindow(1, 10080, HOUR) }) },
    { rateLimits: codexBucket({ primary: codexWindow(1, 60, HOUR), secondary: codexWindow(1, 1440, HOUR) }) },
    { rateLimits: codexBucket({ limitId: "other" }) },
    { rateLimits: codexBucket(), rateLimitsByLimitId: { codex: null } },
    { rateLimits: codexBucket(), rateLimitsByLimitId: {} },
    { rateLimits: null },
    null,
    "text",
  ];
  const run = await compare(results.map((result, index) => ({ at: index * 30, ...HEALTHY, codex: { result } })));
  assert.deepEqual(run.trace[1].answer.snapshot.codex.additionalBuckets, [{ limitId: "codex_extra", limitName: "Extra" }, { limitId: "other", limitName: null }]);
  assert.equal(run.trace[3].published.body.codex.fiveHour.usedPercent, undefined);
  assert.equal(run.trace[4].answer.snapshot.codex.fiveHour, null);
  assert.equal(last(run).codex.status, "error");
});

test("Codex credits: a decimal string, or no line at all", async () => {
  const credits = [
    { hasCredits: true, unlimited: false, balance: "66279.1234" }, { balance: " 12 " }, { balance: "0" }, { balance: "1e3" }, { balance: "0x10" },
    { balance: "" }, { balance: "-1" }, { balance: "1e13" }, { balance: "lots" }, { balance: 5 }, { balance: "Infinity" }, { balance: "inf" },
    { unlimited: true, balance: "5" }, null,
  ];
  const run = await compare(credits.map((value, index) => ({ at: index * 30, ...HEALTHY, codex: codexOk({ credits: value }) })));
  assert.deepEqual(run.trace.map((step) => step.answer.snapshot.codex.credits?.balance), [66279.1234, 12, 0, 1000, 16, ...Array(9).fill(undefined)]);
});

test("Codex failures: kept values, one log line an hour, and the recovery", async () => {
  const run = await compare([
    { at: 0, ...HEALTHY },
    ...Array.from({ length: 5 }, (_, index) => ({ at: 30 * (index + 1), codex: codexDown() })),
    { at: 200, codex: codexDown("Codex app-server exited (code=1, signal=none)") },
    { at: 230, codex: codexOk() },
    { at: 260, codex: codexDown("spawn codex ENOENT", { code: "ENOENT" }) },
  ]);
  assert.equal(run.trace[1].answer.snapshot.codex.fiveHour.usedPercent, 6);
  assert.equal(run.trace[1].answer.snapshot.status, "partial");
  const codexLines = run.log.filter((line) => line.provider === "codex");
  assert.deepEqual(codexLines.map((line) => [line.event, line.repeated]), [
    ["provider_refresh_failed", undefined], ["provider_refresh_failed", 4], ["provider_refresh_failed", undefined],
  ]);
});

for (const args of [[], ["--no-antigravity"]]) test(`while the Codex session is down the other providers keep their own pace ${args}`, async () => {
  const down = { session: "failed", codex: codexDown("spawn codex ENOENT", { code: "ENOENT" }) };
  const run = await compare([
    { at: 0, ...down, claude: claudeOk(), fable: { status: 429 }, kimi: kimiOk(), kimiLogin: kimiLogin() },
    { at: 1, ...down },
    { at: 29, ...down },
    { at: 31, ...down, cache: fableBody(fableEntry(70)) },
    { at: 62, ...down },
    { at: 300, ...down },
    { at: 360, ...HEALTHY },
  ], { args });
  // An Antigravity that was never seen is looked for on every poll, and that poll asks
  // Kimi as well. Without it, nothing is due and nobody is asked.
  assert.equal(run.trace[1].requests.length, args.length ? 0 : 1);
  assert.equal(run.trace[3].answer.snapshot.claude.fable.weekly.usedPercent, 70);
  assert.equal(run.trace[4].answer.snapshot.error, "codex_unavailable");
  assert.equal(last(run).status, "ok");
});

test("everything down at once, with and without earlier values", async () => {
  const down = { codex: codexDown(), claude: { status: 401 }, fable: { status: 401 }, kimi: { status: 401 }, kimiToken: { status: 400 } };
  const run = await compare([{ at: 0, ...down, kimiLogin: kimiLogin() }, { at: 600, ...HEALTHY, kimi: kimiOk() }, { at: 900, ...down }, { at: 901, ...down, session: "failed" }]);
  assert.equal(run.trace[0].answer.snapshot.status, "error");
  assert.equal(run.trace[0].answer.snapshot.fetchedAt, undefined);
  assert.equal(run.trace[2].answer.snapshot.fetchedAt, iso(600));
});

test("Kimi: tokens are refreshed early and written back whole", async () => {
  const granted = { status: 200, body: { access_token: "rotated-access", refresh_token: "rotated-refresh", expires_in: 900, token_type: "Bearer" } };
  const run = await compare([
    { at: 0, ...HEALTHY, kimi: kimiOk(), kimiLogin: kimiLogin({ expires_at: epoch(601) }) },
    { at: 30, codex: codexOk(), kimiToken: granted },
    { at: 60, codex: codexOk(), kimiLogin: kimiLogin({ expires_at: undefined }), kimiToken: { status: 200, body: { access_token: "no-new-refresh" } } },
    { at: 90, codex: codexOk(), kimiLogin: kimiLogin({ expires_at: iso(60) }), kimiToken: { status: 200, body: { access_token: "dated", expires_at: iso(HOUR), expires_in: "900" } } },
    { at: 120, codex: codexOk(), kimiLogin: kimiLogin({ expires_at: START + 24 * HOUR * 1000, access_token: "opaque" }) },
    { at: 150, codex: codexOk(), kimiLogin: kimiLogin({ expires_at: null, access_token: "a.!!!.c", refresh_token: "sp ace&+=%/é*-._~" }), kimiToken: granted },
  ]);
  assert.equal(run.trace[0].requests.filter((line) => line.includes('"kimiToken"')).length, 0);
  const written = JSON.parse(run.trace[1].login);
  assert.deepEqual([written.access_token, written.refresh_token, written.expires_at, written.note], ["rotated-access", "rotated-refresh", epoch(930), "kept"]);
  assert.equal(JSON.parse(run.trace[2].login).refresh_token, `${SECRET}-refresh`);
  assert.equal(last(run).kimi.status, "ok");
});

test("Kimi: a rejected token is looked up again before a refresh is spent", async () => {
  const rejected = { status: 401 };
  await compare([
    // Rotated on disk by the CLI while the request was under way.
    { at: 0, ...HEALTHY, kimiLogin: kimiLogin(), with: (driver) => ({ ...HEALTHY, kimi: [{ ...rejected, before: () => place(driver.files.kimi, kimiLogin({ access_token: "from-the-cli" })) }, kimiOk()] }) },
    // Rejected as well, so the bridge refreshes: the token on disk is fresh, and is used again.
    { at: 30, codex: codexOk(), kimi: [rejected, rejected, kimiOk()] },
    { at: 60, codex: codexOk(), kimi: [rejected, kimiOk()] },
    { at: 90, codex: codexOk(), kimiLogin: kimiLogin({ expires_at: epoch(0) }), kimi: [kimiOk()], kimiToken: { status: 400, body: { error: SECRET } } },
  ]);
});

test("Kimi: failures are asked again on a doubling delay with the last usage kept", async () => {
  const run = await compare([
    { at: 0, ...HEALTHY, kimi: kimiOk(), kimiLogin: kimiLogin() },
    ...[30, 60, 90, 120, 150, 180, 300].map((at) => ({ at, codex: codexOk(), claude: claudeOk(), kimi: { status: 500 } })),
    { at: 600, ...HEALTHY, kimi: kimiOk() },
    { at: 630, codex: codexOk(), kimi: { truncated: true, body: { usage: {} } } },
  ]);
  assert.deepEqual(run.trace.map((step) => step.requests.filter((line) => line.includes('"kimi"')).length), [1, 1, 1, 0, 1, 0, 0, 1, 1, 1]);
  assert.equal(run.trace[3].answer.snapshot.kimi.weekly.usedPercent, 26);
  assert.ok(events(run).includes("provider_recovered"));
});

test("Kimi: without a login it is left out, and a broken login is an error", async () => {
  const run = await compare([
    { at: 0, ...HEALTHY, kimiLogin: null },
    { at: 30, codex: codexOk() },
    { at: 60, codex: codexOk(), kimiLogin: `{"access_token":"${SECRET}` },
    { at: 90, codex: codexOk(), kimiLogin: {} },
    { at: 150, codex: codexOk(), kimiLogin: kimiLogin({ expires_at: 5, refresh_token: undefined }) },
    { at: 270, codex: codexOk(), kimiLogin: null },
  ]);
  assert.equal(run.trace[0].answer.snapshot.status, "ok");
  assert.equal(run.trace[2].answer.snapshot.kimi.error, "kimi_unavailable");
  assert.equal(last(run).kimi, undefined);
  assert.equal(events(run).filter((event) => event === "kimi_provider_disabled").length, 1);
});

test("Kimi: quota shapes", async () => {
  const detail = (value, window = { duration: 300, timeUnit: "TIME_UNIT_MINUTE" }) => ({ limits: [{ window, detail: value }] });
  const shapes = [
    { limits: [] }, { limits: null }, detail({ used: 5, limit: 0 }), detail({ used: 130, limit: 100, resetTime: "nonsense" }), detail({ used: "", limit: "50" }),
    detail({ used: 1, limit: 3 }, { duration: "300", timeUnit: "TIME_UNIT_MINUTE" }), detail({ used: 1, limit: 3 }, { duration: 5, timeUnit: "TIME_UNIT_HOUR" }),
    { usage: { limit: 100, remaining: 140 } }, { usage: { limit: 3, remaining: 1, resetTime: "2027-01-06T07:35:48+08:00" } },
    { usage: { limit: "0", remaining: 1 } }, { usage: { limit: 10 } }, { usage: null },
  ];
  const steps = shapes.map((shape, index) => ({ at: index * 30, ...HEALTHY, kimi: kimiOk(shape) }));
  steps[0].kimiLogin = kimiLogin();
  const run = await compare(steps);
  assert.equal(run.trace[3].answer.snapshot.kimi.fiveHour.usedPercent, 100);
  assert.equal(last(run).kimi.status, "error");
});

test("a strict refresh (--once) fails as a whole with the first provider's error", async () => {
  const failures = [
    { codex: codexDown("no Codex") },
    { claude: { status: 500 } },
    { kimi: { status: 429 } },
    { codex: codexDown("no Codex"), claude: { status: 500 }, kimi: { status: 500 } },
    {},
  ];
  const run = await compare(failures.map((failure, index) => ({ at: index * 600, strict: true, ...HEALTHY, kimi: kimiOk(), kimiLogin: kimiLogin(), ...failure })));
  assert.deepEqual(run.trace.map((step) => Boolean(step.answer.error)), [true, true, true, true, false]);
});

test("Antigravity: pools, ports and the extension server", async () => {
  const antigravity = await new MockProviders().start();
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), "bridge-discovery-"));
  const certificate = spawnSync(
    "openssl",
    ["req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-days", "2", "-subj", "/CN=localhost", "-keyout", "key.pem", "-out", "cert.pem"],
    { cwd: directory, encoding: "utf8" },
  );
  assert.equal(certificate.status, 0, certificate.stderr);
  const secure = await new MockProviders().start({
    tls: { key: fs.readFileSync(path.join(directory, "key.pem")), cert: fs.readFileSync(path.join(directory, "cert.pem")) },
  });
  const answers = path.join(directory, "servers.json");
  const discovery = path.join(directory, process.platform === "win32" ? "discover.cmd" : "discover.sh");
  fs.writeFileSync(discovery, process.platform === "win32" ? `@type "${answers}"\r\n` : `#!/bin/sh\ncat '${answers}'\n`, { mode: 0o755 });
  const candidate = (extra) => ({ pid: 42, csrfToken: `${SECRET}-csrf`, ports: [], extensionServerPort: null, extensionServerCsrfToken: null, ...extra });
  // The ports differ between runs of this test but not between the two bridges.
  const step = (at, servers, response, extra = {}) => ({
    at,
    codex: codexOk(),
    claude: claudeOk(),
    fable: fableOk(),
    with: () => {
      fs.writeFileSync(answers, typeof servers === "string" ? servers : JSON.stringify(servers));
      for (const provider of [antigravity, secure]) if (response) provider.set({ antigravity: response });
      return { claude: claudeOk(), fable: fableOk() };
    },
    ...extra,
  });
  try {
    // A scripted answer is shared, so the two bridges take their turns one after the other.
    const steps = [
      step(0, "[]"),
      step(30, [candidate({ ports: [1, secure.port, secure.port, 70000, "x"] })], antigravityOk()),
      step(60, [candidate({ extensionServerPort: antigravity.port })], antigravityOk()),
      step(330, candidate({ extensionServerPort: antigravity.port, extensionServerCsrfToken: "extension" }), antigravityOk([bucket("gemini-weekly", undefined, { remaining: { remainingFraction: "0.2", resetTime: "2027-01-03T00:00:00Z" } })])),
      step(630, [candidate({ extensionServerPort: antigravity.port })], { status: 404 }),
      step(930, [candidate({ extensionServerPort: antigravity.port })], { status: 401 }),
      step(1230, [candidate({ extensionServerPort: antigravity.port })], { status: 503 }),
      step(1530, [candidate({ extensionServerPort: antigravity.port })], { status: 200, body: SECRET }),
      step(1830, [candidate({ extensionServerPort: antigravity.port })], antigravityOk([bucket("3p-5h", 0.5)])),
      step(2130, [candidate({ extensionServerPort: antigravity.port })], { hang: true }),
      step(2430, "not json"),
      step(2730, [candidate({ pid: 0, ports: [secure.port] }), candidate({ csrfToken: "", ports: [secure.port] }), candidate({})]),
    ];
    const runs = [];
    for (const kind of ["node", "rust"]) {
      const driver = await Driver.start(kind, { args: SHORT_TIMEOUT, env: { PARITY_DISCOVERY: discovery } });
      antigravity.requests = [];
      secure.requests = [];
      try {
        runs.push({ ...(await observe(driver, steps)), asked: [antigravity.requests, secure.requests] });
      } finally {
        await driver.stop();
      }
    }
    assert.deepEqual(runs[1], runs[0]);
    assert.equal(runs[1].trace[0].answer.snapshot.antigravity, undefined);
    assert.deepEqual(runs[1].trace[1].answer.snapshot.antigravity.thirdParty.fiveHour.usedPercent, 75);
    assert.equal(last(runs[1]).antigravity.status, "error");
    assert.equal(last(runs[1]).antigravity.weekly.usedPercent, 80);
  } finally {
    await antigravity.stop();
    await secure.stop();
    fs.rmSync(directory, { recursive: true, force: true });
  }
});

// A repeatable source of odd values (mulberry32).
function generator(seed) {
  const random = () => {
    seed = (seed + 0x6d2b79f5) | 0;
    let value = Math.imul(seed ^ (seed >>> 15), 1 | seed);
    value = (value + Math.imul(value ^ (value >>> 7), 61 | value)) ^ value;
    return ((value ^ (value >>> 14)) >>> 0) / 4294967296;
  };
  const pick = (list) => list[Math.floor(random() * list.length)];
  return { random, pick };
}

test("whatever is on disk, both publish the same allowlisted snapshot", async () => {
  const { random, pick } = generator(20270101);
  const scalar = () => pick([null, true, false, 0, 1, -1, 0.5, 42, 42.0, 100, 100.5, 1e12, 1e13, 1800000000, "", "ok", "error", "partial", "twelve", "claude_unavailable", "Bad Code", "USD", "usd", iso(0), "2027-01-01", "2027-02-30T00:00:00Z", "yesterday", `x ${SECRET}`, "é".repeat(64), "é".repeat(65), "😀".repeat(33), [], {}]);
  const maybe = (make) => (random() < 0.75 ? make() : scalar());
  const some = (fields) => Object.fromEntries(Object.entries(fields).filter(() => random() < 0.8).map(([key, make]) => [key, maybe(make)]));
  const secrets = { accessToken: () => SECRET, _retryDelayMs: () => 30_000, pid: () => 4242 };
  const limit = () => some({ usedPercent: () => pick([0, 12, 99.5, 100, 101, -1]), resetsAt: () => pick([0, 1800000000, -1]), windowDurationMins: () => pick([300, 10080, 0]), ...secrets });
  const provider = () =>
    some({
      status: () => pick(["ok", "error"]), fetchedAt: () => iso(0), lastAttemptAt: () => iso(5), error: () => "codex_unavailable",
      fiveHour: limit, weekly: limit, thirdParty: () => some({ fiveHour: limit, weekly: limit, ...secrets }),
      fable: () => some({ fetchedAt: () => iso(1), weekly: limit, ...secrets }), planType: () => pick(["pro", "max"]),
      credits: () => some({ balance: () => pick([0, 25.5, 66279, -1, 1e12, 1e13]), currency: () => "USD", expiresAt: () => pick([1800000000, 0]), fetchedAt: () => SECRET }), ...secrets,
    });
  const snapshots = Array.from({ length: 400 }, () =>
    random() < 0.05
      ? pick([null, 5, "text", [], { schemaVersion: 2, status: "ok" }, { schemaVersion: "1", status: "ok" }, { schemaVersion: 1, status: "fine" }, { schemaVersion: 1 }])
      : { schemaVersion: 1, status: pick(["ok", "partial", "error"]), ...some({ fetchedAt: () => iso(0), lastAttemptAt: () => iso(5), error: () => "bridge_unavailable", claude: provider, codex: provider, kimi: provider, antigravity: provider, other: provider, ...secrets }) },
  );
  const texts = [...snapshots.map((snapshot) => JSON.stringify(snapshot)), "", "not json", `{"schemaVersion":1,"status":"ok"`, `{"schemaVersion":1.0,"status":"ok"}`];
  const drivers = await Promise.all(["node", "rust"].map((kind) => Driver.start(kind)));
  try {
    let published = 0;
    for (const text of texts) {
      for (const driver of drivers) fs.writeFileSync(driver.files.output, text);
      const [node, rust] = await Promise.all(drivers.map((driver) => driver.published()));
      assert.deepEqual({ ...rust, body: JSON.parse(rust.body) }, { ...node, body: JSON.parse(node.body) }, text);
      // planType is free text by design; nothing else may carry the marker.
      const parsed = JSON.parse(rust.body);
      for (const name of ["claude", "codex", "kimi", "antigravity"]) delete parsed[name]?.planType;
      assert.doesNotMatch(JSON.stringify(parsed), new RegExp(`${SECRET}|accessToken|_retryDelayMs|4242|other`), text);
      if (rust.status === 200) published += 1;
    }
    assert.ok(published > 350, String(published));
  } finally {
    await Promise.all(drivers.map((driver) => driver.stop()));
  }
});

test("both start from any snapshot an older bridge may have left", async () => {
  const old = [
    { schemaVersion: 1, status: "ok" },
    { schemaVersion: 1, status: "ok", fetchedAt: iso(-400), claude: { fiveHour: { usedPercent: 1 } }, codex: { weekly: { usedPercent: 2 } } },
    { schemaVersion: 1, status: "ok", fetchedAt: iso(-400), claude: null, codex: [], kimi: { status: "ok", fetchedAt: iso(-10), weekly: {} }, antigravity: { status: "ok", fetchedAt: iso(-10), weekly: { usedPercent: 9 } } },
    { schemaVersion: 1, status: "ok", fetchedAt: 5, claude: { status: "ok", fetchedAt: iso(-10), _fableRetryDelayMs: "soon", fable: null }, codex: { status: "error", error: "codex_unavailable", lastAttemptAt: iso(-3) } },
    { schemaVersion: 1, claude: { status: "ok", fetchedAt: iso(-400), _retryDelayMs: 120_000, _fableRetryDelayMs: 60_000, _fableAttemptAt: "never", credits: { balance: 3, fetchedAt: "never" } } },
    { schemaVersion: 3, status: "ok", claude: { status: "ok" } },
    "not json",
    "",
  ];
  const answers = { claude: { status: 503 }, fable: { status: 429 }, kimi: { status: 500 }, kimiLogin: kimiLogin() };
  await compare(old.flatMap((previous, index) => [
    { at: index * 7200, previous: JSON.parse(JSON.stringify(previous)), ...answers, codex: codexDown() },
    { at: index * 7200 + 1, previous, ...answers, session: "failed", codex: codexDown() },
  ]));
});

test("diagnostics are redacted alike", async () => {
  const { pick, random } = generator(7);
  const home = "C:\\Users\\test";
  const pieces = [
    "Authorization: Bearer ", "bearer  ", "secret-value-123", '{"accessToken":"', "refresh_token=", "'api_key' : '", '"', "'", ", ", "; ", " ", "\n", "token", "Password:", "sk-ant-", "ghp_", "AKIA", "abcdefgh1234",
    "eyJhbGci.eyJzdWIi.c2ln", "D:\\Program Files\\Claude\\a.json", " and ", " because ", "\\\\server\\private share\\x", "C:/Users/test/.claude/x", home, "ENOENT: no such file", "https://example.test/?access_token=q", "é😀", "x".repeat(120), "}", "]", "android ", "C:\\", "(D:\\x)", "`",
  ];
  const messages = Array.from({ length: 3000 }, () => Array.from({ length: 1 + Math.floor(random() * 9) }, () => pick(pieces)).join(""));
  const drivers = await Promise.all(["node", "rust"].map((kind) => Driver.start(kind)));
  try {
    const [node, rust] = await Promise.all(drivers.map((driver) => driver.send("redact", { messages, home })));
    messages.forEach((message, index) => assert.equal(rust.messages[index].replace(/\ufffd$/, ""), node.messages[index].replace(/[\ud800-\udbff]$/, ""), JSON.stringify(message)));
  } finally {
    await Promise.all(drivers.map((driver) => driver.stop()));
  }
});

// Local times are read in the time zone of the system, which a test on Windows cannot set.
test("dates are read alike", async () => {
  const values = [
    "2027-01-05T04:00:00.997212+00:00", "2027-01-05T04:00:00Z", "2027-01-05T04:00Z", "2027-01-05", "2027-01", "2027", "2027-01-05T04:00:00", "2027-07-05T04:00:00.5", "2027-01-05T24:00:00Z", "2027-01-05T24:00:01Z",
    "2027-01-05T04:00:00+05:30", "2027-01-05T04:00:00-0800", "2027-01-05 04:00:00Z", "2027-02-30T00:00:00Z", "2027-13-01", "2027-01-32", "2027-01-05T25:00:00Z", "2027-01-05T04:60:00Z", "2027-01-05T04:00:60Z", "", "soon", "2027-01-05T", "2027-01-05T04", "2024-02-29T12:00:00.123456789Z", "1969-12-31T23:59:59.999Z",
  ];
  const drivers = await Promise.all(["node", "rust"].map((kind) => Driver.start(kind, { env: process.platform === "win32" ? {} : { TZ: "America/New_York" } })));
  try {
    const [node, rust] = await Promise.all(drivers.map((driver) => driver.send("dates", { values })));
    values.forEach((value, index) => assert.equal(rust.values[index], node.values[index], value));
  } finally {
    await Promise.all(drivers.map((driver) => driver.stop()));
  }
});

// Where the Rust bridge is meant to differ. Each case shows both behaviours, so that a
// change on either side is noticed. docs/rust-bridge.md explains them.
test("intended difference: a broken login or response is not quoted in the log", async () => {
  const runs = {};
  for (const kind of ["node", "rust"]) {
    const driver = await Driver.start(kind);
    try {
      fs.writeFileSync(driver.files.claude, `{"claudeAiOauth":{"accessToken":${SECRET}}}`);
      await observe(driver, [{ at: 0, codex: codexOk() }]);
      fs.writeFileSync(driver.files.claude, JSON.stringify({ claudeAiOauth: { accessToken: "synthetic" } }));
      await observe(driver, [{ at: 600, codex: codexOk(), claude: claudeOk(), fable: { status: 200, body: `<p>${SECRET}</p>` } }]);
      runs[kind] = driver.log().filter((line) => line.provider === "claude").map((line) => line.message);
    } finally {
      await driver.stop();
    }
  }
  assert.match(runs.node.join("\n"), /"<p>synthet"/);
  assert.deepEqual(runs.rust, ["Claude Code credentials are not valid JSON", "Claude usage response is not valid JSON"]);
});

test("intended difference: a time is ISO 8601, so it cannot carry other text", async () => {
  const published = {};
  for (const kind of ["node", "rust"]) {
    const driver = await Driver.start(kind);
    try {
      fs.writeFileSync(driver.files.output, JSON.stringify({ schemaVersion: 1, status: "ok", fetchedAt: `2027 (${SECRET})` }));
      published[kind] = JSON.parse((await driver.published()).body);
    } finally {
      await driver.stop();
    }
  }
  assert.equal(published.node.fetchedAt, `2027 (${SECRET})`);
  assert.deepEqual(published.rust, { schemaVersion: 1, status: "ok" });
});

test("intended difference: a rotated Kimi login is readable by its owner only, as before", { skip: process.platform === "win32" }, async () => {
  const modes = {};
  for (const kind of ["node", "rust"]) {
    const driver = await Driver.start(kind);
    try {
      fs.writeFileSync(driver.files.kimi, JSON.stringify(kimiLogin({ expires_at: 0 })), { mode: 0o600 });
      await observe(driver, [{ at: 0, ...HEALTHY, kimi: kimiOk(), kimiToken: { status: 200, body: { access_token: "new", refresh_token: "newer", expires_in: 900 } } }]);
      modes[kind] = (fs.statSync(driver.files.kimi).mode & 0o777).toString(8);
    } finally {
      await driver.stop();
    }
  }
  assert.deepEqual(modes, { node: "644", rust: "600" });
});

test("intended difference: a redirect is a failure, and the login goes nowhere else", async () => {
  const asked = {};
  for (const kind of ["node", "rust"]) {
    const driver = await Driver.start(kind);
    try {
      const redirect = (path) => ({ status: 302, headers: { Location: `${driver.providers.base}/elsewhere/${path}` } });
      const { trace } = await observe(driver, [{ at: 0, codex: codexOk(), claude: redirect("claude"), fable: redirect("fable"), kimi: redirect("kimi"), kimiLogin: kimiLogin() }]);
      const { claude, kimi } = trace[0].answer.snapshot;
      assert.deepEqual([claude.status, kimi.status], ["error", "error"]);
      asked[kind] = trace[0].requests.filter((line) => line.includes("/elsewhere/")).length;
    } finally {
      await driver.stop();
    }
  }
  assert.deepEqual(asked, { node: 3, rust: 0 });
});
