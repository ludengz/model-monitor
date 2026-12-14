"use strict";

// The usage panel that opens from the tray icon. The host loads it hidden at
// startup and keeps it loaded, so this page, not the optional card, tells the host
// what the tray icon shows and which alerts to raise. It refreshes while hidden and
// draws only while shown. Preferences and the alert record live in localStorage,
// shared with the card (same origin and WebView2 profile), which redraws on the
// storage event.
let snapshot = null;
let connected = false;
let inFlight = false;
let lastSuccess = null;
const storage = (() => { try { return window.localStorage; } catch { return null; } })();
const $ = id => document.getElementById(id);
const PERIOD_NAME = { "5H": "5-hour", "7D": "Weekly" };
const PIN_ICON = "M9.6 1.8l4.6 4.6-1.4.5-2.3 2.3-.3 2.9-1.1 1.1-2.4-2.4-3.3 3.3H3v-.7l3.3-3.3-2.4-2.4 1.1-1.1 2.9-.3 2.3-2.3.4-1.3Z";
const AUTO_ICON = "M8 1.5l1.6 4.2 4.4.3-3.4 2.8 1.1 4.3L8 10.7l-3.7 2.4 1.1-4.3L2 6l4.4-.3L8 1.5Z";
const SVG = "http://www.w3.org/2000/svg";
// The bell cycles through the alert modes. Quiet keeps the highlight on the card
// and drops the notification.
const ALERT_MODES = [true, "quiet", false];
const ALERT_TITLE = {
  true: "Alerts on: a notification for an early pace warning, 90%, the limit, and a reset. Click for quiet alerts.",
  quiet: "Quiet alerts: no notification. The limit glows on the card when the card is shown. Click to turn alerts off.",
  false: "Alerts off. Click to turn them on.",
};

function element(tag, className, text) {
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (text !== undefined) node.textContent = text;
  return node;
}
function icon(pathData) {
  const svg = document.createElementNS(SVG, "svg");
  svg.setAttribute("viewBox", "0 0 16 16");
  svg.setAttribute("aria-hidden", "true");
  const path = document.createElementNS(SVG, "path");
  path.setAttribute("d", pathData);
  path.setAttribute("fill", "currentColor");
  svg.append(path);
  return svg;
}
function host(message) { window.chrome?.webview?.postMessage(message); }
function prefs() { return MonitorModel.readPrefs(storage); }
function updatePrefs(change) {
  MonitorModel.writePrefs(storage, { ...prefs(), ...change });
  update();
}

// Tells the host what the tray icon shows, and raises the alerts that are due.
// Repeated tray states are not posted again.
let postedTray = "";
function publish(rows, p) {
  const state = MonitorModel.trayState(rows, p);
  const tray = { type: "tray", text: state.text, fraction: state.fraction, tone: state.tone, tooltip: state.tooltip };
  const serialized = JSON.stringify(tray);
  if (serialized !== postedTray) {
    postedTray = serialized;
    host(tray);
  }
  if (!p.alerts || !connected) return;
  const due = MonitorModel.takeAlerts(rows, storage);
  // In quiet mode the glow on the card, which follows the alert record, is all.
  if (due.length && p.alerts !== "quiet") host({ type: "alert", ...MonitorModel.mergeAlerts(due) });
}

function update() {
  publish(MonitorModel.rows(snapshot, Date.now(), connected), prefs());
  if (!document.hidden) render();
}

function cells(m) {
  const node = element("div", "cells");
  node.setAttribute("aria-hidden", "true");
  for (const state of MonitorModel.cells(m)) node.append(element("span", state === "empty" ? "" : state));
  if (m.projected !== null) {
    const tick = element("span", "tick");
    tick.style.left = `${(m.elapsed * 100).toFixed(1)}%`;
    tick.title = "Even pace";
    node.append(tick);
  }
  return node;
}

function renderHero(list, choice, p, now) {
  const hero = $("hero");
  hero.className = "hero";
  if (!choice.metric) {
    hero.replaceChildren(element("div", "empty", connected ? "No usage limits reported yet." : snapshot ? "The usage bridge is offline. Retrying…" : "Waiting for the usage bridge…"));
    return;
  }
  const m = choice.metric;
  hero.classList.add(`tone-${m.tone}`);
  if (m.stale) hero.classList.add("stale");
  const top = element("div", "hero-top");
  const mode = element("span", "mode");
  mode.append(icon(choice.pinned ? PIN_ICON : AUTO_ICON), document.createTextNode(choice.pinned ? "In taskbar · pinned" : "In taskbar · auto"));
  mode.title = choice.pinned ? "Click the pinned limit below to return to Auto" : "Auto shows the limit most at risk; click a limit below to pin it";
  // The hero has room for the reset on the local clock, which a countdown hides.
  const clock = MonitorModel.resetClock(m, now);
  top.append(mode, element("span", "", clock ? `Resets ${clock}` : m.reset));
  const main = element("div", "hero-main");
  const name = element("div", "hero-name", m.provider);
  name.append(element("small", "", PERIOD_NAME[m.period]));
  const value = element("div", "hero-value", String(MonitorModel.shownValue(m, p)));
  value.append(element("small", "", p.remaining ? "% left" : "% used"));
  main.append(name, value);
  hero.replaceChildren(top, main, cells(m), element("div", "forecast", MonitorModel.forecast(m, now)));
  if (m.stale) hero.append(element("div", "stale-note", "Not refreshed recently; showing the last reading."));
}

function renderList(rows, list, choice, p, now) {
  const nodes = [];
  for (const row of rows) {
    const items = list.filter(m => m.id.startsWith(`${row.key}.`));
    if (!items.length) continue;
    const group = element("div", "group", row.label);
    if (row.stale) {
      const age = MonitorModel.staleAge(row, now);
      const badge = element("span", "badge", age ? `STALE · ${age}` : "STALE");
      badge.title = age ? `Last reading ${age} ago` : "No reading yet";
      group.append(badge);
    }
    nodes.push(group);
    for (const m of items) {
      const pinned = p.pinned === m.id && choice.pinned;
      const button = element("button", `row tone-${m.tone}${pinned ? " pinned" : ""}${m.stale ? " stale" : ""}`);
      button.dataset.id = m.id;
      button.setAttribute("aria-pressed", String(pinned));
      button.title = pinned ? "Pinned to the taskbar. Click to return to Auto." : "Show this limit in the taskbar";
      const forecast = MonitorModel.shortForecast(m, now);
      const detail = element("span", "detail");
      const reset = element("span", "", m.reset);
      // Hovering the countdown gives the reset on the local clock.
      const clock = MonitorModel.resetClock(m, now);
      if (clock) reset.title = `Resets ${clock}`;
      detail.append(reset, element("span", `forecast-${forecast.tone}`, forecast.text));
      const pin = icon(PIN_ICON);
      pin.classList.add("pin");
      button.append(element("span", "period", m.period), cells(m), element("span", "value", MonitorModel.percentText(m, p).replace(" left", "")), pin, detail);
      button.addEventListener("click", () => updatePrefs({ pinned: pinned ? null : m.id }));
      nodes.push(button);
    }
  }
  // Lines that are not a choice: a provider's credit balance.
  for (const note of MonitorModel.notes(rows)) nodes.push(element("p", "list-hint", note));
  if (nodes.length && !choice.pinned) nodes.push(element("p", "list-hint", "Click a limit to keep it in the taskbar."));
  // Keep keyboard focus on the same limit across a rebuild.
  const focused = document.activeElement?.closest?.(".row")?.dataset.id;
  $("list").replaceChildren(...nodes);
  if (focused) $("list").querySelector(`.row[data-id="${CSS.escape(focused)}"]`)?.focus({ preventScroll: true });
}

// Rebuilding the rows every second would swallow a click that straddles a rebuild
// (mousedown on the old button, mouseup on the new one), so the DOM is rebuilt
// only when something visible changed: readings, countdown minutes, or settings.
let renderedSignature = "";
function render() {
  const now = Date.now();
  const p = prefs();
  const rows = MonitorModel.rows(snapshot, now, connected);
  const list = MonitorModel.metrics(rows);
  const choice = MonitorModel.pickTray(list, p.pinned);
  const signature = JSON.stringify([p, connected, Boolean(snapshot), lastSuccess?.getTime(), choice.metric?.id, choice.pinned,
    rows.map(row => [row.key, row.stale, MonitorModel.staleAge(row, now)]), MonitorModel.notes(rows), list.map(m => [m.id, m.value, m.reset, m.tone, MonitorModel.forecast(m, now), MonitorModel.resetClock(m, now), m.elapsed === null ? null : Math.round(m.elapsed * 200)])]);
  if (signature === renderedSignature) return;
  renderedSignature = signature;
  renderHero(list, choice, p, now);
  renderList(rows, list, choice, p, now);
  const status = $("status");
  const state = !connected ? (snapshot ? "offline" : "connecting") : list.some(m => m.stale) ? "partial" : "live";
  status.dataset.state = state;
  status.lastChild.textContent = { live: "Live", partial: "Partial", offline: "Offline", connecting: "Connecting" }[state];
  $("updated").textContent = lastSuccess ? `Updated ${lastSuccess.toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" })}` : "Waiting for bridge";
  $("show-used").setAttribute("aria-pressed", String(!p.remaining));
  $("show-left").setAttribute("aria-pressed", String(p.remaining));
  $("alerts").setAttribute("aria-pressed", p.alerts === "quiet" ? "mixed" : String(p.alerts));
  $("alerts").title = ALERT_TITLE[p.alerts];
}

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
    update();
  }
}

// The host sizes the window to the content, in CSS pixels.
let postedHeight = 0;
new ResizeObserver(() => {
  const height = Math.ceil($("panel").getBoundingClientRect().height);
  if (height !== postedHeight) { postedHeight = height; host({ type: "size", height }); }
}).observe($("panel"));

$("refresh").addEventListener("click", () => {
  const button = $("refresh");
  button.classList.remove("spinning");
  void button.offsetWidth;
  button.classList.add("spinning");
  refresh();
});
$("show-used").addEventListener("click", () => updatePrefs({ remaining: false }));
$("show-left").addEventListener("click", () => updatePrefs({ remaining: true }));
$("alerts").addEventListener("click", () => updatePrefs({ alerts: ALERT_MODES[(ALERT_MODES.indexOf(prefs().alerts) + 1) % ALERT_MODES.length] }));
$("menu").addEventListener("click", () => host("menu"));
document.addEventListener("keydown", event => { if (event.key === "Escape") host("close"); });
document.addEventListener("contextmenu", event => event.preventDefault());
window.addEventListener("storage", event => { if (event.key === MonitorModel.PREFS_KEY) update(); });
// Readings taken while hidden were not drawn; draw them as the panel appears.
document.addEventListener("visibilitychange", () => { if (!document.hidden) render(); });
// Focus the panel itself on open: Escape works at once, and no button shows a focus ring.
window.chrome?.webview?.addEventListener("message", event => {
  if (event.data !== "shown") return;
  $("panel").focus({ preventScroll: true });
  refresh();
});
render();
refresh();
// Hidden or not, the tray icon and the alerts need fresh readings.
setInterval(refresh, 10000);
setInterval(() => { if (!document.hidden) render(); }, 1000);
