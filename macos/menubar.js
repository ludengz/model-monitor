(function (root) {
  "use strict";
  // The macOS menu bar item as plain data. monitor/model.js decides everything
  // (which limit is shown, its tone, the forecasts, which alerts are due); this only
  // arranges those answers for a host that draws natively. The host runs both files
  // in JavaScriptCore, so the menu bar agrees with the Windows tray by construction.
  const inNode = typeof module !== "undefined" && module.exports;
  const model = inNode ? require("../monitor/model") : root.MonitorModel;
  const PERIOD_NAME = { "5H": "5-hour", "7D": "weekly" };
  // The status item has room for three limits side by side.
  const MAX_PINNED = 3;
  // A provider goes by its initial, and Codex by its last letter, because C is Claude's.
  // That holds whether or not Claude is shown beside it: a letter that changed with the
  // company it is in would be Claude's on some days and Codex's on others.
  const LETTER = { Claude: "C", Fable: "F", Codex: "X" };
  // Percent left from which a refill is drawn as a full pill.
  const NEARLY_FULL = 95;
  // Until the other is chosen everything here counts what is left, as the battery in the
  // same menu bar does. The Windows panel starts from what is used.
  const DEFAULTS = { remaining: true };
  function readPrefs(storage) {
    return model.readPrefs(storage, DEFAULTS);
  }

  // The bridge snapshot, or null for anything else that answered on the port.
  function parse(text) {
    try {
      const snapshot = JSON.parse(text);
      return snapshot?.schemaVersion === 1 ? snapshot : null;
    } catch {
      return null;
    }
  }

  // Where a level bar ends and where an even pace would put it, both in the terms
  // of the number beside it: in "left" mode the bar drains and the pace mark with it.
  function level(m, prefs) {
    const used = m.value / 100;
    const even = m.projected === null ? null : m.elapsed;
    return prefs.remaining
      ? { fraction: 1 - used, pace: even === null ? null : 1 - even }
      : { fraction: used, pace: even };
  }

  // How far a limit is from an even pace, in the terms of the number before it. A tile
  // says only whether it is ahead of it, in colour.
  function offPace(m, prefs) {
    if (m.projected === null) return "";
    const over = m.value - m.elapsed * 100;
    const gap = Math.round(Math.abs(over));
    if (!gap) return ", on an even pace";
    return `, ${gap}% ${over > 0 === prefs.remaining ? "less" : "more"} than an even pace`;
  }

  function item(m, shown, pinned, prefs, now, locale) {
    const forecast = model.shortForecast(m, now);
    const value = model.shownValue(m, prefs);
    return {
      id: m.id,
      period: m.period,
      value: `${value}%`,
      ...level(m, prefs),
      tone: m.tone,
      stale: m.stale,
      reset: m.reset,
      clock: model.resetClock(m, now, locale),
      forecast: forecast.text,
      forecastTone: forecast.tone,
      shown: shown.includes(m.id),
      pinned: pinned.includes(m.id),
      spoken: `${m.provider} ${PERIOD_NAME[m.period]}, ${value} percent ${prefs.remaining ? "left" : "used"}, ${m.reset}`,
    };
  }

  // What the menu bar shows: the pins that have a reading, oldest first, and each limit
  // shown with its tray state, left to right as the menu lists them top to bottom,
  // whichever was clicked first.
  function chosen(rows, prefs, now) {
    const list = model.metrics(rows);
    const order = list.map(m => m.id);
    const pinned = pins(prefs).filter(id => order.includes(id));
    // Each is described by the tray model as if it were the only pin; with none, the
    // model picks the limit most at risk.
    const states = (pinned.length ? pinned : [null])
      // The 127 characters are the Windows shell's, so here every provider is listed.
      .map(id => model.trayState(rows, { ...prefs, pinned: id }, now, Infinity))
      .sort((a, b) => order.indexOf(a.id) - order.indexOf(b.id));
    // Before the first reading the one state names no limit, and nothing is shown.
    const shown = states.map(state => ({ state, m: list.find(m => m.id === state.id) })).filter(({ m }) => m);
    return { list, pinned, shown };
  }

  // What tells a pinned limit from the others shown: its provider, its period, or both.
  function toldBy(m, shown) {
    const siblings = shown.filter(other => other.m.provider === m.provider).length;
    // Alone, two limits of one provider need only their periods. Beside another
    // provider's, "Claude 5H 7D" would give Codex's periods to Claude.
    return { provider: siblings < shown.length || siblings === 1, period: siblings > 1 };
  }
  // In the compact style a pinned limit has room for a letter: its provider's, or the
  // digit of its period. A limit told by both has the two of them ("X5").
  function tileLetter(m, shown) {
    const by = toldBy(m, shown);
    return `${by.provider ? LETTER[m.provider] || m.provider.charAt(0) : ""}${by.period ? m.period.charAt(0) : ""}`;
  }
  // In the full style it has the name itself ("Claude", "5H", "Codex 5H").
  function pillName(m, shown) {
    const by = toldBy(m, shown);
    return by.period ? (by.provider ? m.name : m.period) : m.provider;
  }
  // The Dynamic Island has room for the name in either style. A limit that is not pinned
  // goes by its provider.
  function islandName(m, { pinned, shown }) {
    return pinned.includes(m.id) ? pillName(m, shown) : m.provider;
  }

  // Everything the host draws. Reading it changes nothing.
  function view(snapshotText, connected, storage, now = Date.now(), locale) {
    const snapshot = typeof snapshotText === "string" ? parse(snapshotText) : null;
    const online = Boolean(connected && snapshot);
    const prefs = readPrefs(storage);
    const rows = model.rows(snapshot, now, online);
    const choice = chosen(rows, prefs, now);
    const { list, pinned, shown } = choice;
    const shownIds = shown.map(({ m }) => m.id);
    // The limit the menu bar chose by itself is a bare number, and the menu marks which
    // one it is.
    const caption = m => (!pinned.length ? "" : prefs.style === "full" ? pillName(m, shown) : tileLetter(m, shown));
    const first = shown[0]?.m;
    const groups = rows
      .map(row => ({
        key: row.key,
        name: row.label.charAt(0) + row.label.slice(1).toLowerCase(),
        stale: row.stale,
        staleAge: model.staleAge(row, now),
        items: list.filter(m => m.id.startsWith(`${row.key}.`)).map(m => item(m, shownIds, pinned, prefs, now, locale)),
      }))
      .filter(group => group.items.length);
    return {
      state: !online ? (snapshot ? "offline" : "connecting") : !list.length ? "empty" : list.some(m => m.stale) ? "partial" : "live",
      status: {
        // One meter per limit shown; none before the first reading. A reading that is
        // out of date keeps its tone: the host fades the picture it already had. Which way
        // the level counts is part of it, because red is always the part that is used.
        meters: shown.map(({ state, m }) => ({ caption: caption(m), text: state.text, fraction: state.fraction, pace: level(m, prefs).pace, tone: m.tone, stale: m.stale, remaining: prefs.remaining })),
        // How pinned limits are drawn: "compact" or "full".
        style: prefs.style,
        spoken: shown.map(({ m }) => `${m.name} ${model.percentText(m, prefs)}${prefs.remaining ? "" : " used"}${offPace(m, prefs)}`).join("; ") || "Waiting for usage data",
      },
      groups,
      // Lines under the limits that are not a choice: a provider's credit balance.
      notes: model.notes(rows),
      pinned,
      remaining: prefs.remaining,
      notify: prefs.alerts === true,
      // Whether a refill is shown on the Dynamic Island, and the one to try it with: the
      // first limit in the menu bar, up to what it has left.
      island: prefs.island,
      sample: first ? { name: islandName(first, choice), level: 1 - first.value / 100 } : null,
    };
  }

  // The limit to fill up on the Dynamic Island now, or null: one that has reset since the
  // last call. Like dueAlert this records what it returns, so the host calls it only
  // while it could show the answer; what resets meanwhile waits for the next call.
  function takeRefill(snapshotText, connected, storage, now = Date.now()) {
    const snapshot = typeof snapshotText === "string" ? parse(snapshotText) : null;
    if (!connected || !snapshot) return null;
    const prefs = readPrefs(storage);
    const rows = model.rows(snapshot, now, true);
    // Switched off the readings are still kept up with, so that switching it on does not
    // bring back a reset of long ago.
    const m = model.takeRefill(rows, storage, now);
    if (!m || !prefs.island) return null;
    // It fills to what the limit has left, as it does in the menu bar. One that is
    // as good as full is filled to the end: the reading that shows a reset often holds
    // the first percent of the new window.
    const left = 100 - m.value;
    return { name: islandName(m, chosen(rows, prefs, now)), level: left >= NEARLY_FULL ? 1 : left / 100 };
  }

  // The notification due now, or null. Unlike view this records what it returns, so
  // an alert is handed out once; the host calls it once per reading, not per redraw.
  // The card's "quiet" mode has no counterpart here: without a card it sends nothing.
  function dueAlert(snapshotText, connected, storage, now = Date.now()) {
    const snapshot = typeof snapshotText === "string" ? parse(snapshotText) : null;
    const prefs = readPrefs(storage);
    if (!connected || !snapshot || !prefs.alerts) return null;
    const due = model.takeAlerts(model.rows(snapshot, now, true), storage, now);
    return due.length && prefs.alerts === true ? model.mergeAlerts(due) : null;
  }

  function change(storage, patch) {
    return model.writePrefs(storage, { ...readPrefs(storage), ...patch });
  }
  function pins(prefs) {
    return [prefs.pinned, ...prefs.pinnedAlso].filter(Boolean);
  }
  // Clicking a limit pins it beside those already pinned; clicking a pinned limit
  // unpins it. The menu bar holds three, so a fourth replaces the one pinned longest ago.
  // shown is the pins the host has on screen (the view's pinned): counted from those,
  // a pin whose limit is no longer reported does not hold a place. Without it the
  // stored pins count.
  function togglePin(storage, id, shown) {
    const held = Array.isArray(shown) ? shown : pins(readPrefs(storage));
    const next = held.includes(id) ? held.filter(pin => pin !== id) : [...held, id].slice(-MAX_PINNED);
    return change(storage, { pinned: next[0] || null, pinnedAlso: next.slice(1) });
  }
  // Automatic: the menu bar returns to the limit most at risk.
  function unpinAll(storage) {
    return change(storage, { pinned: null, pinnedAlso: [] });
  }
  function setRemaining(storage, remaining) {
    return change(storage, { remaining: Boolean(remaining) });
  }
  function setNotify(storage, notify) {
    return change(storage, { alerts: Boolean(notify) });
  }
  function setIsland(storage, island) {
    return change(storage, { island: Boolean(island) });
  }
  function setStyle(storage, style) {
    return change(storage, { style });
  }

  // The host passes its key-value store as two functions. A write that fails must
  // throw, because takeAlerts only hands out alerts it managed to record.
  function storageFrom(read, write) {
    return {
      getItem(key) {
        const value = read(String(key));
        return typeof value === "string" ? value : null;
      },
      setItem(key, value) {
        if (write(String(key), String(value)) !== true) throw new Error("not stored");
      },
    };
  }

  // The host calls these with JSON strings in and out, which keeps the boundary to
  // one type.
  const api = {
    parse, view, dueAlert, togglePin, unpinAll, setRemaining, setNotify, setIsland, setStyle, takeRefill, storageFrom,
    accepts: text => parse(text) !== null,
    viewJson: (...args) => JSON.stringify(view(...args)),
    dueAlertJson: (...args) => JSON.stringify(dueAlert(...args)),
    takeRefillJson: (...args) => JSON.stringify(takeRefill(...args)),
  };
  if (inNode) module.exports = api;
  else root.MenuBarModel = api;
})(globalThis);
