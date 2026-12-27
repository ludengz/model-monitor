const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const http = require("node:http");
const { startSnapshotServer } = require("../codex-usage-bridge");
const model = require("../monitor/model");
const { rows, remaining } = model;

test("monitor isolates provider failures and retains stale values", () => {
  const now = Date.now();
  const provider = { status: "ok", fetchedAt: new Date(now).toISOString(), fiveHour: { usedPercent: 25, resetsAt: now / 1000 + 600 } };
  const snapshot = { status: "partial", claude: provider, codex: { ...provider, status: "error" }, kimi: { ...provider, status: "error" }, antigravity: { ...provider, status: "error" } };
  const result = rows(snapshot, now);
  assert.deepEqual(result.map(row => [row.key, row.stale]), [["claude", false], ["codex", true]]);
  assert.equal(result[1].fiveHour.value, 25);
  assert.ok(rows(snapshot, now, false).every(row => row.stale));
  assert.equal(rows({ codex: provider }, now + 121000)[1].stale, true);
  assert.equal(rows(snapshot, now + 121000)[0].stale, false);
});

test("monitor adds a weekly-only Fable row under Claude when reported", () => {
  const now = Date.now();
  const claude = { status: "ok", fetchedAt: new Date(now).toISOString(), weekly: { usedPercent: 15 }, fable: { weekly: { usedPercent: 23, resetsAt: now / 1000 + 3600 } } };
  const result = rows({ claude }, now);
  assert.deepEqual(result.map(row => row.key), ["claude", "fable", "codex"]);
  assert.equal(result[1].fiveHour, null);
  assert.equal(result[1].weekly.value, 23);
  assert.equal(result[1].stale, false);
  assert.equal(rows({ claude }, now + 361000)[1].stale, true);
  assert.deepEqual(rows({ claude: { ...claude, fable: undefined } }, now).map(row => row.key), ["claude", "codex"]);
  // A retained Fable value ages on its own timestamp while Claude stays fresh.
  const retained = { ...claude, fable: { ...claude.fable, fetchedAt: new Date(now - 361000).toISOString() } };
  const [claudeRow, fableRow] = rows({ claude: retained }, now);
  assert.equal(claudeRow.stale, false);
  assert.equal(fableRow.stale, true);
  assert.equal(fableRow.weekly.value, 23);
});

test("monitor handles absent and malformed windows without fabricated usage", () => {
  assert.equal(rows(null).length, 2);
  assert.ok(rows(null).every(row => row.waiting && row.fiveHour.value === null));
  assert.equal(rows({ claude: { fiveHour: { usedPercent: Infinity } } })[0].fiveHour.value, null);
  assert.equal(rows({ claude: { fiveHour: { usedPercent: 120 } } })[0].fiveHour.value, 100);
  assert.equal(remaining(10, 10000), "reset pending");
  assert.equal(remaining(0, 0), "reset unavailable");
  assert.equal(remaining(86400 + 7200, 0), "resets in 1d 2h");
});

test("monitor serves only its fixed assets and keeps loopback origins explicit", async () => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), "monitor-http-"));
  const snapshotPath = path.join(directory, "usage.json");
  fs.writeFileSync(snapshotPath, JSON.stringify({ schemaVersion: 1, status: "partial" }));
  const server = await startSnapshotServer({ outputPath: snapshotPath, port: 0 });
  const origin = `http://127.0.0.1:${server.address().port}`;
  try {
    for (const resource of ["/monitor", "/monitor/", "/monitor/monitor.css", "/monitor/model.js", "/monitor/monitor.js", "/monitor/tray", "/monitor/tray.css", "/monitor/tray.js"]) {
      const response = await fetch(origin + resource);
      assert.equal(response.status, 200, resource);
      assert.match(response.headers.get("content-security-policy"), /frame-ancestors 'none'/);
      assert.ok((await response.text()).length > 50);
    }
    assert.equal((await fetch(origin + "/usage.json", { headers: { Origin: origin } })).status, 200);
    for (const badOrigin of ["null", "http://localhost:17777", "https://evil.example"]) {
      assert.equal((await fetch(origin + "/usage.json", { headers: { Origin: badOrigin } })).status, 403);
    }
    const badHost = await new Promise((resolve, reject) => {
      http.get(origin + "/monitor", { headers: { Host: "evil.example" } }, response => {
        response.resume();
        resolve(response.statusCode);
      }).on("error", reject);
    });
    assert.equal(badHost, 403);
    for (const resource of ["/codex-usage-bridge.js", "/monitor/../package.json", "/monitor/%2e%2e/package.json", "/monitor/__proto__"]) {
      assert.equal((await fetch(origin + resource)).status, 404);
    }
    assert.equal((await fetch(origin + "/monitor", { method: "POST" })).status, 404);
  } finally {
    await new Promise(resolve => server.close(resolve));
    fs.rmSync(directory, { recursive: true, force: true });
  }
});

const NOW = Date.UTC(2026, 10, 19, 12, 0, 0);
const WEEK = 7 * 86400;
// A window whose given share has elapsed at NOW.
function windowAt(usedPercent, elapsed, spanSeconds = WEEK, extra = {}) {
  return { usedPercent, resetsAt: NOW / 1000 + (1 - elapsed) * spanSeconds, ...extra };
}
function provider(windows, fetchedAt = NOW) {
  return { status: "ok", fetchedAt: new Date(fetchedAt).toISOString(), ...windows };
}

test("monitor forecasts each window from its pace", () => {
  const [ahead] = rows({ claude: provider({ weekly: windowAt(44, 0.3) }) }, NOW);
  assert.ok(Math.abs(ahead.weekly.elapsed - 0.3) < 1e-9);
  assert.ok(Math.abs(ahead.weekly.projected - 44 / 0.3) < 1e-6);
  assert.equal(ahead.weekly.tone, "warn");
  assert.equal(model.forecast(ahead.weekly, NOW), "Runs out in 2d 16h at this pace");
  assert.deepEqual(model.cells(ahead.weekly), ["filled", "filled", "filled", "ahead", ...Array(6).fill("empty")]);

  const [calm] = rows({ claude: provider({ weekly: windowAt(20, 0.5) }) }, NOW);
  assert.equal(calm.weekly.tone, "calm");
  assert.equal(model.forecast(calm.weekly, NOW), "On pace for 40% by reset");
  assert.ok(model.cells(calm.weekly).every(cell => cell !== "ahead"));

  // Too early in the window to extrapolate: no forecast and no amber cells.
  const [early] = rows({ claude: provider({ weekly: windowAt(9, 0.02) }) }, NOW);
  assert.equal(early.weekly.projected, null);
  assert.equal(model.forecast(early.weekly, NOW), "Too early to forecast");
  assert.ok(model.cells(early.weekly).every(cell => cell !== "ahead"));

  // Reported window lengths win over the defaults; a full window is critical.
  const codex = rows({ codex: provider({ fiveHour: windowAt(30, 0.5, 300 * 60, { windowDurationMins: 300 }), weekly: windowAt(100, 0.9) }) }, NOW)[1];
  assert.ok(Math.abs(codex.fiveHour.projected - 60) < 1e-6);
  assert.equal(codex.weekly.tone, "critical");
  assert.match(model.forecast(codex.weekly, NOW), /^Limit reached · back in 16h 48m$/);
  // No reset time means no pace, never a fabricated forecast.
  const [unknown] = rows({ claude: provider({ weekly: { usedPercent: 50 } }) }, NOW);
  assert.equal(unknown.weekly.projected, null);
  assert.equal(model.forecast(unknown.weekly, NOW), "");
});

test("tray state shows the limit most at risk unless one is pinned", () => {
  const snapshot = {
    claude: provider({ weekly: windowAt(60, 0.7) }),
    codex: provider({ fiveHour: windowAt(45, 0.3, 300 * 60, { windowDurationMins: 300 }), weekly: windowAt(10, 0.4) }),
  };
  const list = rows(snapshot, NOW);
  const auto = model.trayState(list, { pinned: null, remaining: false }, NOW);
  // Codex 5H is lower than Claude 7D but on pace to run out, so it ranks first.
  assert.equal(auto.id, "codex.fiveHour");
  assert.equal(auto.text, "45");
  assert.equal(auto.tone, "warn");
  assert.equal(auto.pinned, false);
  assert.ok(auto.tooltip.length <= 127);
  assert.match(auto.tooltip, /^Codex 5H 45% · Runs out in /);
  assert.match(auto.tooltip, /\nClaude: 7D 60%\nCodex: 5H 45% · 7D 10%$/);

  const pinned = model.trayState(list, { pinned: "claude.weekly", remaining: false }, NOW);
  assert.deepEqual([pinned.id, pinned.text, pinned.tone, pinned.pinned], ["claude.weekly", "60", "calm", true]);
  assert.equal(model.trayState(list, { pinned: "kimi.weekly" }, NOW).id, "codex.fiveHour");

  const left = model.trayState(list, { pinned: null, remaining: true }, NOW);
  assert.deepEqual([left.text, left.fraction], ["55", 0.55]);
  assert.match(left.tooltip, /Claude: 7D 40% left/);

  const offline = model.trayState(rows(snapshot, NOW, false), { pinned: null }, NOW);
  assert.equal(offline.tone, "stale");
  assert.match(offline.tooltip, /\(stale\)/);

  const empty = model.trayState(rows(null, NOW), undefined, NOW);
  assert.deepEqual([empty.text, empty.tone, empty.id], ["", "none", null]);
});

test("tray tooltip stays within the shell limit", () => {
  const busy = rows({
    claude: provider({ fiveHour: windowAt(95, 0.2, 18000), weekly: windowAt(91, 0.3), fable: { fetchedAt: new Date(NOW).toISOString(), weekly: windowAt(97, 0.3) } }),
    codex: provider({ fiveHour: windowAt(99, 0.1, 18000), weekly: windowAt(93, 0.2) }),
  }, NOW);
  const state = model.trayState(busy, { pinned: null, remaining: true }, NOW);
  assert.equal(state.tone, "critical");
  assert.ok(state.tooltip.length <= 127, state.tooltip);
});

test("alerts fire once per window at 90% and at the limit", () => {
  const near = rows({ claude: provider({ weekly: windowAt(92, 0.8) }) }, NOW);
  const [first] = model.alertsDue(near, {}, NOW);
  assert.equal(first.title, "Claude 7D at 92%");
  assert.match(first.text, /^Resets in 1d 9h\./);
  const seen = Object.fromEntries(first.keys.map(key => [key, NOW]));
  assert.deepEqual(model.alertsDue(near, seen, NOW), []);

  // Reaching the limit is a new alert even after the 90% one.
  const full = rows({ claude: provider({ weekly: windowAt(100, 0.8) }) }, NOW);
  const [limit] = model.alertsDue(full, seen, NOW);
  assert.equal(limit.title, "Claude 7D limit reached");

  // The next window alerts again; stale readings never alert.
  const next = rows({ claude: provider({ weekly: windowAt(92, 0.8 - 1 / 7) }) }, NOW);
  assert.equal(model.alertsDue(next, seen, NOW).length, 1);
  assert.deepEqual(model.alertsDue(rows({ claude: provider({ weekly: windowAt(95, 0.8) }) }, NOW, false), {}, NOW), []);

  // Records expire by when they were made; malformed entries are dropped.
  const pruned = model.pruneSeen({ ...seen, "codex.weekly@100:90": NOW - 9 * 86400000, junk: NOW, "claude.weekly@1:90": true }, NOW);
  assert.deepEqual(Object.keys(pruned), Object.keys(seen));
});

test("a window without a reset time alerts once, not on every pass", () => {
  const list = rows({ claude: provider({ weekly: { usedPercent: 95 } }) }, NOW);
  let seen = {};
  const shown = [];
  for (let minute = 0; minute < 5; minute++) {
    const now = NOW + minute * 60000;
    seen = model.pruneSeen(seen, now);
    for (const alert of model.alertsDue(list, seen, now)) {
      shown.push(alert.title);
      for (const key of alert.keys) seen[key] = now;
    }
  }
  assert.deepEqual(shown, ["Claude 7D at 95%"]);
});

test("remaining mode rounds the same way everywhere", () => {
  const list = rows({ claude: provider({ weekly: windowAt(45.5, 0.5) }) }, NOW);
  const [m] = model.metrics(list);
  const prefs = { pinned: null, remaining: true };
  assert.equal(model.shownValue(m, prefs), 55);
  assert.equal(model.percentText(m, prefs), "55% left");
  assert.equal(model.trayState(list, prefs, NOW).text, "55");
});

test("preferences are sanitized and survive unavailable storage", () => {
  const store = new Map();
  const storage = { getItem: key => store.get(key) ?? null, setItem: (key, value) => store.set(key, value) };
  const blank = { pinned: null, pinnedAlso: [], remaining: false, alerts: true, island: true, style: "compact" };
  assert.deepEqual(model.readPrefs(storage), blank);
  store.set(model.PREFS_KEY, JSON.stringify({ pinned: "codex.fiveHour", remaining: true, alerts: false }));
  assert.deepEqual(model.readPrefs(storage), { pinned: "codex.fiveHour", pinnedAlso: [], remaining: true, alerts: false, island: true, style: "compact" });
  for (const pinned of ["__proto__.weekly", "codex.daily", 7]) {
    store.set(model.PREFS_KEY, JSON.stringify({ pinned, pinnedAlso: pinned, remaining: "yes", style: "wide" }));
    assert.deepEqual(model.readPrefs(storage), blank);
  }
  store.set(model.PREFS_KEY, "{not json");
  assert.equal(model.readPrefs(storage).pinned, null);
  assert.equal(model.writePrefs(storage, { pinned: "claude.weekly", remaining: false }), true);
  assert.deepEqual(JSON.parse(store.get(model.PREFS_KEY)), { pinned: "claude.weekly", pinnedAlso: [], remaining: false, alerts: true, island: true, style: "compact" });
  // A host may start from another choice than the Windows panel does. It holds until
  // one is stored, and anything stored that is not a choice is none.
  const left = { remaining: true };
  store.clear();
  assert.deepEqual(model.readPrefs(storage, left), { ...blank, remaining: true });
  store.set(model.PREFS_KEY, JSON.stringify({ pinned: "claude.weekly", remaining: "yes" }));
  assert.equal(model.readPrefs(storage, left).remaining, true);
  store.set(model.PREFS_KEY, JSON.stringify({ remaining: false }));
  assert.equal(model.readPrefs(storage, left).remaining, false);
  const broken = { getItem() { throw new Error("denied"); }, setItem() { throw new Error("denied"); } };
  assert.deepEqual(model.readPrefs(broken), blank);
  assert.equal(model.writePrefs(broken, {}), false);
  assert.deepEqual(model.readPrefs(null), blank);
});

test("further pinned limits are kept for hosts with room for more than one", () => {
  const store = new Map();
  const storage = { getItem: key => store.get(key) ?? null, setItem: (key, value) => store.set(key, value) };
  const pins = stored => {
    store.set(model.PREFS_KEY, JSON.stringify(stored));
    const { pinned, pinnedAlso } = model.readPrefs(storage);
    return [pinned, pinnedAlso];
  };
  assert.deepEqual(pins({ pinned: "claude.weekly", pinnedAlso: ["fable.weekly", "codex.weekly"] }), ["claude.weekly", ["fable.weekly", "codex.weekly"]]);
  // The same limit twice is one pin, and a further pin without a first is the first.
  assert.deepEqual(pins({ pinned: "claude.weekly", pinnedAlso: ["claude.weekly"] }), ["claude.weekly", []]);
  assert.deepEqual(pins({ pinned: null, pinnedAlso: ["fable.weekly", "codex.weekly"] }), ["fable.weekly", ["codex.weekly"]]);
  assert.deepEqual(pins({ pinned: "codex.daily", pinnedAlso: ["fable.weekly", 7] }), ["fable.weekly", []]);
  // While there were at most two pins, the second was stored by itself.
  assert.deepEqual(pins({ pinned: "fable.weekly", pinnedAlso: "claude.weekly" }), ["fable.weekly", ["claude.weekly"]]);
  assert.deepEqual(pins({ pinned: "fable.weekly", pinnedAlso: null }), ["fable.weekly", []]);

  assert.equal(model.writePrefs(storage, { pinned: "codex.weekly", pinnedAlso: ["claude.weekly"], remaining: true }), true);
  assert.deepEqual(JSON.parse(store.get(model.PREFS_KEY)), { pinned: "codex.weekly", pinnedAlso: ["claude.weekly"], remaining: true, alerts: true, island: true, style: "compact" });
  // The tray icon has room for one number: the first pin.
  const list = rows({ claude: provider({ weekly: windowAt(60, 0.7) }), codex: provider({ weekly: windowAt(20, 0.5) }) }, NOW);
  assert.equal(model.trayState(list, model.readPrefs(storage), NOW).id, "codex.weekly");
});

test("card lays out only the periods some row reports", () => {
  // Plans without a 5-hour limit report weekly windows only, so the 5H column goes.
  const weeklyOnly = rows({ claude: provider({ weekly: windowAt(66, 0.55) }), codex: provider({ weekly: windowAt(30, 0.2) }) }, NOW);
  assert.deepEqual(model.columns(weeklyOnly), ["weekly"]);
  // One provider with a 5-hour window keeps both columns for every row.
  const mixed = rows({ claude: provider({ weekly: windowAt(66, 0.55) }), codex: provider({ fiveHour: windowAt(40, 0.5, 18000), weekly: windowAt(30, 0.2) }) }, NOW);
  assert.deepEqual(model.columns(mixed), ["fiveHour", "weekly"]);
  // Nothing reported yet: both columns stay, so the card keeps its shape while waiting.
  assert.deepEqual(model.columns(rows(null, NOW)), ["fiveHour", "weekly"]);

  const [claude, codex] = mixed;
  assert.equal(model.caption(claude.fiveHour, "fiveHour", claude), "no 5H limit");
  assert.equal(model.caption(codex.fiveHour, "fiveHour", codex), "resets in 2h 30m");
  const [waiting] = rows(null, NOW);
  assert.equal(model.caption(waiting.weekly, "weekly", waiting), "waiting for data");
  const [malformed] = rows({ claude: provider({ weekly: { usedPercent: "many" } }) }, NOW);
  assert.equal(model.caption(malformed.weekly, "weekly", malformed), "reading unavailable");
  // A provider that has only ever failed has no plan to read a missing limit from,
  // and no reading whose age could be given.
  const [failed] = rows({ claude: { status: "error", fetchedAt: new Date(NOW - 3 * 3600000).toISOString(), error: "claude_unavailable" } }, NOW);
  assert.deepEqual([failed.waiting, failed.stale, model.caption(failed.fiveHour, "fiveHour", failed), model.staleAge(failed, NOW)], [false, true, "reading unavailable", ""]);

  // Twenty cells in the wide layout: 5% each, amber past the pace point.
  const wide = model.cells(claude.weekly, 20);
  assert.equal(wide.length, 20);
  assert.deepEqual([wide.filter(cell => cell === "filled").length, wide.filter(cell => cell === "ahead").length], [11, 2]);
});

test("short forecasts name the outcome and its tone", () => {
  const list = model.metrics(rows({
    claude: provider({ fiveHour: windowAt(9, 0.02, 18000), weekly: windowAt(44, 0.3) }),
    codex: provider({ fiveHour: windowAt(20, 0.5, 18000), weekly: windowAt(100, 0.9) }),
  }, NOW));
  assert.deepEqual(list.map(m => model.shortForecast(m, NOW)), [
    { text: "", tone: "none" },
    { text: "runs out in 2d 16h", tone: "warn" },
    { text: "on pace for 40%", tone: "calm" },
    { text: "limit reached", tone: "critical" },
  ]);
  assert.deepEqual(model.shortForecast(rows(null, NOW)[0].weekly, NOW), { text: "", tone: "none" });
});

test("reset clock gives the local time, with the day when it is not today", () => {
  const noon = new Date(2026, 10, 19, 12, 0, 0).getTime();
  // ICU separates the time and AM/PM with a narrow no-break space.
  const clock = offsetMs => model.resetClock({ resetsAt: noon + offsetMs }, noon, "en-US").replace(/\s/g, " ");
  assert.equal(clock(3 * 3600000), "3:00 PM");
  assert.equal(clock(2 * 86400000), "Sat 12:00 PM");
  // A week out lands on today's weekday, so the date replaces it.
  assert.equal(clock(6.5 * 86400000), "Nov 26 12:00 AM");
  assert.equal(clock(-1000), "");
  assert.equal(model.resetClock({ resetsAt: null }, noon, "en-US"), "");
});

test("stale rows report the age of their last reading", () => {
  const snapshot = { claude: provider({ weekly: windowAt(50, 0.5) }, NOW - 12 * 60000), codex: provider({ weekly: windowAt(10, 0.4) }) };
  const [claude, codex] = rows(snapshot, NOW);
  assert.deepEqual([claude.stale, model.staleAge(claude, NOW)], [true, "12m"]);
  assert.deepEqual([codex.stale, model.staleAge(codex, NOW)], [false, ""]);
  // Offline, every row is stale; one that never had a reading has no age. Ages
  // round down: a reading 90 seconds old is one minute old, not two.
  assert.equal(model.staleAge(rows(snapshot, NOW, false)[1], NOW + 90000), "1m");
  assert.equal(model.staleAge(rows(null, NOW, false)[0], NOW), "");
});

test("snapshot loader bounds the request and rejects unusable responses", async () => {
  const calls = [];
  const respond = (ok, body) => async (url, options) => { calls.push([url, options]); return { ok, json: async () => body }; };
  assert.deepEqual(await model.loadSnapshot(respond(true, { schemaVersion: 1, status: "ok" })), { schemaVersion: 1, status: "ok" });
  assert.equal(calls[0][0], "/usage.json");
  assert.equal(calls[0][1].cache, "no-store");
  assert.ok(calls[0][1].signal instanceof AbortSignal);
  await assert.rejects(model.loadSnapshot(respond(false, {})), /Bridge unavailable/);
  await assert.rejects(model.loadSnapshot(respond(true, { schemaVersion: 2 })), /Unsupported snapshot/);
  await assert.rejects(model.loadSnapshot(respond(true, null)), /Unsupported snapshot/);
});

test("a long window on pace to run out well before its reset warns once, early", () => {
  // 55% used with 40% of the week gone: empty with more than a day of it left.
  const fast = rows({ claude: provider({ weekly: windowAt(55, 0.4) }) }, NOW);
  const [early] = model.alertsDue(fast, {}, NOW);
  assert.deepEqual([early.id, early.level, early.title], ["claude.weekly", "warning", "Claude 7D may run out early"]);
  assert.equal(early.text, "At this pace it runs out in 2d 6h, 1d 21h before it resets.");
  const seen = Object.fromEntries(early.keys.map(key => [key, NOW]));
  assert.deepEqual(model.alertsDue(fast, seen, NOW), []);
  assert.deepEqual(Object.keys(model.pruneSeen(seen, NOW)), early.keys);

  // Not for a 5-hour window, light usage, or a pace that only just misses the reset.
  for (const windows of [{ fiveHour: windowAt(60, 0.3, 18000) }, { weekly: windowAt(30, 0.1) }, { weekly: windowAt(60, 0.57) }]) {
    assert.deepEqual(model.alertsDue(rows({ claude: provider(windows) }, NOW), {}, NOW), []);
  }
  // From 90% the threshold alert speaks instead, even after the early warning.
  const [near] = model.alertsDue(rows({ claude: provider({ weekly: windowAt(91, 0.4) }) }, NOW), seen, NOW);
  assert.equal(near.title, "Claude 7D at 91%");
});

test("a window announces its reset once, after its limit alert was shown", () => {
  const blocked = { claude: provider({ fiveHour: windowAt(100, 0.9, 18000), weekly: windowAt(100, 0.99) }) };
  let seen = {};
  for (const alert of model.alertsDue(rows(blocked, NOW), seen, NOW)) for (const key of alert.keys) seen[key] = NOW;
  // The windows are still the blocked ones: nothing more to say.
  assert.deepEqual(model.alertsDue(rows(blocked, NOW + 60000), seen, NOW + 60000), []);

  // Two hours on, the week has started over, and Claude no longer reports a 5-hour window.
  const later = NOW + 2 * 3600000;
  const renewed = { claude: provider({ weekly: { usedPercent: 2, resetsAt: later / 1000 + WEEK - 1800 } }, later) };
  const back = model.alertsDue(rows(renewed, later), seen, later);
  assert.deepEqual(back.map(alert => [alert.title, alert.level, alert.text]), [
    ["Claude 5H has reset", "info", "The limit is available again."],
    ["Claude 7D has reset", "info", "2% used in the new window."],
  ]);
  assert.deepEqual(model.mergeAlerts(back), { title: "2 usage limits have reset", text: "Claude 5H has reset · Claude 7D has reset", level: "info" });
  assert.deepEqual(model.mergeAlerts(back.slice(1)), { title: "Claude 7D has reset", text: "2% used in the new window.", level: "info" });
  for (const alert of back) for (const key of alert.keys) seen[key] = later;
  assert.deepEqual(model.alertsDue(rows(renewed, later), seen, later), []);

  // A missing window is not a reset until its reset time has safely passed, and
  // not while the provider's other limit is still reached.
  const limitOnly = Object.fromEntries(Object.entries(seen).filter(([key]) => /:\d{2,}$/.test(key)));
  const soon = NOW + 80 * 60000;
  const sameWeek = (usedPercent, at) => rows({ claude: provider({ weekly: { usedPercent, resetsAt: NOW / 1000 + 0.01 * WEEK } }, at) }, at);
  assert.deepEqual(model.alertsDue(sameWeek(60, soon), limitOnly, soon), []);
  const afterMargin = NOW + 100 * 60000;
  assert.deepEqual(model.alertsDue(sameWeek(100, afterMargin), limitOnly, afterMargin), []);
  assert.deepEqual(model.alertsDue(sameWeek(60, afterMargin), limitOnly, afterMargin).map(alert => alert.title), ["Claude 5H has reset"]);
  // A reading that lost its reset time cannot show that the window ended.
  const weeklyLimit = Object.fromEntries(Object.entries(limitOnly).filter(([key]) => key.startsWith("claude.weekly@")));
  const undated = rows({ claude: provider({ weekly: { usedPercent: 3 } }, later) }, later);
  assert.equal(Object.keys(weeklyLimit).length, 2);
  assert.deepEqual(model.alertsDue(undated, weeklyLimit, later), []);
  // A stale provider proves nothing, and a reset from hours ago is no longer news.
  assert.deepEqual(model.alertsDue(rows(renewed, later, false), limitOnly, later), []);
  const morning = NOW + 9 * 3600000;
  const overnight = { claude: provider({ weekly: { usedPercent: 4, resetsAt: later / 1000 + WEEK - 1800 } }, morning) };
  assert.deepEqual(model.alertsDue(rows(overnight, morning), limitOnly, morning), []);
  // Mixed with a warning, the merged notification warns.
  assert.equal(model.mergeAlerts([back[0], { title: "Codex 7D at 92%", text: "", level: "warning" }]).level, "warning");
});

test("alert mode is on, quiet, or off", () => {
  const store = new Map();
  const storage = { getItem: key => store.get(key) ?? null, setItem: (key, value) => store.set(key, value) };
  for (const [written, read] of [[true, true], ["quiet", "quiet"], [false, false], ["loud", true], [undefined, true]]) {
    assert.equal(model.writePrefs(storage, { pinned: null, remaining: false, alerts: written }), true);
    assert.equal(model.readPrefs(storage).alerts, read);
  }
});

test("a waiting card keeps the layout it last showed", () => {
  const waiting = rows(null, NOW);
  assert.deepEqual(model.columns(waiting, ["weekly"]), ["weekly"]);
  assert.deepEqual(model.columns(waiting, ["weekly", "fiveHour"]), ["fiveHour", "weekly"]);
  // Anything unusable falls back to both columns, and real readings always win.
  for (const remembered of [undefined, null, [], ["daily"], "weekly", { 0: "weekly" }]) {
    assert.deepEqual(model.columns(waiting, remembered), ["fiveHour", "weekly"]);
  }
  const both = rows({ codex: provider({ fiveHour: windowAt(40, 0.5, 18000), weekly: windowAt(30, 0.2) }) }, NOW);
  assert.deepEqual(model.columns(both, ["weekly"]), ["fiveHour", "weekly"]);
});

test("a reset time that wobbles across a half hour does not repeat an alert", () => {
  // The reset sits on a half hour, where one second either way rounds to another hour.
  const halfHour = NOW / 1000 + 4 * 86400 + 1800;
  const at = (usedPercent, wobble) => rows({ claude: provider({ weekly: { usedPercent, resetsAt: halfHour + wobble } }) }, NOW);
  const seen = {};
  const shown = [];
  for (const [usedPercent, wobble] of [[60, -1], [60, 1], [92, -1], [92, 1], [100, -1], [100, 1], [100, -1]]) {
    for (const alert of model.alertsDue(at(usedPercent, wobble), seen, NOW)) {
      shown.push(alert.title);
      for (const key of alert.keys) seen[key] = NOW;
    }
  }
  assert.deepEqual(shown, ["Claude 7D may run out early", "Claude 7D at 92%", "Claude 7D limit reached"]);

  // The reset is announced once, although the limit was recorded under two hours,
  // and the same window wobbling below the limit is not mistaken for a new one.
  assert.deepEqual(model.alertsDue(at(40, 1), seen, NOW), []);
  const later = NOW + 4 * 86400000 + 2400000;
  const renewed = rows({ claude: provider({ weekly: { usedPercent: 1, resetsAt: halfHour + WEEK } }, later) }, later);
  const back = model.alertsDue(renewed, seen, later);
  assert.deepEqual(back.map(alert => alert.title), ["Claude 7D has reset"]);
  for (const key of back[0].keys) seen[key] = later;
  assert.deepEqual(model.alertsDue(renewed, seen, later), []);
});

test("one reset announcement covers every blocked window that has ended", () => {
  // Two 5-hour windows reached their limit and neither reset was announced
  // (the monitor was not running); the second has now reset.
  const hour = NOW / 3600000;
  const seen = { [`codex.fiveHour@${hour - 6}:100`]: NOW - 8 * 3600000, [`codex.fiveHour@${hour - 1}:100`]: NOW - 3 * 3600000 };
  const fresh = rows({ codex: provider({ fiveHour: { usedPercent: 5, resetsAt: NOW / 1000 + 4 * 3600 }, weekly: windowAt(30, 0.4) }) }, NOW);
  const [back, ...more] = model.alertsDue(fresh, seen, NOW);
  assert.deepEqual([back.title, more.length], ["Codex 5H has reset", 0]);
  assert.deepEqual(back.keys, [`codex.fiveHour@${hour - 6}:0`, `codex.fiveHour@${hour - 1}:0`]);
  for (const key of back.keys) seen[key] = NOW;
  assert.deepEqual(model.alertsDue(fresh, seen, NOW + 1000), []);
});

test("nothing counts as stored without storage", () => {
  assert.equal(model.writeJson(null, model.ALERTS_KEY, {}), false);
  assert.equal(model.writeJson(undefined, model.ALERTS_KEY, {}), false);
});

test("the panel records alerts before raising them, and the card glows the rows that are new", () => {
  const store = new Map();
  const storage = { getItem: key => store.get(key) ?? null, setItem: (key, value) => store.set(key, value) };
  const busy = rows({ claude: provider({ weekly: windowAt(55, 0.4) }), codex: provider({ weekly: windowAt(95, 0.5) }) }, NOW);
  const due = model.takeAlerts(busy, storage, NOW);
  assert.deepEqual(due.map(alert => alert.title), ["Claude 7D may run out early", "Codex 7D at 95%"]);
  // Recorded before anything is shown, so the next pass raises nothing.
  const recorded = store.get(model.ALERTS_KEY);
  assert.deepEqual(model.takeAlerts(busy, storage, NOW + 10000), []);
  assert.equal(store.get(model.ALERTS_KEY), recorded);
  // Without storage nothing is due, so nothing could repeat on every pass.
  assert.deepEqual(model.takeAlerts(busy, null, NOW), []);

  // The card compares the record before and after the storage event.
  assert.deepEqual(model.alertedRows(null, recorded), ["claude", "codex"]);
  assert.deepEqual(model.alertedRows(recorded, recorded), []);
  const more = JSON.stringify({ ...JSON.parse(recorded), "fable.weekly@1:90": NOW });
  assert.deepEqual(model.alertedRows(recorded, more), ["fable"]);
  // Pruning, clearing, or a damaged record makes nothing glow.
  assert.deepEqual(model.alertedRows(recorded, "{}"), []);
  assert.deepEqual(model.alertedRows(recorded, null), []);
  assert.deepEqual(model.alertedRows("not json", "[1]"), []);
});

// Codex credits: a balance, which is all the provider reports.
const DEC_13 = new Date(2026, 11, 13).getTime();
function withCredits(credits, status = "ok") {
  const codex = { status, fetchedAt: new Date(DEC_13).toISOString(), weekly: { usedPercent: 20, resetsAt: DEC_13 / 1000 + 5 * 86400 } };
  return { codex: credits === undefined ? codex : { ...codex, credits } };
}

test("a credit balance is one line under the limits, named for whose credits they are", () => {
  const list = rows(withCredits({ balance: 66279.14 }), DEC_13);
  assert.deepEqual(model.notes(list), ["Codex credits: 66,279 left"]);
  // A line and no more: not a row, so nothing to pin and nothing the tray could choose.
  assert.deepEqual(list.map(row => row.key), ["claude", "codex"]);
  assert.deepEqual(model.metrics(list).map(m => m.id), ["codex.weekly"]);
  assert.deepEqual(model.alertsDue(list, {}, DEC_13), []);
});

test("without credits there is no line", () => {
  for (const credits of [undefined, null, {}, { balance: 0 }, { balance: 0.3 }, { balance: -5 }, { balance: "66279" }]) {
    assert.deepEqual(model.notes(rows(withCredits(credits), DEC_13)), []);
  }
  assert.deepEqual(model.notes(rows(null, DEC_13)), []);
});

// Claude credits: money, with the date the first of it expires.
function withClaudeCredits(credits) {
  return { claude: { ...withCredits().codex, credits }, ...withCredits({ balance: 66279.14 }) };
}
const DEC_27_2027 = new Date(2027, 11, 27).getTime() / 1000;

test("Claude credits are a line of their own, in money and with the next expiry", () => {
  const list = rows(withClaudeCredits({ balance: 1250.5, currency: "USD", expiresAt: DEC_27_2027 }), DEC_13);
  assert.deepEqual(model.notes(list), [
    "Claude credits: $1,250.50 left, next expiry Dec 27, 2027",
    "Codex credits: 66,279 left",
  ]);
  assert.deepEqual(model.metrics(list).map(m => m.id), ["claude.weekly", "codex.weekly"]);
  assert.deepEqual(model.alertsDue(list, {}, DEC_13), []);
});

test("Claude credits show to the cent, and not at all when there are none", () => {
  const line = credits => model.notes(rows(withClaudeCredits(credits), DEC_13)).filter(note => note.startsWith("Claude"));
  assert.deepEqual(line({ balance: 0.4, currency: "USD" }), ["Claude credits: $0.40 left"]);
  for (const credits of [undefined, null, {}, { balance: 0, currency: "USD" }, { balance: 0.004, currency: "USD" }, { balance: "25", currency: "USD" }]) {
    assert.deepEqual(line(credits), []);
  }
  // Without a currency the number says nothing: it is not shown as if it were a count.
  assert.deepEqual(line({ balance: 25 }), []);
  assert.deepEqual(line({ balance: 25, currency: "dollars" }), []);
  // A date that has passed is not the next one.
  assert.deepEqual(line({ balance: 25, currency: "USD", expiresAt: DEC_13 / 1000 - 60 }), ["Claude credits: $25.00 left"]);
});

test("the last credit balance read stays while Codex is out of date", () => {
  const list = rows(withCredits({ balance: 1200 }, "error"), DEC_13);
  assert.equal(list[1].stale, true);
  assert.deepEqual(model.notes(list), ["Codex credits: 1,200 left"]);
});

test("a pin is a limit: the id of anything else is dropped", () => {
  const store = new Map();
  const storage = { getItem: key => store.get(key) ?? null, setItem: (key, value) => store.set(key, value) };
  store.set(model.PREFS_KEY, JSON.stringify({ pinned: "codexCredits.20261228", pinnedAlso: "codex.weekly" }));
  assert.deepEqual([model.readPrefs(storage).pinned, model.readPrefs(storage).pinnedAlso], ["codex.weekly", []]);
});
