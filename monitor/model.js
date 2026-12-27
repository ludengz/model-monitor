(function (root) {
  "use strict";
  const providers = [
    { key: "claude", label: "CLAUDE", staleAfter: 360000 },
    { key: "codex", label: "CODEX", staleAfter: 120000 },
  ];
  // Window lengths for providers that do not report windowDurationMins (Claude).
  const WINDOW_MS = { fiveHour: 5 * 3600000, weekly: 7 * 86400000 };
  const PERIOD = { fiveHour: "5H", weekly: "7D" };
  const KINDS = ["fiveHour", "weekly"];
  // A forecast from the first few percent of a window is mostly noise.
  const MIN_FORECAST_ELAPSED = 0.05;
  const TONE_RANK = { critical: 3, warn: 2, calm: 1, none: 0 };
  const ALERT_THRESHOLDS = [100, 90];
  // Marks in an alert key that are not usage thresholds: the reset of a window
  // whose limit alert was shown, and the early pace warning.
  const RESET_MARK = 0;
  const EARLY_MARK = 1;
  // The early warning is for windows where running out costs days, once usage is
  // substantial and the pace runs out a real share of the window before its reset.
  const EARLY_ALERT = { minSpan: 86400000, minUsed: 50, minLead: 0.1 };
  // A reset is announced only while it is news.
  const RESET_NEWS_MS = 6 * 3600000;
  // A limit within another one. When both reset, the refill is the whole's.
  const PART_OF = { "fable.weekly": "claude.weekly" };
  // Limits whose windows end this close together have reset together.
  const SAME_RESET_MS = 5 * 60000;
  // A smaller use than this that goes back to nothing is a correction, not a reset.
  const MIN_CLEARED = 5;
  const TOOLTIP_LIMIT = 127;
  const PREFS_KEY = "modelMonitor.prefs";
  const ALERTS_KEY = "modelMonitor.alerts";
  const REFILLS_KEY = "modelMonitor.refills";
  const DEFAULT_PREFS = { pinned: null, pinnedAlso: [], remaining: false, alerts: true, island: true };
  // Credits are not one thing. Each provider grants, spends and counts its own in its
  // own way, and an API balance is something else again, so they are never pooled and
  // never just "credits": each kind is named for whose they are. An entry here gives
  // the balance in that provider's snapshot a line in the menus (see notes).
  // Claude's are money, bought to go on past a limit; Codex's are a number of credits.
  const CREDITS = { claude: "Claude credits", codex: "Codex credits" };
  const MONEY = new Set(["claude"]);

  // Countdowns round up, so "1m" lasts until the moment itself; ages round down.
  function duration(ms, round = Math.ceil) {
    const minutes = Math.max(1, round(ms / 60000));
    if (minutes >= 1440) return `${Math.floor(minutes / 1440)}d ${Math.floor(minutes % 1440 / 60)}h`;
    if (minutes >= 60) return `${Math.floor(minutes / 60)}h ${minutes % 60}m`;
    return `${minutes}m`;
  }
  function remaining(seconds, now) {
    if (!Number.isFinite(seconds) || seconds <= 0) return "reset unavailable";
    if (seconds * 1000 - now <= 0) return "reset pending";
    return `resets in ${duration(seconds * 1000 - now)}`;
  }
  function tone(used, projected) {
    if (used === null) return "none";
    if (used >= 90) return "critical";
    if (used >= 75 || (projected !== null && projected >= 100)) return "warn";
    return "calm";
  }
  // Pace compares usage with the share of the window that has elapsed. Spending
  // evenly reaches 100% exactly at the reset; projected is where the current
  // average rate lands by then, and runsOutAt is when it would hit 100% first.
  function pace(used, resetsAt, span, now) {
    if (used === null || resetsAt === null || !(span > 0)) return { elapsed: null, projected: null, runsOutAt: null, tone: tone(used, null) };
    const elapsed = Math.max(0, Math.min(1, 1 - (resetsAt - now) / span));
    const projected = elapsed >= MIN_FORECAST_ELAPSED ? used / elapsed : null;
    const runsOutAt = projected !== null && projected > 100 && used < 100 ? now + (100 - used) * (elapsed * span) / used : null;
    return { elapsed, projected, runsOutAt, tone: tone(used, projected) };
  }
  function metric(window, now, kind) {
    const raw = window?.usedPercent;
    const value = typeof raw === "number" && Number.isFinite(raw) ? Math.max(0, Math.min(100, raw)) : null;
    const resetsAt = Number.isFinite(window?.resetsAt) && window.resetsAt > 0 ? window.resetsAt * 1000 : null;
    const reported = window?.windowDurationMins;
    const span = Number.isFinite(reported) && reported > 0 ? reported * 60000 : WINDOW_MS[kind];
    // present: the bridge reported this window at all. Plans without a 5-hour
    // limit omit it, which is not the same as a reading that failed.
    return { value, present: Boolean(window), reset: remaining(window?.resetsAt, now), resetsAt, span, ...pace(value, resetsAt, span, now) };
  }
  function rows(snapshot, now = Date.now(), connected = true) {
    return providers.flatMap(p => {
      const data = snapshot?.[p.key];
      const fetchedAt = Date.parse(data?.fetchedAt || "");
      const stale = !connected || !Number.isFinite(fetchedAt) || now - fetchedAt > p.staleAfter || data?.status !== "ok";
      const row = { ...p, stale, waiting: !data, fetchedAt: Number.isFinite(fetchedAt) ? fetchedAt : null, fiveHour: metric(data?.fiveHour, now, "fiveHour"), weekly: metric(data?.weekly, now, "weekly"), credits: creditsLeft(p.key, data?.credits, now) };
      // Fable is a weekly-only sub-window of Claude and appears once the bridge has
      // reported it. Its own fetchedAt ages separately because the bridge keeps the
      // last good value when only the Fable request fails.
      if (p.key !== "claude" || !data?.fable?.weekly) return [row];
      const fableFetchedAt = Date.parse(data.fable.fetchedAt || data.fetchedAt || "");
      const fableStale = stale || !Number.isFinite(fableFetchedAt) || now - fableFetchedAt > p.staleAfter;
      return [row, { key: "fable", label: "FABLE", staleAfter: p.staleAfter, stale: fableStale, waiting: false, fetchedAt: Number.isFinite(fableFetchedAt) ? fableFetchedAt : null, fiveHour: null, weekly: metric(data.fable.weekly, now, "weekly") }];
    });
  }
  function count(value) {
    return Math.round(value).toLocaleString("en-US");
  }
  // What is left of a provider's credits, in words, or "" when there is nothing to say:
  // none, less than the smallest amount shown, or money without a currency. Claude says
  // when the first of the balance expires; Codex does not say when any of it does.
  function creditsLeft(key, credits, now) {
    const balance = credits?.balance;
    if (!CREDITS[key] || !Number.isFinite(balance)) return "";
    if (!MONEY.has(key)) return Math.round(balance) > 0 ? `${count(balance)} left` : "";
    if (balance < 0.005 || !/^[A-Z]{3}$/.test(credits.currency)) return "";
    const left = `${balance.toLocaleString("en-US", { style: "currency", currency: credits.currency })} left`;
    const expiresAt = credits.expiresAt * 1000;
    if (!(expiresAt > now)) return left;
    return `${left}, next expiry ${new Date(expiresAt).toLocaleDateString("en-US", { month: "short", day: "numeric", year: "numeric" })}`;
  }
  // What the menus say in a line of their own under the limits: the credits a provider
  // holds, which it spends once a limit is reached. Nothing here is paced, forecast or
  // pinned, and nothing alerts: the line is the last balance read.
  function notes(rowList) {
    return rowList.filter(row => row.credits).map(row => `${CREDITS[row.key]}: ${row.credits}`);
  }
  function hasReading(row) {
    return KINDS.some(kind => row[kind] && row[kind].value !== null);
  }
  // How old a stale row's last good reading is ("12m"), or "" for a live row or
  // one that never had a reading (a provider that has only ever failed still
  // carries a fetchedAt). Stale alone does not say minutes from days.
  function staleAge(row, now) {
    return row.stale && hasReading(row) && row.fetchedAt !== null && now > row.fetchedAt ? duration(now - row.fetchedAt, Math.floor) : "";
  }
  // Ten battery cells. A filled cell whose centre lies past the pace point is
  // "ahead": usage the window has not yet earned at an even rate.
  function cells(m, count = 10) {
    const filled = m?.value === null || m?.value === undefined ? 0 : Math.round(m.value / (100 / count));
    const paceAt = m?.projected === null || m?.projected === undefined ? Infinity : m.elapsed * 100;
    return Array.from({ length: count }, (_, i) => i >= filled ? "empty" : (i + 0.5) * 100 / count > paceAt ? "ahead" : "filled");
  }
  // The periods the Y70 card lays out: only those some row has a reading for, so
  // a plan without a 5-hour limit does not leave half the card as empty bars.
  // With no readings at all (waiting for the bridge) the card keeps the layout it
  // last showed, passed in as remembered, so it does not change shape when the
  // first snapshot arrives; without one, both columns.
  function columns(rowList, remembered) {
    const reported = KINDS.filter(kind => rowList.some(row => row[kind] && row[kind].value !== null));
    if (reported.length) return reported;
    const kept = Array.isArray(remembered) ? KINDS.filter(kind => remembered.includes(kind)) : [];
    return kept.length ? kept : KINDS;
  }
  // The line under a bar on the Y70 card: the reset countdown, or why the bar is empty.
  // A period the provider left out means a plan without that limit only when the
  // provider reported its other one; a provider that has never been read says nothing.
  function caption(m, kind, row) {
    if (m.value !== null) return m.reset;
    if (row.waiting) return "waiting for data";
    return !m.present && hasReading(row) ? `no ${PERIOD[kind]} limit` : "reading unavailable";
  }
  function title(label) {
    return label.charAt(0) + label.slice(1).toLowerCase();
  }
  // Every window that has a value, flattened for the tray and the usage panel.
  function metrics(rowList) {
    return rowList.flatMap(row => KINDS
      .filter(kind => row[kind] && row[kind].value !== null)
      .map(kind => ({ ...row[kind], id: `${row.key}.${kind}`, provider: title(row.label), period: PERIOD[kind], name: `${title(row.label)} ${PERIOD[kind]}`, stale: row.stale })));
  }
  // The pinned window when it has a value, otherwise the one most at risk: fresh
  // before stale, then critical, then on pace to run out, then the highest usage.
  function pickTray(list, pinned) {
    const chosen = pinned ? list.find(m => m.id === pinned) : undefined;
    if (chosen) return { metric: chosen, pinned: true };
    const ranked = [...list].sort((a, b) => (a.stale - b.stale) || (TONE_RANK[b.tone] - TONE_RANK[a.tone]) || (b.value - a.value));
    return { metric: ranked[0] || null, pinned: false };
  }
  function shownValue(m, prefs) {
    return Math.round(prefs.remaining ? 100 - m.value : m.value);
  }
  function percentText(m, prefs) {
    return `${shownValue(m, prefs)}%${prefs.remaining ? " left" : ""}`;
  }
  function forecast(m, now) {
    if (m.value === null) return "";
    if (m.value >= 100) return m.resetsAt ? `Limit reached · back in ${duration(m.resetsAt - now)}` : "Limit reached";
    if (m.runsOutAt !== null) return `Runs out in ${duration(m.runsOutAt - now)} at this pace`;
    if (m.projected !== null) return `On pace for ${Math.round(m.projected)}% by reset`;
    return m.resetsAt ? "Too early to forecast" : "";
  }
  // The forecast in a few words, for the rows of the usage panel and the Y70 card.
  // tone is "critical" at the limit, "warn" when the pace runs out before the reset.
  function shortForecast(m, now) {
    if (m.value === null) return { text: "", tone: "none" };
    if (m.value >= 100) return { text: "limit reached", tone: "critical" };
    if (m.runsOutAt !== null) return { text: `runs out in ${duration(m.runsOutAt - now)}`, tone: "warn" };
    if (m.projected !== null) return { text: `on pace for ${Math.round(m.projected)}%`, tone: "calm" };
    return { text: "", tone: "none" };
  }
  // When a window resets, on the local clock: "9:00 PM" today, otherwise "Mon 9:00 PM".
  function resetClock(m, now, locale) {
    if (!m.resetsAt || m.resetsAt <= now) return "";
    const at = new Date(m.resetsAt);
    const time = at.toLocaleTimeString(locale, { hour: "numeric", minute: "2-digit" });
    if (at.toDateString() === new Date(now).toDateString()) return time;
    const day = m.resetsAt - now < 6 * 86400000
      ? at.toLocaleDateString(locale, { weekday: "short" })
      : at.toLocaleDateString(locale, { month: "short", day: "numeric" });
    return `${day} ${time}`;
  }
  function tooltip(list, shown, prefs, now, limit) {
    if (!shown) return "Model Monitor\nWaiting for usage data";
    const lines = [];
    for (const provider of [...new Set(list.map(m => m.provider))]) {
      const items = list.filter(m => m.provider === provider);
      const stale = items.every(m => m.stale) ? " (stale)" : "";
      lines.push(`${provider}: ${items.map(m => `${m.period} ${percentText(m, prefs)}`).join(" · ")}${stale}`);
    }
    const head = `${shown.name} ${percentText(shown, prefs)}${shown.tone === "warn" || shown.tone === "critical" ? ` · ${forecast(shown, now)}` : ""}`;
    // Keep within the host's limit by dropping trailing lines.
    const out = [head.length > limit ? `${shown.name} ${percentText(shown, prefs)}` : head];
    for (const line of lines) if ([...out, line].join("\n").length <= limit) out.push(line);
    return out.join("\n");
  }
  // What the tray icon shows. The desktop host only draws it. tooltipLimit is how long
  // a tooltip may be: the Windows shell's 127 characters, unless the host has room.
  function trayState(rowList, prefs = DEFAULT_PREFS, now = Date.now(), tooltipLimit = TOOLTIP_LIMIT) {
    const list = metrics(rowList);
    const { metric: shown, pinned } = pickTray(list, prefs.pinned);
    if (!shown) return { id: null, pinned: false, text: "", fraction: 0, tone: "none", tooltip: tooltip(list, null, prefs, now, tooltipLimit) };
    const value = shownValue(shown, prefs);
    return { id: shown.id, pinned, text: String(value), fraction: value / 100, tone: shown.stale ? "stale" : shown.tone, tooltip: tooltip(list, shown, prefs, now, tooltipLimit) };
  }
  function resetHour(resetsAt) {
    return Math.round((resetsAt || 0) / 3600000);
  }
  function alertKey(id, resetsAt, mark) {
    return `${id}@${resetHour(resetsAt)}:${mark}`;
  }
  // The hour in a key is rounded, so a reset time that wobbles by a second across
  // a half hour names two hours for one window. Windows of one kind are hours
  // apart, which makes a neighbouring hour the same window. Hour 0 is a window
  // without a reset time and matches only itself.
  function sameWindow(hour, other) {
    return hour === 0 || other === 0 ? hour === other : Math.abs(hour - other) <= 1;
  }
  function wasShown(seen, id, hour, mark) {
    return [hour - 1, hour, hour + 1].some(candidate => sameWindow(hour, candidate) && seen[`${id}@${candidate}:${mark}`]);
  }
  function runsOutEarly(m) {
    return m.runsOutAt !== null && m.span >= EARLY_ALERT.minSpan && m.value >= EARLY_ALERT.minUsed
      && (m.resetsAt - m.runsOutAt) / m.span >= EARLY_ALERT.minLead;
  }
  // Notifications mark a change someone can act on, each once per window instance:
  //   early    a long window is on pace to run out well before it resets
  //   90, 100  the window is nearly used, or at its limit
  //   reset    a window whose limit alert was shown has reset
  // Everything else stays ambient, in the tray icon and on the card. Keys carry the
  // window's reset hour, so the next window alerts again; callers record each key
  // with the time it was shown (see pruneSeen). level is "info" for good news, and
  // id names the window so the card can highlight its row.
  function alertsDue(rowList, seen = {}, now = Date.now()) {
    const due = [];
    const list = metrics(rowList);
    for (const m of list) {
      if (m.stale) continue;
      const hour = resetHour(m.resetsAt);
      const crossed = ALERT_THRESHOLDS.filter(threshold => m.value >= threshold);
      if (crossed.length) {
        if (crossed.every(threshold => wasShown(seen, m.id, hour, threshold))) continue;
        const keys = crossed.map(threshold => alertKey(m.id, m.resetsAt, threshold));
        const reset = m.resetsAt ? `Resets in ${duration(m.resetsAt - now)}.` : "";
        due.push({
          id: m.id, level: "warning", keys,
          title: crossed[0] >= 100 ? `${m.name} limit reached` : `${m.name} at ${Math.round(m.value)}%`,
          text: [reset, m.runsOutAt !== null ? `${forecast(m, now)}.` : ""].filter(Boolean).join(" ") || "Usage limit almost reached.",
        });
      } else if (runsOutEarly(m)) {
        if (wasShown(seen, m.id, hour, EARLY_MARK)) continue;
        due.push({
          id: m.id, level: "warning", keys: [alertKey(m.id, m.resetsAt, EARLY_MARK)],
          title: `${m.name} may run out early`,
          text: `At this pace it runs out in ${duration(m.runsOutAt - now)}, ${duration(m.resetsAt - m.runsOutAt)} before it resets.`,
        });
      }
    }
    // The limit alerts on record, as the reset hours of their windows, by window id.
    const limited = {};
    for (const key of Object.keys(seen)) {
      const match = /^([a-z]+\.(?:fiveHour|weekly))@(\d+):100$/.exec(key);
      // Hour 0 is a window without a reset time, which cannot be seen to reset.
      if (match && match[2] !== "0") (limited[match[1]] ||= []).push(Number(match[2]));
    }
    for (const [id, hours] of Object.entries(limited)) {
      const [rowKey, kind] = id.split(".");
      const row = rowList.find(candidate => candidate.key === rowKey);
      if (!row || row.stale || row.waiting) continue;
      const current = list.find(m => m.id === id);
      // A recorded window has ended when a new instance reads well below the alert
      // thresholds, or, for a provider that stops reporting a window once it resets,
      // when its reset time has safely passed (the key's hour is rounded, hence the
      // half hour). A reading without a reset time cannot tell, and a missing window
      // is no relief while another limit of the same provider is still reached.
      const blocked = list.some(m => m.id.startsWith(`${rowKey}.`) && m.value >= 100);
      const ended = hours.filter(hour => !wasShown(seen, id, hour, RESET_MARK) && (current
        ? current.resetsAt !== null && !sameWindow(hour, resetHour(current.resetsAt)) && current.value < ALERT_THRESHOLDS.at(-1)
        : !blocked && now >= hour * 3600000 + 1800000));
      // One announcement covers every ended window of this id, so none is left to
      // announce again, and only while the latest of them is still news.
      if (!ended.length || now - Math.max(...ended) * 3600000 > RESET_NEWS_MS) continue;
      due.push({
        id, level: "info", keys: ended.map(hour => `${id}@${hour}:${RESET_MARK}`),
        title: `${title(row.label)} ${PERIOD[kind]} has reset`,
        text: current ? `${Math.round(current.value)}% used in the new window.` : "The limit is available again.",
      });
    }
    return due;
  }
  // What is kept of each limit, to see that it has reset: its last reading.
  function readRefills(storage) {
    const stored = readJson(storage, REFILLS_KEY);
    const time = value => (Number.isFinite(value) ? value : null);
    const limits = Object.entries(stored?.limits || {})
      .filter(([id, last]) => isLimitId(id) && Number.isFinite(last?.value))
      .map(([id, last]) => [id, { value: last.value, resetsAt: time(last.resetsAt) }]);
    return { limits: Object.fromEntries(limits), endedAt: time(stored?.endedAt) };
  }
  // The limit that has reset since the last call, or null. Of several the one that had
  // least left is returned and stands for all, except that Claude stands for Fable. It need not have been nearly used up: a
  // weekly limit seldom is, and its reset is still the moment it is full again. A caller
  // that could not show it now should not ask, and is told when it does: the readings
  // are kept in storage, so days can lie between, or a restart. Like takeAlerts this
  // records what it returns, and returns nothing that it could not record.
  function takeRefill(rowList, storage, now = Date.now()) {
    const { limits, endedAt } = readRefills(storage);
    const before = { ...limits };
    const list = metrics(rowList);
    const due = [];
    const together = (a, b) => a !== null && b !== null && Math.abs(a - b) <= SAME_RESET_MS;
    const add = (m, last) => {
      // At nothing used there is nothing to fill.
      if (Math.round(last.value) > 0) due.push({ ...m, before: last.value, endedAt: last.resetsAt === null ? now : Math.min(last.resetsAt, now) });
    };
    for (const m of list) {
      if (m.stale) continue;
      const last = limits[m.id];
      if (last) {
        const passed = last.resetsAt !== null && last.resetsAt <= now;
        // How many hours later this window ends. Within one hour it is the same window.
        const later = m.resetsAt === null || last.resetsAt === null ? null : resetHour(m.resetsAt) - resetHour(last.resetsAt);
        // An older window than the last one is an old reading, answered from a cache.
        if (later !== null && later < -1) continue;
        // Before its time, a later end alone can be a correction; less used is a reset.
        const isNew = later === null ? passed : later > 1 && (passed || m.value < last.value);
        // Nothing used any more is a reset whatever the times say: they can be missing, or
        // stay as they were when a provider clears a limit ahead of time.
        const isCleared = Math.round(m.value) === 0 && last.value >= MIN_CLEARED;
        if (isNew || isCleared) add(m, last);
      }
      limits[m.id] = { value: m.value, resetsAt: m.resetsAt };
    }
    for (const [id, last] of Object.entries(limits)) {
      const [rowKey, kind] = id.split(".");
      const row = rowList.find(candidate => candidate.key === rowKey);
      if (!row || row.stale || row.waiting || list.some(m => m.id === id)) continue;
      // Some providers report no window from its reset until it is used again. While
      // another limit of the provider is reached, that is no relief.
      if (last.resetsAt === null || last.resetsAt > now || list.some(m => m.id.startsWith(`${rowKey}.`) && m.value >= 100)) continue;
      add({ id, provider: title(row.label), period: PERIOD[kind], name: `${title(row.label)} ${PERIOD[kind]}`, value: 0 }, last);
      delete limits[id];
    }
    // Whether the whole that a limit is part of resets with it. The two are read by
    // different requests, so the whole may still be due: its last window says that it
    // ended at the same time.
    const isCovered = m => {
      const whole = PART_OF[m.id];
      if (!whole) return false;
      if (due.some(other => other.id === whole && together(other.endedAt, m.endedAt))) return true;
      return Math.round(before[whole]?.value) > 0 && together(before[whole].resetsAt, m.endedAt);
    };
    // Limits that reset together are not always read together. One that ended with the
    // last one returned was part of that.
    const [first = null] = due
      .filter(m => !together(m.endedAt, endedAt) && !isCovered(m))
      .sort((a, b) => b.before - a.before);
    return writeJson(storage, REFILLS_KEY, { limits, endedAt: first ? first.endedAt : endedAt }) ? first : null;
  }
  // Several alerts at once become one notification; it is a warning unless all are good news.
  function mergeAlerts(due) {
    if (due.length === 1) return { title: due[0].title, text: due[0].text, level: due[0].level };
    const info = due.every(alert => alert.level === "info");
    return {
      title: info ? `${due.length} usage limits have reset` : `${due.length} usage limits need attention`,
      text: due.map(alert => alert.title).join(" · "),
      level: info ? "info" : "warning",
    };
  }
  // Drops alert keys recorded more than eight days ago, judged by when they were
  // recorded, not by the reset hour in the key: a window without a reset time has
  // hour 0 and would otherwise be forgotten, and re-alerted, on every pass.
  function pruneSeen(seen, now = Date.now()) {
    return Object.fromEntries(Object.entries(seen || {}).filter(([key, at]) =>
      /@\d+:\d+$/.test(key) && Number.isFinite(at) && now - at < 8 * 86400000));
  }
  function readJson(storage, key) {
    try { return JSON.parse(storage?.getItem(key) || "null"); } catch { return null; }
  }
  // The alerts due now, recorded in storage before anything is shown so none is
  // ever repeated. Nothing is due when the record cannot be stored.
  function takeAlerts(rowList, storage, now = Date.now()) {
    const seen = pruneSeen(readJson(storage, ALERTS_KEY) || {}, now);
    const due = alertsDue(rowList, seen, now);
    if (!due.length) return [];
    for (const alert of due) for (const key of alert.keys) seen[key] = now;
    return writeJson(storage, ALERTS_KEY, seen) ? due : [];
  }
  // The usage panel raises the alerts; the card learns of them from the storage
  // event: the rows (provider keys) with a key in the new record that the old
  // one lacked.
  function alertedRows(before, after) {
    const record = text => {
      try { const value = JSON.parse(text || "null"); return value && typeof value === "object" && !Array.isArray(value) ? value : {}; }
      catch { return {}; }
    };
    const old = record(before);
    return [...new Set(Object.keys(record(after)).filter(key => !Object.hasOwn(old, key)).map(key => key.split(".")[0]))];
  }
  // False when nothing was stored, including when there is no storage at all:
  // callers that dedupe on a stored record must not act as if it were kept.
  function writeJson(storage, key, value) {
    if (!storage) return false;
    try { storage.setItem(key, JSON.stringify(value)); return true; } catch { return false; }
  }
  function isLimitId(id) {
    return typeof id === "string" && /^[a-z]+\.(fiveHour|weekly)$/.test(id);
  }
  // pinned is the limit a tray icon shows, which has room for one number. A host
  // with room for more (the macOS menu bar) shows those in pinnedAlso beside it. No
  // limit is named twice, and pinnedAlso is empty unless pinned is set. It was one id
  // while there were at most two pins, and is still read that way. defaults is what the
  // host starts from: whether it counts what is left is its own choice until one is made.
  function readPrefs(storage, defaults = DEFAULT_PREFS) {
    const stored = readJson(storage, PREFS_KEY);
    const [pinned = null, ...pinnedAlso] = new Set([stored?.pinned].concat(stored?.pinnedAlso).filter(isLimitId));
    return { pinned, pinnedAlso, remaining: typeof stored?.remaining === "boolean" ? stored.remaining : defaults.remaining, alerts: alertMode(stored?.alerts), island: stored?.island !== false, style: pinStyle(stored?.style) };
  }
  // alerts. true: a notification and a highlight on the card. "quiet": the highlight
  // only. false: neither. (island is whether a Mac shows a refill on its Dynamic
  // Island, and style how its menu bar draws a pinned limit; nothing on Windows reads
  // them.)
  function alertMode(value) {
    return value === false ? false : value === "quiet" ? "quiet" : true;
  }
  function pinStyle(value) {
    return value === "full" ? "full" : "compact";
  }
  function writePrefs(storage, prefs) {
    return writeJson(storage, PREFS_KEY, { pinned: prefs.pinned || null, pinnedAlso: prefs.pinnedAlso || [], remaining: Boolean(prefs.remaining), alerts: alertMode(prefs.alerts), island: prefs.island !== false, style: pinStyle(prefs.style) });
  }
  // Fetches the bridge snapshot for both pages. The timeout bounds a hung request
  // so it cannot freeze polling; anything unusable throws.
  async function loadSnapshot(fetchImpl = (...args) => root.fetch(...args), timeoutMs = 5000) {
    const response = await fetchImpl("/usage.json", { cache: "no-store", signal: AbortSignal.timeout(timeoutMs) });
    if (!response.ok) throw new Error("Bridge unavailable");
    const snapshot = await response.json();
    if (snapshot?.schemaVersion !== 1) throw new Error("Unsupported snapshot");
    return snapshot;
  }
  const model = {
    rows, remaining, duration, staleAge, metrics, notes, cells, columns, caption, pickTray, trayState, forecast, shortForecast, resetClock,
    shownValue, percentText, alertsDue, takeRefill, mergeAlerts, pruneSeen, takeAlerts, alertedRows, readPrefs, writePrefs, readJson, writeJson, loadSnapshot, PREFS_KEY, ALERTS_KEY,
  };
  if (typeof module !== "undefined" && module.exports) module.exports = model;
  else root.MonitorModel = model;
})(globalThis);
