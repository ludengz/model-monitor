"use strict";

let snapshot = null;
let connected = false;
let inFlight = false;
let lastSuccess = null;
const rowsElement = document.getElementById("rows");
const connection = document.getElementById("connection");
const PERIOD = { fiveHour: "5H", weekly: "7D" };
// When only one period is reported it gets the whole row: finer cells and the forecast.
const CELLS = 10;
const WIDE_CELLS = 20;
// The rows whose limits just raised an alert glow on the card for this long.
const ATTENTION_MS = 10000;
let attention = { since: 0, until: 0, rows: new Set() };

function element(tag, className, text) {
  const node = document.createElement(tag);
  node.className = className;
  if (text !== undefined) node.textContent = text;
  return node;
}

// Everything one bar shows, as plain data. render() compares these descriptions
// and rebuilds the DOM only when one changed, not on every one-second tick.
function describe(kind, data, row, wide, now, prefs) {
  return {
    // With "Left" chosen in the usage panel the card counts down like the taskbar number.
    period: PERIOD[kind],
    label: prefs.remaining ? `${PERIOD[kind]} LEFT` : PERIOD[kind],
    shown: data.value === null ? "—" : `${MonitorModel.shownValue(data, prefs)}%`,
    value: data.value,
    tone: data.tone,
    cells: MonitorModel.cells(data, wide ? WIDE_CELLS : CELLS),
    pace: data.projected === null ? null : `${(data.elapsed * 100).toFixed(1)}%`,
    caption: MonitorModel.caption(data, kind, row),
    // Two bars side by side leave no room for the forecast; the amber cells carry it.
    forecast: wide ? MonitorModel.shortForecast(data, now) : { text: "", tone: "none" },
  };
}

function metric(view) {
  const node = element("div", `metric tone-${view.tone}`);
  const heading = element("div", "metric-heading");
  heading.append(element("span", "period", view.label), element("strong", "percent", view.shown));
  const bar = element("span", "bar");
  bar.setAttribute("role", "progressbar");
  bar.setAttribute("aria-label", `${view.period} usage`);
  bar.setAttribute("aria-valuemin", "0");
  bar.setAttribute("aria-valuemax", "100");
  if (view.value !== null) bar.setAttribute("aria-valuenow", String(view.value));
  else bar.setAttribute("aria-valuetext", view.caption);
  const cells = element("span", `battery-cells${view.cells.length === WIDE_CELLS ? " wide" : ""}`);
  cells.setAttribute("aria-hidden", "true");
  for (const state of view.cells) cells.append(element("span", `battery-cell${state === "empty" ? "" : ` ${state}`}`, state === "empty" ? "░" : "█"));
  if (view.pace !== null) {
    // CSSOM, not a style attribute, so the page CSP needs no 'unsafe-inline'.
    cells.classList.add("paced");
    cells.style.setProperty("--pace", view.pace);
  }
  bar.append(element("span", "battery-cap", "["), cells, element("span", "battery-cap", "]"));
  const caption = element("div", "caption");
  caption.append(element("span", "reset", view.caption));
  if (view.forecast.text) caption.append(element("span", `forecast ${view.forecast.tone}`, view.forecast.text));
  node.append(heading, bar, caption);
  return node;
}

let drawn = "";
function render() {
  const now = Date.now();
  const prefs = MonitorModel.readPrefs(storage);
  const rows = MonitorModel.rows(snapshot, now, connected);
  const kinds = MonitorModel.columns(rows, layout);
  // Remember the layout once readings decide it, for the next start (see columns()).
  if (MonitorModel.metrics(rows).length && JSON.stringify(kinds) !== JSON.stringify(layout)) {
    layout = kinds;
    MonitorModel.writeJson(storage, LAYOUT_KEY, layout);
  }
  const wide = kinds.length === 1;
  const cards = rows.map(row => ({
    key: row.key,
    label: row.label,
    stale: row.stale,
    freshness: row.waiting ? "WAITING" : row.stale ? ["STALE", MonitorModel.staleAge(row, now)].filter(Boolean).join(" · ") : "LIVE",

    // A row without one of the shown periods (Fable has no 5H) keeps an empty
    // cell there so its bar lines up with the others.
    metrics: kinds.map(kind => row[kind] ? describe(kind, row[kind], row, wide, now, prefs) : null),
  }));
  const status = connected ? rows.some(row => row.stale) ? "Partial data" : "Live" : snapshot ? "Bridge offline" : "Connecting";
  const updated = lastSuccess ? `Checked ${lastSuccess.toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" })}` : "Waiting for bridge";
  const signature = JSON.stringify([cards, status, updated, snapshot !== null]);
  if (signature !== drawn) {
    drawn = signature;
    rowsElement.classList.toggle("single", wide);
    rowsElement.replaceChildren(...cards.map(card => {
      const node = element("article", `usage-row ${card.key}${card.stale ? " stale" : ""}`);
      node.dataset.provider = card.key;
      const brand = element("div", "brand");
      brand.append(element("strong", "name", card.label), element("span", "freshness", card.freshness));
      node.append(brand, ...card.metrics.map(view => view ? metric(view) : element("div", "metric empty")));
      return node;
    }));
    connection.textContent = status;
    connection.dataset.state = connected ? "connected" : "offline";
    document.getElementById("updated").textContent = updated;
    document.body.dataset.ready = String(snapshot !== null);
  }
  // The glow is a class on the live rows, outside the signature, so starting or
  // ending it rebuilds nothing. A row rebuilt mid-glow picks the animation up
  // where it was (a negative delay) instead of starting over.
  const glowing = attention.until > now;
  for (const node of rowsElement.children) {
    const on = glowing && attention.rows.has(node.dataset.provider);
    if (on && !node.classList.contains("attention")) node.style.animationDelay = `${attention.since - now}ms`;
    node.classList.toggle("attention", on);
  }
  publish(rows, prefs);
}

// The desktop host draws the tray icon from this page's rows, so the number in the
// taskbar always agrees with the monitor. Preferences live in localStorage, shared
// with the usage panel (same origin and WebView2 profile), which edits them.
const storage = (() => { try { return window.localStorage; } catch { return null; } })();
const LAYOUT_KEY = "modelMonitor.columns";
let layout = MonitorModel.readJson(storage, LAYOUT_KEY);
let postedTray = "";
function publish(rows, prefs) {
  const webview = window.chrome?.webview;
  if (webview) {
    const state = MonitorModel.trayState(rows, prefs);
    const tray = { type: "tray", text: state.text, fraction: state.fraction, tone: state.tone, tooltip: state.tooltip };
    const serialized = JSON.stringify(tray);
    if (serialized !== postedTray) {
      postedTray = serialized;
      webview.postMessage(tray);
    }
  }
  if (!prefs.alerts || !connected) return;
  const seen = MonitorModel.pruneSeen(MonitorModel.readJson(storage, MonitorModel.ALERTS_KEY) || {});
  const due = MonitorModel.alertsDue(rows, seen);
  if (!due.length) return;
  const now = Date.now();
  for (const alert of due) for (const key of alert.keys) seen[key] = now;
  // Notify only once the dedupe record is stored, or every render would repeat it.
  if (!MonitorModel.writeJson(storage, MonitorModel.ALERTS_KEY, seen)) return;
  // The alerted rows glow on the card in both alert modes; quiet mode stops there.
  attention = { since: now, until: now + ATTENTION_MS, rows: new Set(due.map(alert => alert.id.split(".")[0])) };
  if (prefs.alerts !== "quiet") webview?.postMessage({ type: "alert", ...MonitorModel.mergeAlerts(due) });
}
window.addEventListener("storage", event => { if (event.key === MonitorModel.PREFS_KEY) render(); });

async function refresh() {
  if (inFlight) return;
  inFlight = true;
  try {
    snapshot = await MonitorModel.loadSnapshot();
    connected = true;
    lastSuccess = new Date();
  } catch {
    connected = false;
  } finally {
    inFlight = false;
    render();
  }
}

function host(action) { window.chrome?.webview?.postMessage(action); }
document.getElementById("refresh").addEventListener("click", refresh);
document.getElementById("move").addEventListener("pointerdown", () => host("drag"));
document.getElementById("menu").addEventListener("click", () => host("menu"));
document.querySelector(".panel").addEventListener("pointerdown", event => {
  if (event.button === 0) host("drag");
});
document.addEventListener("contextmenu", event => {
  if (!window.chrome?.webview) return;
  event.preventDefault();
  host("menu");
});
if (!window.chrome?.webview) {
  document.getElementById("move").hidden = true;
  document.getElementById("menu").hidden = true;
}
window.addEventListener("online", refresh);
document.addEventListener("visibilitychange", () => { if (!document.hidden) refresh(); });
render();
refresh();
setInterval(refresh, 10000);
setInterval(render, 1000);
