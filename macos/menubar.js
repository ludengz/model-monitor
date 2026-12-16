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

  // Everything the host draws. Reading it changes nothing.
  function view(snapshotText, connected, storage, now = Date.now(), locale) {
    const snapshot = typeof snapshotText === "string" ? parse(snapshotText) : null;
    const online = Boolean(connected && snapshot);
    const prefs = readPrefs(storage);
    const rows = model.rows(snapshot, now, online);
    const list = model.metrics(rows);
    const order = list.map(m => m.id);
    // The pins that have a reading, oldest first. Each is described by the tray model
    // as if it were the only pin; with none, the model picks the limit most at risk.
    const pinned = pins(prefs).filter(id => order.includes(id));
    const states = (pinned.length ? pinned : [null])
      // The 127 characters are the Windows shell's, so here every provider is listed.
      .map(id => model.trayState(rows, { ...prefs, pinned: id }, now, Infinity))
      // Left to right as the menu lists them top to bottom, whichever was clicked first.
      .sort((a, b) => order.indexOf(a.id) - order.indexOf(b.id));
    // Before the first reading the one state names no limit, and nothing is shown.
    const shown = states.map(state => ({ state, m: list.find(m => m.id === state.id) })).filter(({ m }) => m);
    const shownIds = shown.map(({ m }) => m.id);
    // A pinned limit is drawn as a pill with its name in it: its provider, or whatever
    // tells it from the others. The limit the menu bar chose by itself is a bare number,
    // and the menu marks which one it is.
    const caption = m => {
      if (!pinned.length) return "";
      const siblings = shown.filter(other => other.m.provider === m.provider).length;
      if (siblings === 1) return m.provider;
      // Alone, two limits of one provider need only their periods. Beside another
      // provider's, "Claude 5H 7D" would give Codex's periods to Claude.
      return siblings === shown.length ? m.period : m.name;
    };
    // Each state's tooltip opens with its own reading, then lists every provider.
    const tooltip = [...states.map(state => state.tooltip.split("\n")[0]), ...states[0].tooltip.split("\n").slice(1)].join("\n");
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
        tooltip,
        // runsOutAt is set while usage is ahead of its pace, which the picture says in colour.
        spoken: shown.map(({ m }) => `${m.name} ${model.percentText(m, prefs)}${prefs.remaining ? "" : " used"}${m.runsOutAt === null ? "" : ", ahead of pace"}`).join("; ") || "Waiting for usage data",
      },
      groups,
      // Lines under the limits that are not a choice: a provider's credit balance.
      notes: model.notes(rows),
      pinned,
      remaining: prefs.remaining,
      notify: prefs.alerts === true,
    };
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
    parse, view, dueAlert, togglePin, unpinAll, setRemaining, setNotify, storageFrom,
    accepts: text => parse(text) !== null,
    viewJson: (...args) => JSON.stringify(view(...args)),
    dueAlertJson: (...args) => JSON.stringify(dueAlert(...args)),
  };
  if (inNode) module.exports = api;
  else root.MenuBarModel = api;
})(globalThis);
