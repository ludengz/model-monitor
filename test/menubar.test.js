const test = require("node:test");
const assert = require("node:assert/strict");
const path = require("node:path");
const { spawn } = require("node:child_process");
const model = require("../monitor/model");
const menubar = require("../macos/menubar");

const HOUR = 3600;
const DAY = 86400;
const NOW = Date.UTC(2026, 11, 10, 8, 0, 0);

function usageWindow(usedPercent, elapsed, spanSeconds) {
  return { usedPercent, resetsAt: Math.round(NOW / 1000 + (1 - elapsed) * spanSeconds), windowDurationMins: spanSeconds / 60 };
}
function provider(windows, ageMs = 0, status = "ok") {
  return { status, fetchedAt: new Date(NOW - ageMs).toISOString(), ...windows };
}
function snapshotText(providers) {
  return JSON.stringify({ schemaVersion: 1, status: "ok", ...providers });
}
// The host's key-value store: two functions, as the Swift side passes them.
function hostStore(writable = true) {
  const data = new Map();
  const storage = menubar.storageFrom(key => data.get(key), (key, value) => (writable ? (data.set(key, value), true) : false));
  return { data, storage };
}

const WEEKLY = snapshotText({
  claude: provider({
    weekly: usageWindow(40, 0.7, 7 * DAY),
    fable: { fetchedAt: new Date(NOW).toISOString(), weekly: usageWindow(53, 0.7, 7 * DAY) },
  }),
  codex: provider({ fiveHour: usageWindow(12, 0.5, 5 * HOUR), weekly: usageWindow(30, 0.2, 7 * DAY) }),
});

test("the menu bar shows what the tray model chose, with its pace mark", () => {
  const { storage } = hostStore();
  const view = menubar.view(WEEKLY, true, storage, NOW);
  const expected = model.trayState(model.rows(JSON.parse(WEEKLY), NOW, true), { pinned: null, remaining: true }, NOW);

  assert.equal(view.state, "live");
  // One number unless limits are pinned.
  assert.equal(view.status.meters.length, 1);
  const [meter] = view.status.meters;
  assert.deepEqual([meter.text, meter.fraction, meter.tone], [expected.text, expected.fraction, expected.tone]);
  // Codex weekly is ahead of its pace (30% used a fifth of the way in), so it is the one at risk.
  assert.equal(meter.text, "70");
  assert.equal(meter.tone, "warn");
  assert.ok(Math.abs(meter.pace - 0.8) < 0.001);
  assert.equal(view.status.spoken, "Codex 7D 70% left, 10% less than an even pace");
  assert.deepEqual(view.pinned, []);
  assert.deepEqual(view.groups.map(group => [group.name, group.items.map(item => item.id)]), [
    ["Claude", ["claude.weekly"]],
    ["Fable", ["fable.weekly"]],
    ["Codex", ["codex.fiveHour", "codex.weekly"]],
  ]);
  const shown = view.groups.flatMap(group => group.items).filter(item => item.shown);
  assert.deepEqual(shown.map(item => [item.id, item.pinned]), [["codex.weekly", false]]);
});

// What the status item shows, one [number, tone] per meter, left to right. The numbers
// are what is left, until a test chooses otherwise.
function meters(view) {
  return view.status.meters.map(meter => [meter.text, meter.tone]);
}
// Each limit the menu lists as [id, shown in the menu bar, pinned].
function marks(view) {
  return view.groups.flatMap(group => group.items).map(item => [item.id, item.shown, item.pinned]);
}

test("clicking a limit pins it, and clicking it again returns to the limit most at risk", () => {
  const { storage, data } = hostStore();
  assert.equal(menubar.togglePin(storage, "claude.weekly"), true);
  let view = menubar.view(WEEKLY, true, storage, NOW);
  assert.deepEqual(view.pinned, ["claude.weekly"]);
  assert.deepEqual(meters(view), [["60", "calm"]]);
  assert.deepEqual(view.groups[0].items.map(item => [item.shown, item.pinned]), [[true, true]]);
  // The stored shape is the one the Windows panel writes, so the model reads it unchanged.
  assert.deepEqual(JSON.parse(data.get(model.PREFS_KEY)), { pinned: "claude.weekly", pinnedAlso: [], remaining: true, alerts: true, island: true, style: "compact" });

  menubar.togglePin(storage, "claude.weekly");
  view = menubar.view(WEEKLY, true, storage, NOW);
  assert.deepEqual(view.pinned, []);
  assert.deepEqual(meters(view), [["70", "warn"]]);
});

test("pinned limits show side by side, in the order the menu lists them", () => {
  const { storage, data } = hostStore();
  menubar.togglePin(storage, "codex.weekly");
  menubar.togglePin(storage, "claude.weekly");
  const view = menubar.view(WEEKLY, true, storage, NOW);

  // Codex was pinned first, but the menu lists Claude first: the menu bar reads left
  // to right as the menu reads top to bottom, whatever the order of the clicks.
  assert.deepEqual(meters(view), [["60", "calm"], ["70", "warn"]]);
  // Two levels cannot be told apart by themselves, so each has its letter.
  assert.deepEqual(view.status.meters.map(meter => meter.caption), ["C", "X"]);
  // A tile is filled with what is left, and the pace is where an even one would have left
  // the level: 70% of Codex is left, and 80% of its window.
  assert.ok(Math.abs(view.status.meters[0].pace - 0.3) < 0.001);
  assert.ok(Math.abs(view.status.meters[1].pace - 0.8) < 0.001);
  assert.ok(Math.abs(view.status.meters[1].fraction - 0.7) < 0.001);
  assert.deepEqual(view.pinned, ["codex.weekly", "claude.weekly"]);
  assert.deepEqual(marks(view), [
    ["claude.weekly", true, true],
    ["fable.weekly", false, false],
    ["codex.fiveHour", false, false],
    ["codex.weekly", true, true],
  ]);
  assert.equal(view.status.spoken, "Claude 7D 60% left, 30% more than an even pace; Codex 7D 70% left, 10% less than an even pace");
  assert.deepEqual(JSON.parse(data.get(model.PREFS_KEY)), { pinned: "codex.weekly", pinnedAlso: ["claude.weekly"], remaining: true, alerts: true, island: true, style: "compact" });
});

test("one choice decides whether the menu bar and the menu count what is left or used", () => {
  const { storage } = hostStore();
  const read = () => {
    const view = menubar.view(WEEKLY, true, storage, NOW);
    const row = view.groups.flatMap(group => group.items).find(item => item.id === "codex.weekly");
    const [meter] = view.status.meters;
    return {
      remaining: view.remaining,
      meter: [meter.text, meter.fraction, Number(meter.pace.toFixed(3)), meter.remaining],
      row: [row.value, Number(row.fraction.toFixed(3)), Number(row.pace.toFixed(3))],
      spoken: view.status.spoken,
    };
  };
  const left = {
    remaining: true, meter: ["70", 0.7, 0.8, true], row: ["70%", 0.7, 0.8],
    spoken: "Codex 7D 70% left, 10% less than an even pace",
  };
  const used = {
    remaining: false, meter: ["30", 0.3, 0.2, false], row: ["30%", 0.3, 0.2],
    spoken: "Codex 7D 30% used, 10% more than an even pace",
  };
  // The number Automatic shows and the tile of a pinned limit alike.
  assert.deepEqual(read(), left);
  menubar.togglePin(storage, "codex.weekly");
  assert.deepEqual(read(), left);
  menubar.setRemaining(storage, false);
  assert.deepEqual(read(), used);
  menubar.togglePin(storage, "codex.weekly");
  assert.deepEqual(read(), used);
  menubar.setRemaining(storage, true);
  assert.deepEqual(read(), left);
});

test("a pinned limit keeps its state when its reading is out of date", () => {
  // The tile is drawn as it was and faded, so the host needs both.
  const { storage } = hostStore();
  menubar.togglePin(storage, "codex.weekly");
  menubar.togglePin(storage, "claude.weekly");
  const states = connected => menubar.view(WEEKLY, connected, storage, NOW).status.meters.map(meter => [meter.tone, meter.stale]);
  assert.deepEqual(states(true), [["calm", false], ["warn", false]]);
  assert.deepEqual(states(false), [["calm", true], ["warn", true]]);
});

test("a pinned limit has the letter that tells it from the others", () => {
  const letters = (...ids) => {
    const { storage } = hostStore();
    for (const id of ids) menubar.togglePin(storage, id);
    return menubar.view(WEEKLY, true, storage, NOW).status.meters.map(meter => meter.caption);
  };
  // The limit the menu bar chose by itself is a bare number: the menu marks which.
  assert.deepEqual(letters(), [""]);
  // Different providers: a letter each, whatever the periods.
  assert.deepEqual(letters("claude.weekly", "fable.weekly"), ["C", "F"]);
  assert.deepEqual(letters("codex.fiveHour", "claude.weekly"), ["C", "X"]);
  assert.deepEqual(letters("codex.weekly", "claude.weekly", "fable.weekly"), ["C", "F", "X"]);
  // A provider keeps its letter when it is alone: a C is never Codex.
  assert.deepEqual(letters("claude.weekly"), ["C"]);
  assert.deepEqual(letters("fable.weekly"), ["F"]);
  assert.deepEqual(letters("codex.fiveHour"), ["X"]);
  // Two limits of one provider differ in their periods.
  assert.deepEqual(letters("codex.weekly", "codex.fiveHour"), ["5", "7"]);
  // Beside a third of another provider a bare period would seem to belong to that one.
  assert.deepEqual(letters("codex.weekly", "codex.fiveHour", "claude.weekly"), ["C", "X5", "X7"]);
});

test("in the full style a pinned limit has its name", () => {
  const { storage } = hostStore();
  const names = (...ids) => {
    menubar.unpinAll(storage);
    for (const id of ids) menubar.togglePin(storage, id);
    return menubar.view(WEEKLY, true, storage, NOW).status.meters.map(meter => meter.caption);
  };
  assert.equal(menubar.view(WEEKLY, true, storage, NOW).status.style, "compact");
  assert.equal(menubar.setStyle(storage, "full"), true);
  assert.equal(menubar.view(WEEKLY, true, storage, NOW).status.style, "full");
  // Told apart as the letters are. The limit the menu bar chose by itself has no name in
  // either style.
  assert.deepEqual(names(), [""]);
  assert.deepEqual(names("claude.weekly", "fable.weekly", "codex.weekly"), ["Claude", "Fable", "Codex"]);
  assert.deepEqual(names("codex.weekly", "codex.fiveHour"), ["5H", "7D"]);
  assert.deepEqual(names("codex.weekly", "codex.fiveHour", "claude.weekly"), ["Claude", "Codex 5H", "Codex 7D"]);
  // Changing it keeps the pins, and another setting keeps it.
  menubar.setRemaining(storage, false);
  assert.equal(menubar.view(WEEKLY, true, storage, NOW).status.style, "full");
  menubar.setStyle(storage, "compact");
  assert.deepEqual(menubar.view(WEEKLY, true, storage, NOW).status.meters.map(meter => meter.caption), ["C", "X5", "X7"]);
  // Anything else is the style it starts with.
  menubar.setStyle(storage, "wide");
  assert.equal(menubar.view(WEEKLY, true, storage, NOW).status.style, "compact");
});

test("the Dynamic Island has the name in either style", () => {
  for (const style of ["compact", "full"]) {
    const name = (...ids) => {
      const { storage } = hostStore();
      menubar.setStyle(storage, style);
      for (const id of ids) menubar.togglePin(storage, id);
      return menubar.view(WEEKLY, true, storage, NOW).sample.name;
    };
    assert.equal(name(), "Codex");
    assert.equal(name("claude.weekly", "codex.weekly"), "Claude");
    assert.equal(name("codex.weekly", "codex.fiveHour"), "5H");
    assert.equal(name("codex.weekly"), "Codex");
  }
});

test("the menu bar holds three pins: a fourth replaces the one pinned longest ago", () => {
  const { storage } = hostStore();
  for (const id of ["codex.weekly", "claude.weekly", "fable.weekly"]) menubar.togglePin(storage, id);
  let view = menubar.view(WEEKLY, true, storage, NOW);
  assert.deepEqual(view.pinned, ["codex.weekly", "claude.weekly", "fable.weekly"]);
  assert.deepEqual(meters(view), [["60", "calm"], ["47", "calm"], ["70", "warn"]]);
  menubar.togglePin(storage, "codex.fiveHour");
  view = menubar.view(WEEKLY, true, storage, NOW);
  assert.deepEqual(view.pinned, ["claude.weekly", "fable.weekly", "codex.fiveHour"]);
  assert.deepEqual(meters(view), [["60", "calm"], ["47", "calm"], ["88", "calm"]]);

  // Clicking a pinned limit unpins it and leaves the others.
  menubar.togglePin(storage, "claude.weekly");
  view = menubar.view(WEEKLY, true, storage, NOW);
  assert.deepEqual(view.pinned, ["fable.weekly", "codex.fiveHour"]);
  assert.deepEqual(meters(view), [["47", "calm"], ["88", "calm"]]);
  // Automatic clears them all.
  assert.equal(menubar.unpinAll(storage), true);
  view = menubar.view(WEEKLY, true, storage, NOW);
  assert.deepEqual(view.pinned, []);
  assert.deepEqual(meters(view), [["70", "warn"]]);
  assert.deepEqual(marks(view).filter(([, shown]) => shown), [["codex.weekly", true, false]]);
});

test("a pinned limit that is no longer reported holds no place", () => {
  const { storage } = hostStore();
  // Pinned while Codex reported a 5-hour window, which this snapshot lacks.
  model.writePrefs(storage, { remaining: true, pinned: "claude.weekly", pinnedAlso: ["codex.fiveHour"] });
  const weeklyOnly = snapshotText({
    claude: provider({
      weekly: usageWindow(40, 0.7, 7 * DAY),
      fable: { fetchedAt: new Date(NOW).toISOString(), weekly: usageWindow(53, 0.7, 7 * DAY) },
    }),
    codex: provider({ weekly: usageWindow(30, 0.2, 7 * DAY) }),
  });
  let view = menubar.view(weeklyOnly, true, storage, NOW);
  assert.deepEqual(view.pinned, ["claude.weekly"]);
  assert.deepEqual(meters(view), [["60", "calm"]]);
  // The choice is kept for when the limit is reported again.
  assert.deepEqual(menubar.view(WEEKLY, true, storage, NOW).pinned, ["claude.weekly", "codex.fiveHour"]);

  // The host passes the pins it shows. Counted from those, new pins join the one on
  // screen; counted from the stored ones, the second would have pushed that one out.
  menubar.togglePin(storage, "fable.weekly", view.pinned);
  view = menubar.view(weeklyOnly, true, storage, NOW);
  menubar.togglePin(storage, "codex.weekly", view.pinned);
  view = menubar.view(weeklyOnly, true, storage, NOW);
  assert.deepEqual(view.pinned, ["claude.weekly", "fable.weekly", "codex.weekly"]);
  assert.deepEqual(meters(view), [["60", "calm"], ["47", "calm"], ["70", "warn"]]);

  // With neither pin reported the menu bar is back to the limit most at risk.
  model.writePrefs(storage, { remaining: true, pinned: "kimi.weekly", pinnedAlso: ["codex.fiveHour"] });
  view = menubar.view(weeklyOnly, true, storage, NOW);
  assert.deepEqual(view.pinned, []);
  assert.deepEqual(meters(view), [["70", "warn"]]);
});

test("until one is chosen, the number, the bar and the pace mark all count down", () => {
  const { storage } = hostStore();
  menubar.togglePin(storage, "claude.weekly");
  const view = menubar.view(WEEKLY, true, storage, NOW);
  const item = view.groups[0].items[0];

  assert.equal(view.remaining, true);
  const [meter] = view.status.meters;
  assert.equal(meter.text, "60");
  assert.ok(Math.abs(meter.fraction - 0.6) < 0.001);
  assert.ok(Math.abs(meter.pace - 0.3) < 0.001);
  assert.equal(item.value, "60%");
  assert.ok(Math.abs(item.fraction - 0.6) < 0.001);
  assert.ok(Math.abs(item.pace - 0.3) < 0.001);
  assert.match(item.spoken, /^Claude weekly, 60 percent left, resets in /);
});

test("the reading says how far it is from an even pace", () => {
  const spoken = (used, elapsed, remaining = true) => {
    const { storage } = hostStore();
    menubar.setRemaining(storage, remaining);
    const text = snapshotText({ claude: provider({ weekly: usageWindow(used, elapsed, 7 * DAY) }) });
    return menubar.view(text, true, storage, NOW).status.spoken;
  };
  // The two limits of the design.
  assert.equal(spoken(74, 0.6), "Claude 7D 26% left, 14% less than an even pace");
  assert.equal(spoken(40, 0.6), "Claude 7D 60% left, 20% more than an even pace");
  // Counted the other way the same limits are the other side of it.
  assert.equal(spoken(74, 0.6, false), "Claude 7D 74% used, 14% more than an even pace");
  assert.equal(spoken(40, 0.6, false), "Claude 7D 40% used, 20% less than an even pace");
  assert.equal(spoken(60, 0.6), "Claude 7D 40% left, on an even pace");
  // Too early in the window there is no pace to compare with.
  assert.equal(spoken(3, 0.01), "Claude 7D 97% left");
});

test("a window too young to forecast has no pace mark", () => {
  const text = snapshotText({ codex: provider({ fiveHour: usageWindow(3, 0.01, 5 * HOUR) }) });
  const view = menubar.view(text, true, hostStore().storage, NOW);
  assert.equal(view.status.meters[0].pace, null);
  assert.equal(view.groups[0].items[0].pace, null);
  assert.equal(view.groups[0].items[0].forecast, "");
});

test("the view tells waiting, offline, empty and partial apart", () => {
  const { storage } = hostStore();
  const waiting = menubar.view(null, false, storage, NOW);
  assert.equal(waiting.state, "connecting");
  // Nothing to read yet: no meters, and the host draws its brand mark.
  assert.deepEqual(waiting.status.meters, []);
  assert.equal(waiting.status.spoken, "Waiting for usage data");
  assert.deepEqual(waiting.groups, []);

  // The bridge went away after a reading: the last values stay, marked stale.
  const offline = menubar.view(WEEKLY, false, storage, NOW);
  assert.equal(offline.state, "offline");
  assert.deepEqual(meters(offline), [["70", "warn"]]);
  assert.equal(offline.status.meters[0].stale, true);
  assert.ok(offline.groups.every(group => group.stale));

  assert.equal(menubar.view(snapshotText({}), true, storage, NOW).state, "empty");
  // Something else answered on the port: not a snapshot, so not a connection.
  assert.equal(menubar.view('{"error":"not found"}', true, storage, NOW).state, "connecting");
  assert.equal(menubar.view("<html>", true, storage, NOW).state, "connecting");
  assert.equal(menubar.accepts(WEEKLY), true);
  assert.equal(menubar.accepts('{"schemaVersion":2}'), false);

  const partial = snapshotText({
    claude: provider({ weekly: usageWindow(40, 0.7, 7 * DAY) }),
    codex: provider({ weekly: usageWindow(30, 0.5, 7 * DAY) }, 11 * 60000, "error"),
  });
  const view = menubar.view(partial, true, storage, NOW);
  assert.equal(view.state, "partial");
  assert.deepEqual(view.groups.map(group => [group.name, group.stale, group.staleAge]), [["Claude", false, ""], ["Codex", true, "11m"]]);
});

test("an alert is handed to the host once, and only while notifications are on", () => {
  const limit = snapshotText({ claude: provider({ weekly: usageWindow(93, 0.9, 7 * DAY) }) });
  const { storage } = hostStore();

  // Drawing never consumes an alert.
  menubar.view(limit, true, storage, NOW);
  const alert = menubar.dueAlert(limit, true, storage, NOW);
  assert.equal(alert.title, "Claude 7D at 93%");
  assert.equal(alert.level, "warning");
  assert.equal(menubar.dueAlert(limit, true, storage, NOW + 10000), null);
  assert.equal(menubar.dueAlertJson(limit, true, storage, NOW + 20000), "null");

  const off = hostStore();
  menubar.setNotify(off.storage, false);
  assert.equal(menubar.view(limit, true, off.storage, NOW).notify, false);
  assert.equal(menubar.dueAlert(limit, true, off.storage, NOW), null);
  // Turned back on, the alert that was never recorded is still due.
  menubar.setNotify(off.storage, true);
  assert.equal(menubar.dueAlert(limit, true, off.storage, NOW).title, "Claude 7D at 93%");

  assert.equal(menubar.dueAlert(limit, false, hostStore().storage, NOW), null);
});

test("an alert that cannot be recorded is not shown, so it cannot repeat", () => {
  const limit = snapshotText({ claude: provider({ weekly: usageWindow(100, 0.9, 7 * DAY) }) });
  assert.equal(menubar.dueAlert(limit, true, hostStore(false).storage, NOW), null);
});

test("the view survives the JSON boundary the host reads it through", () => {
  const { storage } = hostStore();
  const view = JSON.parse(menubar.viewJson(WEEKLY, true, storage, NOW));
  assert.deepEqual(view, JSON.parse(JSON.stringify(menubar.view(WEEKLY, true, storage, NOW))));
  // Nothing for a tooltip: the item in the menu bar has none.
  assert.deepEqual(Object.keys(view.status).sort(), ["meters", "spoken", "style"]);
  assert.deepEqual(Object.keys(view.status.meters[0]).sort(), ["caption", "fraction", "pace", "remaining", "stale", "text", "tone"]);
  for (const item of view.groups.flatMap(group => group.items)) {
    assert.deepEqual(Object.keys(item).sort(), [
      "clock", "forecast", "forecastTone", "fraction", "id", "pace", "period", "pinned", "reset", "shown", "spoken", "stale", "tone", "value",
    ]);
  }
});

// The Dynamic Island refill. A host takes the one that is due whenever it could show it,
// so leaving a reading out is what a locked screen or a Mac that is off does.
const MINUTE = 60;
// A window by the minutes until it resets, as of NOW; a negative number is a reset that
// has passed.
function resetting(usedPercent, minutes, spanSeconds = 5 * HOUR) {
  return { usedPercent, resetsAt: NOW / 1000 + minutes * MINUTE, windowDurationMins: spanSeconds / 60 };
}
const weekly = (usedPercent, days) => resetting(usedPercent, days * DAY / MINUTE, 7 * DAY);
// Takes each reading in turn, ten minutes apart and the last of them at NOW, and returns
// what the last one gave.
function refill(readings, storage = hostStore().storage) {
  let due = null;
  readings.forEach((providers, index) => {
    const ago = (readings.length - 1 - index) * 600000;
    const text = snapshotText(Object.fromEntries(Object.entries(providers).map(([key, data]) => [key, { ...data, fetchedAt: new Date(Date.parse(data.fetchedAt) - ago).toISOString() }])));
    due = menubar.takeRefill(text, true, storage, NOW - ago);
  });
  return due;
}

test("a limit that resets is filled up on the island, however much of it was used", () => {
  for (const used of [100, 90, 42, 5, 1]) {
    assert.deepEqual(refill([{ claude: provider({ weekly: weekly(used, -0.001) }) }, { claude: provider({ weekly: weekly(0, 6.999) }) }]), { name: "Claude", level: 1 }, `${used}% used`);
  }
  // Nothing was used: there is nothing to fill.
  assert.equal(refill([{ claude: provider({ weekly: weekly(0, -0.001) }) }, { claude: provider({ weekly: weekly(0, 6.999) }) }]), null);
  // The same window, read again, its reset time a second off or its use corrected down.
  assert.equal(refill([{ claude: provider({ weekly: weekly(42, 2) }) }, { claude: provider({ weekly: weekly(43, 2.00001) }) }]), null);
  assert.equal(refill([{ claude: provider({ weekly: weekly(42, 2) }) }, { claude: provider({ weekly: weekly(30, 2) }) }]), null);
  // The first reading ever has nothing before it.
  assert.equal(refill([{ claude: provider({ weekly: weekly(0, 6.999) }) }]), null);
});

test("a refill is shown once", () => {
  const { storage } = hostStore();
  const before = { claude: provider({ weekly: weekly(42, -0.001) }) };
  const after = { claude: provider({ weekly: weekly(0, 6.999) }) };
  assert.notEqual(refill([before, after], storage), null);
  assert.equal(refill([after], storage), null);
  // A provider that answers from a cache can go back to the old window and forward again.
  assert.equal(refill([before], storage), null);
  assert.equal(refill([after], storage), null);
});

test("a reset nobody could see is shown when somebody is back", () => {
  // Two days between the readings: asleep, locked, or the app was not running. What is
  // kept is in storage, so a new start of the app finds it.
  const { storage } = hostStore();
  menubar.takeRefill(snapshotText({ claude: { status: "ok", fetchedAt: new Date(NOW - 2 * DAY * 1000).toISOString(), weekly: weekly(42, -1) } }), true, storage, NOW - 2 * DAY * 1000);
  // The first answer after waking can still be the one from before, which is too old to count.
  const old = snapshotText({ claude: { status: "ok", fetchedAt: new Date(NOW - 2 * DAY * 1000).toISOString(), weekly: weekly(42, -1) } });
  assert.equal(menubar.takeRefill(old, true, storage, NOW), null);
  assert.equal(menubar.takeRefill(null, false, storage, NOW), null);
  // By now some of the new window is used, and it fills to what the menu bar shows.
  const now = { claude: provider({ weekly: weekly(30, 6) }) };
  assert.deepEqual(refill([now], storage), { name: "Claude", level: 0.7 });
  assert.equal(refill([now], storage), null);
  // More may be used by then than before it reset. It has reset all the same.
  assert.deepEqual(refill([{ claude: provider({ weekly: weekly(10, -1) }) }, { claude: provider({ weekly: weekly(60, 6) }) }]), { name: "Claude", level: 0.4 });
});

test("a limit that is as good as full is filled to the end", () => {
  // The reading that shows the reset often holds the first percent of the new window.
  const level = used => refill([{ claude: provider({ weekly: weekly(42, -0.01) }) }, { claude: provider({ weekly: weekly(used, 6.99) }) }]).level;
  assert.deepEqual([level(1), level(5), level(6)], [1, 1, 0.94]);
});

test("a limit can reset early, or stop being reported once it has reset", () => {
  // Reset by the provider ahead of time: the new window ends days later and less is used.
  assert.equal(refill([{ codex: provider({ weekly: weekly(37, 2) }) }, { codex: provider({ weekly: weekly(0, 7) }) }])?.name, "Codex");
  // A window that moved before its time without less being used has not reset.
  assert.equal(refill([{ codex: provider({ weekly: weekly(37, 2) }) }, { codex: provider({ weekly: weekly(37, 4) }) }]), null);
  // Back at nothing used, whatever the reset time says: the same as before, or none.
  const untimed = used => ({ codex: provider({ weekly: { usedPercent: used, resetsAt: null, windowDurationMins: 7 * DAY / MINUTE } }) });
  assert.equal(refill([{ codex: provider({ weekly: weekly(37, 2) }) }, { codex: provider({ weekly: weekly(0, 2) }) }])?.name, "Codex");
  assert.equal(refill([untimed(37), untimed(0)])?.name, "Codex");
  assert.equal(refill([untimed(37), untimed(12)]), null);
  // A percent or two that go are a correction.
  assert.equal(refill([untimed(2), untimed(0)]), null);
  // No window until it is used again, or one without a reset time.
  const other = { weekly: weekly(20, 3) };
  const used = minutes => ({ claude: provider({ ...other, fiveHour: resetting(50, minutes) }) });
  assert.deepEqual(refill([used(-1), { claude: provider(other) }]), { name: "Claude", level: 1 });
  assert.deepEqual(refill([used(-1), { claude: provider({ ...other, fiveHour: { usedPercent: 0, resetsAt: null, windowDurationMins: 300 } }) }]), { name: "Claude", level: 1 });
  // Missing before its time is a reading that lacks it, not a reset.
  assert.equal(refill([used(40), { claude: provider(other) }]), null);
  // It is no relief while another limit of the same provider is reached.
  assert.equal(refill([used(-1), { claude: provider({ weekly: weekly(100, 3) }) }]), null);
});

test("of several limits that reset together, the one that had least left is filled", () => {
  const { storage } = hostStore();
  const before = { claude: provider({ weekly: weekly(30, -0.001) }), codex: provider({ weekly: weekly(45, -0.001) }) };
  const after = { claude: provider({ weekly: weekly(0, 6.999) }), codex: provider({ weekly: weekly(0, 6.999) }) };
  assert.equal(refill([before, after], storage).name, "Codex");
  // The other was part of it.
  assert.equal(refill([after], storage), null);
  // So is one that is read a little later.
  const { storage: late } = hostStore();
  assert.equal(refill([before, { claude: before.claude, codex: after.codex }], late).name, "Codex");
  assert.equal(refill([after], late), null);
});

test("Fable resets with Claude as Claude, and by itself as Fable", () => {
  const claude = (used, days, fableUsed, fableDays) => ({
    claude: provider({ weekly: weekly(used, days), fable: { fetchedAt: new Date(NOW).toISOString(), weekly: weekly(fableUsed, fableDays) } }),
  });
  // Fable always has less left, because its use counts towards Claude's limit too.
  const before = claude(8, -0.001, 45, -0.001);
  const after = claude(0, 6.999, 0, 6.999);
  // Read together, Claude first, or Fable first, which comes from a request of its own.
  for (const between of [[], [claude(0, 6.999, 45, -0.001)], [claude(8, -0.001, 0, 6.999)]]) {
    const { storage } = hostStore();
    const names = [before, ...between, after, after].map(reading => refill([reading], storage)?.name ?? null);
    assert.deepEqual(names.filter(Boolean), ["Claude"], JSON.stringify(names));
  }
  // At a time of its own, or cleared by the provider while Claude goes on.
  assert.equal(refill([claude(8, 2, 45, -0.001), claude(8, 2, 0, 6.999)]).name, "Fable");
  assert.equal(refill([claude(8, 2, 45, 2), claude(8, 2, 0, 2)]).name, "Fable");
  // Claude has nothing to fill, so it does not stand in for Fable.
  assert.equal(refill([claude(0, -0.001, 3, -0.001), after]).name, "Fable");
});

test("the island names a limit as the menu bar does", () => {
  const { storage } = hostStore();
  const other = { weekly: weekly(20, 3) };
  const before = { claude: provider({ ...other, fiveHour: resetting(50, -1) }) };
  const after = { claude: provider({ ...other, fiveHour: resetting(0, 299) }) };
  const name = () => {
    storage.setItem("modelMonitor.refills", "");
    return refill([before, after], storage).name;
  };
  menubar.togglePin(storage, "claude.fiveHour");
  assert.equal(name(), "Claude");
  menubar.togglePin(storage, "claude.weekly");
  assert.equal(name(), "5H");
  // One that is not in the menu bar goes by its provider.
  menubar.togglePin(storage, "claude.fiveHour");
  assert.equal(name(), "Claude");
});

test("resets are shown on the island until that is switched off", () => {
  const { storage } = hostStore();
  const before = { claude: provider({ weekly: weekly(42, -0.001) }) };
  const after = { claude: provider({ weekly: weekly(0, 6.999) }) };
  assert.equal(menubar.view(WEEKLY, true, storage, NOW).island, true);
  menubar.setIsland(storage, false);
  assert.equal(menubar.view(WEEKLY, true, storage, NOW).island, false);
  assert.equal(refill([before, after], storage), null);
  // Switched on again, what reset meanwhile is not made up for.
  menubar.setIsland(storage, true);
  assert.equal(refill([after], storage), null);
  // It is a setting of its own, kept when another one changes.
  menubar.setIsland(storage, false);
  menubar.setNotify(storage, false);
  menubar.togglePin(storage, "codex.weekly");
  assert.equal(menubar.view(WEEKLY, true, storage, NOW).island, false);
});

test("a refill that cannot be recorded is not shown, so it cannot repeat", () => {
  const { data, storage } = hostStore();
  refill([{ claude: provider({ weekly: weekly(42, -0.001) }) }], storage);
  const after = snapshotText({ claude: provider({ weekly: weekly(0, 6.999) }) });
  const full = menubar.storageFrom(key => data.get(key), () => false);
  assert.equal(menubar.takeRefill(after, true, full, NOW), null);
  // Nor does a record that is not one stop the next.
  for (const odd of ["{", "7", '{"limits":{"claude.weekly":"x","__proto__":{"value":1}}}', '{"limits":[1]}']) {
    data.set("modelMonitor.refills", odd);
    assert.equal(menubar.takeRefill(after, true, storage, NOW), null);
  }
  assert.deepEqual(JSON.parse(data.get("modelMonitor.refills")).limits, { "claude.weekly": { value: 0, resetsAt: NOW + 6.999 * DAY * 1000 } });
});

test("the animation can be tried on the first limit in the menu bar, up to what it has left", () => {
  const { storage } = hostStore();
  const sample = () => menubar.view(WEEKLY, true, storage, NOW).sample;
  // Codex weekly is the limit at risk, 30% used.
  assert.deepEqual(sample(), { name: "Codex", level: 0.7 });
  menubar.togglePin(storage, "codex.fiveHour");
  menubar.togglePin(storage, "claude.weekly");
  assert.deepEqual(sample(), { name: "Claude", level: 0.6 });
  // A refill is what there is to use, whichever way the menu bar counts.
  menubar.setRemaining(storage, false);
  assert.equal(sample().level, 0.6);
  // To the percent, where a limit that has reset is rounded up to a full pill.
  assert.equal(menubar.view(snapshotText({ claude: provider({ weekly: weekly(3, 3) }) }), true, hostStore().storage, NOW).sample.level, 0.97);
  assert.equal(menubar.view(null, false, storage, NOW).sample, null);
});

// Codex credits: a balance, which is all the provider reports.
const DEC_13 = new Date(2026, 11, 13).getTime();
function creditsText(credits) {
  return snapshotText({
    codex: {
      status: "ok",
      fetchedAt: new Date(DEC_13).toISOString(),
      weekly: { usedPercent: 20, resetsAt: DEC_13 / 1000 + 5 * DAY, windowDurationMins: 7 * DAY / 60 },
      ...(credits ? { credits } : {}),
    },
  });
}

test("a credit balance is a note under the limits, not a row", () => {
  const view = menubar.view(creditsText({ balance: 66279.14 }), true, hostStore().storage, DEC_13);
  assert.deepEqual(view.notes, ["Codex credits: 66,279 left"]);
  assert.deepEqual(view.groups.map(group => [group.name, group.items.map(item => item.id)]), [["Codex", ["codex.weekly"]]]);
  assert.deepEqual(menubar.view(creditsText(null), true, hostStore().storage, DEC_13).notes, []);
  assert.deepEqual(Object.keys(JSON.parse(menubar.viewJson(creditsText({ balance: 5 }), true, hostStore().storage, DEC_13))).sort(), [
    "groups", "island", "notes", "notify", "pinned", "remaining", "sample", "state", "status",
  ]);
});

test(
  "the bridge stops when the app that owns its stdin goes away",
  { skip: process.platform === "win32" },
  async () => {
    const preload = path.join(__dirname, "..", "macos", "exit-with-parent.js");
    const script = "process.on('SIGTERM', () => { process.stdout.write('stopped'); process.exit(0); }); setInterval(() => {}, 1000); process.stdout.write('ready');";
    const child = spawn(process.execPath, ["--require", preload, "-e", script], { stdio: ["pipe", "pipe", "ignore"] });
    let output = "";
    child.stdout.on("data", chunk => {
      output += chunk;
      // Closing the pipe is all a vanished parent does.
      if (output === "ready") child.stdin.end();
    });
    const code = await new Promise(resolve => child.on("exit", resolve));
    assert.equal(code, 0);
    assert.equal(output, "readystopped");
  },
);

test(
  "a bridge that has finished is not kept alive by its stdin",
  { skip: process.platform === "win32" },
  async () => {
    const preload = path.join(__dirname, "..", "macos", "exit-with-parent.js");
    const child = spawn(process.execPath, ["--require", preload, "-e", "process.stdout.write('done')"], { stdio: ["pipe", "pipe", "ignore"] });
    let output = "";
    child.stdout.on("data", chunk => { output += chunk; });
    const code = await new Promise((resolve, reject) => {
      const timer = setTimeout(() => { child.kill("SIGKILL"); reject(new Error("still running with stdin open")); }, 5000);
      child.on("exit", status => { clearTimeout(timer); resolve(status); });
    });
    assert.equal(code, 0);
    assert.equal(output, "done");
  },
);
