#!/usr/bin/env node
"use strict";

const fs = require("node:fs");
const http = require("node:http");
const https = require("node:https");
const os = require("node:os");
const path = require("node:path");
const { execFileSync, spawn, spawnSync } = require("node:child_process");

const SCHEMA_VERSION = 1;
const FIVE_HOUR_MINS = 300;
const WEEK_MINS = 7 * 24 * 60;
const DEFAULT_POLL_MS = 30_000;
const DEFAULT_CLAUDE_POLL_MS = 5 * 60_000;
const DEFAULT_ANTIGRAVITY_POLL_MS = 5 * 60_000;
const DEFAULT_REQUEST_TIMEOUT_MS = 15_000;
const DEFAULT_SNAPSHOT_HOST = "127.0.0.1";
const DEFAULT_SNAPSHOT_PORT = 17_777;
const DEFAULT_LOG_BYTES = 256 * 1024;
const REPEATED_LOG_INTERVAL_MS = 60 * 60_000;
const MAX_CODEX_STDERR_CHARS = 4_096;
const MAX_CODEX_JSONL_CHARS = 1024 * 1024;
const DEFAULT_UNVERIFIED_LOCK_TTL_MS = 2 * 60_000;
const TRANSIENT_CLAUDE_ERROR_CODES = new Set([
  "ABORT_ERR",
  "ECONNRESET",
  "EAI_AGAIN",
  "ENETUNREACH",
  "ENOTFOUND",
  "ETIMEDOUT",
  "UND_ERR_CONNECT_TIMEOUT",
  "claude_service_unavailable",
]);
const CLAUDE_API_URL = "https://api.anthropic.com/v1/messages";
// Read-only endpoint behind Claude Code's /usage view; its limits[] array carries
// model-scoped weekly windows (for example Fable) that the unified headers omit.
const CLAUDE_USAGE_URL = "https://api.anthropic.com/api/oauth/usage";
const MAX_CLAUDE_USAGE_RESPONSE_CHARS = 256 * 1024;
// Read-only endpoint from which Claude Code reads the usage credits bought for a plan.
// The usage probe's own response names the organization to ask about.
const CLAUDE_ORGANIZATIONS_URL = "https://api.anthropic.com/api/oauth/organizations";
const ORGANIZATION_ID = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i;
// How long the last balance stands in for one that cannot be read.
const CLAUDE_CREDITS_KEPT_MS = 24 * 60 * 60_000;
// A failed Fable request is retried on its own, starting at the base poll interval
// and doubling up to this cap, instead of waiting for the next five-minute Claude probe.
const FABLE_RETRY_MAX_MS = 2 * 60_000;
// The usage endpoint allows roughly one request per account every couple of minutes,
// so a second local poller (such as a Claude Code status line) wins nearly every slot
// and the bridge mostly gets 429s. When that client caches the raw response, the bridge
// reads the cache instead and only requests the endpoint itself once the cache is older
// than this, which means the other client has stopped or is backing off.
const SHARED_USAGE_FRESH_MS = 5 * 60_000;
const DEFAULT_CLAUDE_MODEL = "claude-haiku-4-5-20251001";
const CLAUDE_KEYCHAIN_SERVICE = "Claude Code-credentials";
const ALLOWED_RENDERER_ORIGIN = "nexus-app://y70";
const PRESERVED_PROVIDER = Symbol("preservedProvider");
// Marks a Claude result whose optional Fable request failed, as opposed to a
// successful response that simply has no Fable window.
const FABLE_UNAVAILABLE = Symbol("fableUnavailable");
// The same for the optional request for Claude's usage credits.
const CREDITS_UNAVAILABLE = Symbol("creditsUnavailable");
const SKIPPED_PROVIDER = Symbol("skippedProvider");
const PROVIDER_KEYS = Object.freeze(["claude", "codex", "kimi", "antigravity"]);
const KIMI_USAGE_URL = "https://api.kimi.com/coding/v1/usages";
const KIMI_TOKEN_URL = "https://auth.kimi.com/api/oauth/token";
// Refresh once under 10 minutes remain; with 15-minute tokens the bridge
// rotates roughly every 5 minutes instead of riding the token to expiry.
const KIMI_TOKEN_REFRESH_SKEW_MS = 10 * 60_000;
const KIMI_RETRY_MAX_MS = 10 * 60_000;
// Public OAuth client id used by the Kimi Code CLI; only a fallback when the
// client_id claim cannot be decoded from the current access token.
const KIMI_FALLBACK_CLIENT_ID = "17e5f671-d194-4dfb-9706-5516cb48c098";
const ANTIGRAVITY_QUOTA_PATH =
  "/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary";
const MAX_ANTIGRAVITY_RESPONSE_CHARS = 1024 * 1024;
const MAX_CREDIT_AMOUNT = 1e12;

function getAppDir(env = process.env, platform = process.platform, homeDir = os.homedir()) {
  if (platform === "darwin" && !env.LOCALAPPDATA) {
    return path.join(homeDir, "Library", "Application Support", "ModelMonitor");
  }
  const localAppData = env.LOCALAPPDATA || path.join(homeDir, "AppData", "Local");
  return path.join(localAppData, "ClaudeUsageHwinfoBridge");
}

function resolveClaudeCredentialsPath(env = process.env, osModule = os) {
  return env.CLAUDE_CREDENTIALS_PATH || path.join(osModule.homedir(), ".claude", ".credentials.json");
}

// Optional cache of the raw /api/oauth/usage response kept by another local client.
// The default matches a Claude Code status line that writes it; a missing file is
// ignored, and CLAUDE_USAGE_CACHE_PATH=0 turns the shared reading off.
function resolveClaudeUsageCachePath(env = process.env, osModule = os) {
  if (env.CLAUDE_USAGE_CACHE_PATH === "0") return null;
  return (
    env.CLAUDE_USAGE_CACHE_PATH ||
    path.join(osModule.homedir(), ".claude", ".statusline-usage-cache.json")
  );
}

function resolveKimiCredentialsPath(env = process.env, osModule = os) {
  return (
    env.KIMI_CREDENTIALS_PATH ||
    path.join(osModule.homedir(), ".kimi-code", "credentials", "kimi-code.json")
  );
}

function timestampHeader(headers, name) {
  const value = Number.parseInt(headers.get(name), 10);
  return Number.isFinite(value) ? value : null;
}

function claudeHeaderWindow(headers, window) {
  const prefix = `anthropic-ratelimit-unified-${window}`;
  const value = Number.parseFloat(headers.get(`${prefix}-utilization`));
  if (!Number.isFinite(value)) return null;
  return {
    usedPercent: Math.max(0, Math.min(100, Math.round(value * 100))),
    resetsAt: timestampHeader(headers, `${prefix}-reset`),
  };
}

// The API omits the whole 5h header group at times (observed 2026-11-13 with
// representative-claim "seven_day"), so each window is optional; only a response
// with neither window is treated as a failed probe.
function normalizeClaudeHeaders(headers) {
  const fiveHour = claudeHeaderWindow(headers, "5h");
  const weekly = claudeHeaderWindow(headers, "7d");
  if (!fiveHour && !weekly) {
    throw new Error("Claude response is missing the unified 5h and 7d utilization headers");
  }
  return { ...(fiveHour ? { fiveHour } : {}), ...(weekly ? { weekly } : {}) };
}

// Picks the Fable entry from the /api/oauth/usage limits[] array.
// Observed entry shape (2026-11):
//   { kind: "weekly_scoped", group: "weekly", percent: 23,
//     resets_at: "2026-11-14T04:00:00.997212+00:00",
//     scope: { model: { id: "<opaque>", display_name: "Fable" }, surface: null },
//     is_active: true }
// Other entries use kind "session" / "weekly_all" with scope: null.
// Returns the matching entry object, or null when no Fable window is present.
function pickFableLimit(limits) {
  if (!Array.isArray(limits)) return null;
  // Prefix match so a future "Fable 5.2" label still matches; the opaque model id
  // is never used. If several Fable windows appear, show the most constraining one.
  const matches = limits.filter(
    (entry) =>
      entry?.kind === "weekly_scoped" &&
      typeof entry.scope?.model?.display_name === "string" &&
      /^fable\b/i.test(entry.scope.model.display_name.trim()) &&
      Number.isFinite(Number(entry.percent)),
  );
  if (!matches.length) return null;
  return matches.reduce((worst, entry) => (Number(entry.percent) > Number(worst.percent) ? entry : worst));
}

function normalizeClaudeFableUsage(body) {
  const entry = pickFableLimit(Array.isArray(body?.limits) ? body.limits : []);
  if (!entry) return null;
  const percent = Number(entry.percent);
  if (!Number.isFinite(percent)) return null;
  const resetsAtMs = Date.parse(entry.resets_at);
  return {
    weekly: {
      usedPercent: Math.max(0, Math.min(100, Math.round(percent))),
      resetsAt: Number.isFinite(resetsAtMs) ? Math.floor(resetsAtMs / 1000) : null,
    },
  };
}

// Shape of the response (2026-12), here with a balance of $25.50:
//   { amount: 2550, currency: "USD",
//     balance: { money: null, credits: { amount_minor: 2550, exponent: 2 } },
//     tranches: [...], promo_tranches: [...], next_expires_at: "2027-12-27T00:00:00Z" }
// next_expires_at is when the first part of the balance expires. An account without
// credits answers with 0 and null.
function normalizeClaudeCredits(body) {
  const { amount_minor: minor, exponent } = body?.balance?.credits ?? {};
  const currency = body?.currency;
  if (
    !Number.isInteger(minor) || minor < 0 ||
    !Number.isInteger(exponent) || exponent < 0 || exponent > 6 ||
    !isCurrencyCode(currency)
  ) {
    throw new Error("Claude credits response has no readable balance");
  }
  const expiresAtMs = Date.parse(body.next_expires_at);
  return {
    balance: minor / 10 ** exponent,
    currency,
    ...(Number.isFinite(expiresAtMs) ? { expiresAt: Math.floor(expiresAtMs / 1000) } : {}),
  };
}

function isCurrencyCode(value) {
  return typeof value === "string" && /^[A-Z]{3}$/.test(value);
}

async function fetchClaudeFableUsage(accessToken, fetchImpl, requestTimeoutMs) {
  return normalizeClaudeFableUsage(await getClaudeJson(CLAUDE_USAGE_URL, "usage", accessToken, fetchImpl, requestTimeoutMs));
}

async function fetchClaudeCredits(organizationId, accessToken, fetchImpl, requestTimeoutMs) {
  const url = `${CLAUDE_ORGANIZATIONS_URL}/${organizationId}/prepaid/credits`;
  return normalizeClaudeCredits(await getClaudeJson(url, "credits", accessToken, fetchImpl, requestTimeoutMs));
}

async function getClaudeJson(url, name, accessToken, fetchImpl, requestTimeoutMs) {
  const response = await fetchImpl(url, {
    method: "GET",
    headers: { Authorization: `Bearer ${accessToken}` },
    signal: AbortSignal.timeout(requestTimeoutMs),
  });
  if (!response?.ok) {
    const status = Number(response?.status) || 0;
    const error = new Error(`Claude ${name} request failed (HTTP ${status || "unknown"})`);
    error.code = claudeHttpErrorCode(status);
    error.httpStatus = status || null;
    throw error;
  }
  const text = await response.text();
  if (text.length > MAX_CLAUDE_USAGE_RESPONSE_CHARS) {
    throw new Error(`Claude ${name} response exceeded the size limit`);
  }
  return JSON.parse(text);
}

function sanitizePublicSnapshot(snapshot) {
  if (!snapshot || snapshot.schemaVersion !== SCHEMA_VERSION) {
    throw new Error("Snapshot schema is invalid");
  }
  if (!new Set(["ok", "partial", "error"]).has(snapshot.status)) {
    throw new Error("Snapshot status is invalid");
  }

  const copyTimestamp = (value) =>
    typeof value === "string" && Number.isFinite(Date.parse(value)) ? value : undefined;
  const copyError = (value) =>
    typeof value === "string" && /^[a-z][a-z0-9_]{0,63}$/.test(value) ? value : undefined;
  const copyWindow = (value) => {
    if (!value || typeof value !== "object") return undefined;
    const result = {};
    if (Number.isFinite(value.usedPercent) && value.usedPercent >= 0 && value.usedPercent <= 100) {
      result.usedPercent = value.usedPercent;
    }
    if (Number.isFinite(value.resetsAt) && value.resetsAt >= 0) result.resetsAt = value.resetsAt;
    if (Number.isFinite(value.windowDurationMins) && value.windowDurationMins > 0) {
      result.windowDurationMins = value.windowDurationMins;
    }
    return Object.keys(result).length ? result : undefined;
  };
  // A provider's credits are a balance, and where the provider says so, the currency it
  // is in and when the first of it expires.
  const copyPublicCredits = (value) => {
    const { balance, currency, expiresAt } = value ?? {};
    if (!Number.isFinite(balance) || balance < 0 || balance > MAX_CREDIT_AMOUNT) return undefined;
    return {
      balance,
      ...(isCurrencyCode(currency) ? { currency } : {}),
      ...(Number.isFinite(expiresAt) && expiresAt > 0 ? { expiresAt } : {}),
    };
  };
  const copyProvider = (value) => {
    if (!value || typeof value !== "object") return undefined;
    const result = {};
    if (value.status === "ok" || value.status === "error") result.status = value.status;
    const fetchedAt = copyTimestamp(value.fetchedAt);
    const lastAttemptAt = copyTimestamp(value.lastAttemptAt);
    const error = copyError(value.error);
    const fiveHour = copyWindow(value.fiveHour);
    const weekly = copyWindow(value.weekly);
    const thirdPartyFiveHour = copyWindow(value.thirdParty?.fiveHour);
    const thirdPartyWeekly = copyWindow(value.thirdParty?.weekly);
    const fableWeekly = copyWindow(value.fable?.weekly);
    if (fetchedAt) result.fetchedAt = fetchedAt;
    if (lastAttemptAt) result.lastAttemptAt = lastAttemptAt;
    if (error) result.error = error;
    if (fiveHour) result.fiveHour = fiveHour;
    if (weekly) result.weekly = weekly;
    if (thirdPartyFiveHour || thirdPartyWeekly) {
      result.thirdParty = {
        ...(thirdPartyFiveHour ? { fiveHour: thirdPartyFiveHour } : {}),
        ...(thirdPartyWeekly ? { weekly: thirdPartyWeekly } : {}),
      };
    }
    if (fableWeekly) {
      const fableFetchedAt = copyTimestamp(value.fable?.fetchedAt);
      result.fable = { ...(fableFetchedAt ? { fetchedAt: fableFetchedAt } : {}), weekly: fableWeekly };
    }
    if (typeof value.planType === "string" && value.planType.length <= 64) {
      result.planType = value.planType;
    }
    const credits = copyPublicCredits(value.credits);
    if (credits) result.credits = credits;
    return result;
  };

  const result = { schemaVersion: SCHEMA_VERSION, status: snapshot.status };
  const fetchedAt = copyTimestamp(snapshot.fetchedAt);
  const lastAttemptAt = copyTimestamp(snapshot.lastAttemptAt);
  const error = copyError(snapshot.error);
  if (fetchedAt) result.fetchedAt = fetchedAt;
  if (lastAttemptAt) result.lastAttemptAt = lastAttemptAt;
  if (error) result.error = error;
  for (const providerName of PROVIDER_KEYS) {
    const provider = copyProvider(snapshot[providerName]);
    if (provider) result[providerName] = provider;
  }
  return result;
}

function claudeHttpErrorCode(status) {
  if (status === 401 || status === 403) return "claude_auth_failed";
  if (status === 429) return "claude_rate_limited";
  if (status >= 500) return "claude_service_unavailable";
  return "claude_request_failed";
}

function isTransientClaudeError(error) {
  const code = error?.code ?? error?.cause?.code;
  return (
    error?.name === "AbortError" ||
    error?.name === "TimeoutError" ||
    error?.name === "TypeError" ||
    TRANSIENT_CLAUDE_ERROR_CODES.has(code)
  );
}

// On macOS Claude Code keeps its login in the Keychain, not in a file. A file at
// the credentials path (CLAUDE_CREDENTIALS_PATH, --credentials) still comes first.
// The Keychain text is parsed here, away from callers, so that neither the failed
// command line nor a parse error quoting the secret reaches a diagnostic.
function readClaudeCredentials(
  credentialsPath,
  { platform = process.platform, existsSync = fs.existsSync, execFileSyncImpl = execFileSync } = {},
) {
  if (platform !== "darwin" || existsSync(credentialsPath)) {
    return { credentials: JSON.parse(fs.readFileSync(credentialsPath, "utf8")), source: credentialsPath };
  }
  const source = "the macOS Keychain";
  let text;
  try {
    text = execFileSyncImpl(
      "/usr/bin/security",
      ["find-generic-password", "-s", CLAUDE_KEYCHAIN_SERVICE, "-w"],
      { encoding: "utf8", timeout: 5_000, stdio: ["ignore", "pipe", "ignore"] },
    );
  } catch {
    throw new Error(`Claude Code credentials were not found in ${source}`);
  }
  try {
    return { credentials: JSON.parse(text), source };
  } catch {
    throw new Error(`Claude Code credentials in ${source} are not valid JSON`);
  }
}

function readClaudeAccessToken(credentialsPath, fetchImpl, credentialOptions) {
  const { credentials, source } = readClaudeCredentials(credentialsPath, credentialOptions);
  const accessToken = credentials?.claudeAiOauth?.accessToken;
  if (!accessToken) throw new Error(`Claude OAuth access token is missing from ${source}`);
  if (typeof fetchImpl !== "function") throw new Error("This Node.js runtime does not provide fetch");
  return accessToken;
}

async function fetchClaudeRateLimits({
  credentialsPath = resolveClaudeCredentialsPath(),
  fetchImpl = globalThis.fetch,
  requestTimeoutMs = DEFAULT_REQUEST_TIMEOUT_MS,
  claudeModel = process.env.CLAUDE_MODEL || DEFAULT_CLAUDE_MODEL,
  logPath,
  includeFable = true,
} = {}) {
  const accessToken = readClaudeAccessToken(credentialsPath, fetchImpl);

  // The Fable window is optional: a failure here never degrades the 5h/7d probe.
  // It is skipped while a fresh shared usage cache already supplies it.
  const fablePromise = !includeFable
    ? Promise.resolve(null)
    : fetchClaudeFableUsage(accessToken, fetchImpl, requestTimeoutMs).then(
        (fable) => (fable ? { ...fable, fetchedAt: new Date().toISOString() } : null),
        (error) => {
          logBridgeError({ logPath }, "claude_fable_unavailable", error, { provider: "claude" });
          return FABLE_UNAVAILABLE;
        },
      );
  const response = await fetchImpl(CLAUDE_API_URL, {
    method: "POST",
    headers: {
      Authorization: `Bearer ${accessToken}`,
      "Content-Type": "application/json",
      "anthropic-version": "2023-06-01",
    },
    body: JSON.stringify({
      model: claudeModel,
      max_tokens: 1,
      messages: [{ role: "user", content: "." }],
    }),
    signal: AbortSignal.timeout(requestTimeoutMs),
  });
  if (!response.ok) {
    const status = Number(response.status) || 0;
    const code = claudeHttpErrorCode(status);
    const error = new Error(`Claude API request failed (${code}, HTTP ${status || "unknown"})`);
    error.code = code;
    error.httpStatus = status || null;
    error.requestId = response.headers?.get("request-id") || null;
    throw error;
  }
  const usage = normalizeClaudeHeaders(response.headers);
  // As optional as the Fable window. It waits for the probe, which names the organization.
  const organizationId = response.headers.get("anthropic-organization-id") ?? "";
  const creditsPromise = !ORGANIZATION_ID.test(organizationId)
    ? Promise.resolve(null)
    : fetchClaudeCredits(organizationId, accessToken, fetchImpl, requestTimeoutMs).then(
        (credits) => ({ ...credits, fetchedAt: new Date().toISOString() }),
        (error) => {
          logBridgeError({ logPath }, "claude_credits_unavailable", error, { provider: "claude" });
          return CREDITS_UNAVAILABLE;
        },
      );
  const [fable, credits] = await Promise.all([fablePromise, creditsPromise]);
  return {
    ...usage,
    ...(fable === FABLE_UNAVAILABLE ? { [FABLE_UNAVAILABLE]: true } : fable ? { fable } : {}),
    ...(credits === CREDITS_UNAVAILABLE ? { [CREDITS_UNAVAILABLE]: true } : credits ? { credits } : {}),
  };
}

// A failed credits request keeps the last balance, but only for a day: the line that
// shows it does not say how old it is.
function retainClaudeCredits(usage, previousClaude, now = new Date()) {
  if (!usage?.[CREDITS_UNAVAILABLE]) return usage;
  const { [CREDITS_UNAVAILABLE]: _unavailable, ...rest } = usage;
  const credits = previousClaude?.credits;
  const kept = now.getTime() - Date.parse(credits?.fetchedAt) < CLAUDE_CREDITS_KEPT_MS;
  return kept ? { ...rest, credits } : rest;
}

function nextFableRetryDelayMs(previousDelayMs, baseMs = DEFAULT_POLL_MS) {
  const base = Math.min(Math.max(1_000, baseMs), FABLE_RETRY_MAX_MS);
  return Number.isFinite(previousDelayMs) && previousDelayMs > 0
    ? Math.min(Math.max(base, previousDelayMs * 2), FABLE_RETRY_MAX_MS)
    : base;
}

// A failed Fable request (often a 429 from the shared usage endpoint) keeps the
// last good window with its own fetchedAt so the renderer can mark it stale
// instead of dropping the row; a successful response without Fable clears it.
// The failure also records private retry state (_fableAttemptAt/_fableRetryDelayMs)
// that the sanitizer never publishes; a successful usage object carries none, so
// any later success clears it.
function retainClaudeFable(usage, previousClaude, retryBaseMs = DEFAULT_POLL_MS, now = new Date()) {
  if (!usage?.[FABLE_UNAVAILABLE]) return usage;
  const { [FABLE_UNAVAILABLE]: _unavailable, ...rest } = usage;
  const retained = {
    ...rest,
    _fableAttemptAt: now.toISOString(),
    _fableRetryDelayMs: nextFableRetryDelayMs(previousClaude?._fableRetryDelayMs, retryBaseMs),
  };
  const previousFable = previousClaude?.fable;
  if (!previousFable?.weekly) return retained;
  // Snapshots written before fable.fetchedAt existed fall back to Claude's own timestamp.
  const fetchedAt = previousFable.fetchedAt || previousClaude.fetchedAt;
  return { ...retained, fable: { ...previousFable, ...(fetchedAt ? { fetchedAt } : {}) } };
}

function fableRetryDue(claude, now = new Date()) {
  const delayMs = claude?._fableRetryDelayMs;
  if (claude?.status !== "ok" || !Number.isFinite(delayMs) || delayMs <= 0) return false;
  const attemptedAt = Date.parse(claude._fableAttemptAt);
  // Retries run on poll ticks; a second of slack keeps an early timer from
  // pushing a retry a whole tick past its delay.
  return !Number.isFinite(attemptedAt) || now.getTime() - attemptedAt + 1_000 >= delayMs;
}

// Retries only the Fable request between Claude probes. The Claude 5h/7d values,
// status, and timestamps are left untouched so the Claude cadence is unchanged.
async function refreshClaudeFable(
  {
    credentialsPath = resolveClaudeCredentialsPath(),
    fetchImpl = globalThis.fetch,
    requestTimeoutMs = DEFAULT_REQUEST_TIMEOUT_MS,
    pollMs = DEFAULT_POLL_MS,
    logPath,
  },
  previousClaude,
) {
  const { fable: _fable, _fableAttemptAt, _fableRetryDelayMs, ...claude } = previousClaude;
  let result;
  try {
    const accessToken = readClaudeAccessToken(credentialsPath, fetchImpl);
    const fable = await fetchClaudeFableUsage(accessToken, fetchImpl, requestTimeoutMs);
    result = fable ? { ...claude, fable: { ...fable, fetchedAt: new Date().toISOString() } } : claude;
  } catch (error) {
    logBridgeError({ logPath }, "claude_fable_unavailable", error, { provider: "claude" });
    result = { ...claude, [FABLE_UNAVAILABLE]: true };
  }
  return retainClaudeFable(result, previousClaude, pollMs);
}

// Reads another client's cached /api/oauth/usage response. The file's modification
// time stands for its fetch time, so the writer must replace it only after a
// successful request. Returns null when the cache is absent, oversized, or invalid.
function readSharedClaudeUsage(cachePath, now = new Date()) {
  if (!cachePath) return null;
  try {
    const stat = fs.statSync(cachePath);
    if (!stat.isFile() || stat.size > MAX_CLAUDE_USAGE_RESPONSE_CHARS) return null;
    const body = JSON.parse(fs.readFileSync(cachePath, "utf8"));
    if (!Array.isArray(body?.limits)) return null;
    // A clock or timestamp ahead of ours must not keep the cache fresh forever.
    const fetchedAt = new Date(Math.min(stat.mtimeMs, now.getTime())).toISOString();
    return { fetchedAt, fable: normalizeClaudeFableUsage(body) };
  } catch {
    return null;
  }
}

function sharedUsageFresh(shared, now = new Date()) {
  return Boolean(shared) && now.getTime() - Date.parse(shared.fetchedAt) < SHARED_USAGE_FRESH_MS;
}

// Takes the Fable window from the shared cache when it is newer than the bridge's own
// reading. A fresh cache is authoritative, including a response without Fable, and
// points the private retry state at the moment the cache turns stale, so the bridge
// resumes its own requests only after the other client stops refreshing it. A stale
// cache only replaces an older retained window and leaves the retry schedule alone.
function adoptSharedFable(claude, shared, now = new Date()) {
  if (!claude || !shared) return claude;
  const sharedMs = Date.parse(shared.fetchedAt);
  const ownMs = Date.parse(claude.fable?.fetchedAt);
  if (Number.isFinite(ownMs) && ownMs >= sharedMs) return claude;
  const sharedFable = shared.fable ? { fable: { ...shared.fable, fetchedAt: shared.fetchedAt } } : null;
  if (!sharedUsageFresh(shared, now)) {
    return claude.fable && sharedFable ? { ...claude, ...sharedFable } : claude;
  }
  const { fable: _fable, _fableAttemptAt, _fableRetryDelayMs, ...rest } = claude;
  return {
    ...rest,
    ...sharedFable,
    _fableAttemptAt: shared.fetchedAt,
    _fableRetryDelayMs: SHARED_USAGE_FRESH_MS,
  };
}

function kimiHttpErrorCode(status) {
  if (status === 401 || status === 403) return "kimi_auth_failed";
  if (status === 429) return "kimi_rate_limited";
  if (status >= 500) return "kimi_service_unavailable";
  return "kimi_request_failed";
}

function kimiRequestError(action, status) {
  const code = kimiHttpErrorCode(status);
  const error = new Error(`Kimi ${action} failed (${code}, HTTP ${status || "unknown"})`);
  error.code = code;
  error.httpStatus = status || null;
  return error;
}

function readKimiCredentials(credentialsPath) {
  let credentials;
  try {
    credentials = JSON.parse(fs.readFileSync(credentialsPath, "utf8"));
  } catch (error) {
    if (error?.code === "ENOENT") {
      const missing = new Error("Kimi credentials are not configured");
      missing.code = "kimi_not_configured";
      throw missing;
    }
    const invalid = new Error("Kimi credentials are not valid JSON");
    invalid.code = "kimi_auth_failed";
    throw invalid;
  }
  if (typeof credentials?.access_token !== "string" || !credentials.access_token) {
    const incomplete = new Error("Kimi credentials are missing an access token");
    incomplete.code = "kimi_auth_failed";
    throw incomplete;
  }
  return credentials;
}

function kimiTokenExpiryMs(credentials) {
  const value = credentials?.expires_at;
  if (typeof value === "number" && Number.isFinite(value)) {
    return value < 1e12 ? value * 1000 : value;
  }
  const parsed = Date.parse(value);
  return Number.isFinite(parsed) ? parsed : null;
}

function kimiTokenFresh(credentials, nowMs = Date.now()) {
  const expiryMs = kimiTokenExpiryMs(credentials);
  return expiryMs !== null && expiryMs - KIMI_TOKEN_REFRESH_SKEW_MS > nowMs;
}

function kimiClientId(accessToken) {
  try {
    const payload = JSON.parse(
      Buffer.from(String(accessToken).split(".")[1] || "", "base64url").toString("utf8"),
    );
    if (typeof payload?.client_id === "string" && payload.client_id) return payload.client_id;
  } catch {
    // Fall through to the pinned public client id.
  }
  return KIMI_FALLBACK_CLIENT_ID;
}

async function getKimiAccessToken({
  credentialsPath,
  fetchImpl,
  requestTimeoutMs = DEFAULT_REQUEST_TIMEOUT_MS,
} = {}) {
  // Re-read right before any refresh grant so a token rotation by the kimi CLI wins.
  const credentials = readKimiCredentials(credentialsPath);
  if (kimiTokenFresh(credentials)) return credentials.access_token;
  if (typeof credentials.refresh_token !== "string" || !credentials.refresh_token) {
    const error = new Error("Kimi credentials are missing a refresh token");
    error.code = "kimi_auth_failed";
    throw error;
  }

  const response = await fetchImpl(KIMI_TOKEN_URL, {
    method: "POST",
    // The auth server rejects JSON bodies with unsupported_grant_type; the
    // refresh grant must be form-encoded.
    headers: {
      "Content-Type": "application/x-www-form-urlencoded",
      Accept: "application/json",
    },
    body: new URLSearchParams({
      grant_type: "refresh_token",
      refresh_token: credentials.refresh_token,
      client_id: kimiClientId(credentials.access_token),
    }).toString(),
    signal: AbortSignal.timeout(requestTimeoutMs),
  });
  if (!response.ok) {
    const status = Number(response.status) || 0;
    const error = kimiRequestError("token refresh", status);
    // OAuth rejects a dead refresh token as 400 invalid_grant.
    if (status === 400) error.code = "kimi_auth_failed";
    throw error;
  }

  const body = await response.json().catch(() => null);
  if (typeof body?.access_token !== "string" || !body.access_token) {
    const error = new Error("Kimi token refresh returned no access token");
    error.code = "kimi_auth_failed";
    throw error;
  }
  const merged = {
    ...credentials,
    ...body,
    refresh_token:
      typeof body.refresh_token === "string" && body.refresh_token
        ? body.refresh_token
        : credentials.refresh_token,
  };
  if (body.expires_at === undefined && Number.isFinite(Number(body.expires_in))) {
    merged.expires_at = Math.floor(Date.now() / 1000) + Number(body.expires_in);
  }
  writeJsonAtomic(credentialsPath, merged);
  return merged.access_token;
}

async function requestKimiUsages(accessToken, fetchImpl, requestTimeoutMs) {
  const response = await fetchImpl(KIMI_USAGE_URL, {
    headers: { Authorization: `Bearer ${accessToken}`, Accept: "application/json" },
    signal: AbortSignal.timeout(requestTimeoutMs),
  });
  if (!response.ok) throw kimiRequestError("usage request", Number(response.status) || 0);
  return response.json();
}

async function fetchKimiUsage({
  credentialsPath = resolveKimiCredentialsPath(),
  fetchImpl = globalThis.fetch,
  requestTimeoutMs = DEFAULT_REQUEST_TIMEOUT_MS,
} = {}) {
  if (typeof fetchImpl !== "function") throw new Error("This Node.js runtime does not provide fetch");
  let accessToken = await getKimiAccessToken({ credentialsPath, fetchImpl, requestTimeoutMs });
  try {
    return await requestKimiUsages(accessToken, fetchImpl, requestTimeoutMs);
  } catch (error) {
    if (error?.code !== "kimi_auth_failed") throw error;
    // The kimi CLI may have rotated the token on disk; retry once with the
    // file's current token before spending our own refresh grant.
    const current = readKimiCredentials(credentialsPath).access_token;
    if (current !== accessToken) {
      try {
        return await requestKimiUsages(current, fetchImpl, requestTimeoutMs);
      } catch (retryError) {
        if (retryError?.code !== "kimi_auth_failed") throw retryError;
      }
    }
    accessToken = await getKimiAccessToken({ credentialsPath, fetchImpl, requestTimeoutMs });
    return requestKimiUsages(accessToken, fetchImpl, requestTimeoutMs);
  }
}

function kimiResetSeconds(value) {
  const parsed = Date.parse(value);
  return Number.isFinite(parsed) ? Math.floor(parsed / 1000) : null;
}

function clampPercent(value) {
  return Math.max(0, Math.min(100, value));
}

function normalizeKimiUsage(body) {
  const weeklyLimit = Number(body?.usage?.limit);
  const weeklyRemaining = Number(body?.usage?.remaining);
  if (!Number.isFinite(weeklyLimit) || weeklyLimit <= 0 || !Number.isFinite(weeklyRemaining)) {
    throw new Error("Kimi response is missing the weekly quota");
  }

  const fiveHourEntry = Array.isArray(body?.limits)
    ? body.limits.find(
        (entry) =>
          entry?.window?.timeUnit === "TIME_UNIT_MINUTE" && Number(entry?.window?.duration) === 300,
      )
    : null;
  const fiveHourUsed = Number(fiveHourEntry?.detail?.used);
  const fiveHourLimit = Number(fiveHourEntry?.detail?.limit);
  const fiveHourValid =
    Number.isFinite(fiveHourUsed) && Number.isFinite(fiveHourLimit) && fiveHourLimit > 0;

  return {
    fiveHour: {
      usedPercent: fiveHourValid
        ? clampPercent(Math.round((fiveHourUsed / fiveHourLimit) * 100))
        : 0,
      resetsAt: fiveHourValid ? kimiResetSeconds(fiveHourEntry?.detail?.resetTime) : null,
      windowDurationMins: FIVE_HOUR_MINS,
    },
    weekly: {
      usedPercent: clampPercent(Math.round((1 - weeklyRemaining / weeklyLimit) * 100)),
      resetsAt: kimiResetSeconds(body?.usage?.resetTime),
      windowDurationMins: WEEK_MINS,
    },
  };
}

function antigravityError(code, message, httpStatus = null) {
  const error = new Error(message);
  error.code = code;
  error.httpStatus = httpStatus;
  return error;
}

function resolvePowerShellExecutable(env = process.env, existsSyncImpl = fs.existsSync) {
  const programFiles =
    env.ProgramW6432 || env.PROGRAMW6432 || env.ProgramFiles || env.PROGRAMFILES;
  const installedPwsh = programFiles
    ? path.win32.join(programFiles, "PowerShell", "7", "pwsh.exe")
    : null;
  return installedPwsh && existsSyncImpl(installedPwsh) ? installedPwsh : "pwsh.exe";
}

function discoverAntigravityServers({
  env = process.env,
  spawnSyncImpl = spawnSync,
  existsSyncImpl = fs.existsSync,
} = {}) {
  if (process.platform !== "win32" && spawnSyncImpl === spawnSync) return [];

  const command = [
    "$ErrorActionPreference = 'Stop'",
    "$processes = @(Get-CimInstance Win32_Process -Filter \"Name='language_server.exe'\" | Where-Object {",
    "  $_.CommandLine -match '--override_ide_name\\s+antigravity(?:\\s|$)' -or",
    "  $_.CommandLine -match '--app_data_dir\\s+antigravity(?:\\s|$)'",
    "})",
    "$results = foreach ($process in $processes) {",
    "  $csrf = [regex]::Match($process.CommandLine, '--csrf_token\\s+([^\\s\"]+)')",
    "  if (-not $csrf.Success) { continue }",
    "  $extensionPort = [regex]::Match($process.CommandLine, '--extension_server_port\\s+(\\d+)')",
    "  $extensionCsrf = [regex]::Match($process.CommandLine, '--extension_server_csrf_token\\s+([^\\s\"]+)')",
    "  $ports = @(Get-NetTCPConnection -OwningProcess $process.ProcessId -State Listen -ErrorAction SilentlyContinue |",
    "    Where-Object { $_.LocalAddress -eq '127.0.0.1' } |",
    "    Select-Object -ExpandProperty LocalPort -Unique)",
    "  [pscustomobject]@{",
    "    pid = $process.ProcessId",
    "    csrfToken = $csrf.Groups[1].Value",
    "    ports = @($ports)",
    "    extensionServerPort = if ($extensionPort.Success) { [int]$extensionPort.Groups[1].Value } else { $null }",
    "    extensionServerCsrfToken = if ($extensionCsrf.Success) { $extensionCsrf.Groups[1].Value } else { $null }",
    "  }",
    "}",
    "ConvertTo-Json -InputObject @($results) -Compress -Depth 4",
  ].join("\n");
  const result = spawnSyncImpl(
    resolvePowerShellExecutable(env, existsSyncImpl),
    ["-NoLogo", "-NoProfile", "-NonInteractive", "-Command", command],
    { encoding: "utf8", timeout: 10_000, windowsHide: true, env },
  );
  if (result.error || result.status !== 0 || !String(result.stdout || "").trim()) return [];

  try {
    const parsed = JSON.parse(result.stdout);
    const candidates = Array.isArray(parsed) ? parsed : [parsed];
    return candidates
      .map((candidate) => ({
        pid: Number(candidate?.pid),
        csrfToken:
          typeof candidate?.csrfToken === "string" && candidate.csrfToken
            ? candidate.csrfToken
            : null,
        ports: [
          ...new Set(
            (Array.isArray(candidate?.ports) ? candidate.ports : [candidate?.ports])
              .map(Number)
              .filter((port) => Number.isInteger(port) && port > 0 && port <= 65_535),
          ),
        ],
        extensionServerPort: Number(candidate?.extensionServerPort) || null,
        extensionServerCsrfToken:
          typeof candidate?.extensionServerCsrfToken === "string" &&
          candidate.extensionServerCsrfToken
            ? candidate.extensionServerCsrfToken
            : null,
      }))
      .filter(
        (candidate) =>
          Number.isInteger(candidate.pid) &&
          candidate.pid > 0 &&
          candidate.csrfToken &&
          (candidate.ports.length || candidate.extensionServerPort),
      );
  } catch {
    return [];
  }
}

function requestAntigravityQuota({
  protocol = "https:",
  port,
  csrfToken,
  requestTimeoutMs = DEFAULT_REQUEST_TIMEOUT_MS,
} = {}) {
  if (protocol !== "https:" && protocol !== "http:") {
    return Promise.reject(antigravityError("antigravity_request_failed", "Invalid protocol"));
  }
  if (!Number.isInteger(port) || port <= 0 || port > 65_535) {
    return Promise.reject(antigravityError("antigravity_request_failed", "Invalid port"));
  }
  if (typeof csrfToken !== "string" || !csrfToken) {
    return Promise.reject(
      antigravityError("antigravity_auth_failed", "Antigravity CSRF token is unavailable"),
    );
  }

  const body = JSON.stringify({
    metadata: {
      ideName: "antigravity",
      extensionName: "antigravity",
      locale: "en",
      ideVersion: "unknown",
    },
  });
  const transport = protocol === "https:" ? https : http;
  return new Promise((resolve, reject) => {
    const request = transport.request(
      {
        protocol,
        hostname: "127.0.0.1",
        port,
        path: ANTIGRAVITY_QUOTA_PATH,
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "Content-Length": Buffer.byteLength(body),
          "Connect-Protocol-Version": "1",
          "X-Codeium-Csrf-Token": csrfToken,
        },
        ...(protocol === "https:" ? { rejectUnauthorized: false } : {}),
      },
      (response) => {
        let source = "";
        response.setEncoding("utf8");
        response.on("data", (chunk) => {
          source += chunk;
          if (source.length > MAX_ANTIGRAVITY_RESPONSE_CHARS) {
            request.destroy(
              antigravityError(
                "antigravity_response_too_large",
                "Antigravity quota response exceeded the size limit",
              ),
            );
          }
        });
        response.on("end", () => {
          const status = Number(response.statusCode) || 0;
          if (status !== 200) {
            const code =
              status === 401 || status === 403
                ? "antigravity_auth_failed"
                : status === 404
                  ? "antigravity_endpoint_unavailable"
                  : status >= 500
                    ? "antigravity_service_unavailable"
                    : "antigravity_request_failed";
            reject(
              antigravityError(
                code,
                `Antigravity quota request failed (HTTP ${status || "unknown"})`,
                status || null,
              ),
            );
            return;
          }
          try {
            resolve(JSON.parse(source));
          } catch {
            reject(
              antigravityError(
                "antigravity_response_invalid",
                "Antigravity quota response is not valid JSON",
              ),
            );
          }
        });
      },
    );
    request.setTimeout(requestTimeoutMs, () => {
      request.destroy(
        antigravityError("antigravity_request_timeout", "Antigravity quota request timed out"),
      );
    });
    request.on("error", reject);
    request.end(body);
  });
}

async function fetchAntigravityUsage({
  env = process.env,
  spawnSyncImpl = spawnSync,
  discoverImpl = discoverAntigravityServers,
  requestImpl = requestAntigravityQuota,
  requestTimeoutMs = DEFAULT_REQUEST_TIMEOUT_MS,
} = {}) {
  const candidates = discoverImpl({ env, spawnSyncImpl });
  if (!Array.isArray(candidates) || candidates.length === 0) {
    throw antigravityError(
      "antigravity_not_running",
      "Antigravity language server is not running",
    );
  }

  let lastError = null;
  for (const candidate of candidates) {
    for (const port of candidate.ports) {
      try {
        return await requestImpl({
          protocol: "https:",
          port,
          csrfToken: candidate.csrfToken,
          requestTimeoutMs,
        });
      } catch (error) {
        lastError = error;
      }
    }
    if (candidate.extensionServerPort) {
      try {
        return await requestImpl({
          protocol: "http:",
          port: candidate.extensionServerPort,
          csrfToken: candidate.extensionServerCsrfToken || candidate.csrfToken,
          requestTimeoutMs,
        });
      } catch (error) {
        lastError = error;
      }
    }
  }
  throw (
    lastError ||
    antigravityError("antigravity_unavailable", "Antigravity quota API is unavailable")
  );
}

function antigravityResetSeconds(value) {
  const parsed = Date.parse(value);
  return Number.isFinite(parsed) ? Math.floor(parsed / 1000) : null;
}

function normalizeAntigravityBucket(bucket, windowDurationMins) {
  const remaining = Number(bucket?.remainingFraction ?? bucket?.remaining?.remainingFraction);
  if (!Number.isFinite(remaining)) return null;
  return {
    usedPercent: clampPercent(Math.round((1 - remaining) * 100)),
    resetsAt: antigravityResetSeconds(bucket?.resetTime ?? bucket?.remaining?.resetTime),
    windowDurationMins,
  };
}

function normalizeAntigravityPool(groups, bucketPrefix) {
  const buckets = groups.flatMap((group) => (Array.isArray(group?.buckets) ? group.buckets : []));
  const fiveHour = normalizeAntigravityBucket(
    buckets.find((bucket) => bucket?.bucketId === `${bucketPrefix}-5h`),
    FIVE_HOUR_MINS,
  );
  const weekly = normalizeAntigravityBucket(
    buckets.find((bucket) => bucket?.bucketId === `${bucketPrefix}-weekly`),
    WEEK_MINS,
  );
  if (!fiveHour && !weekly) return null;
  return {
    ...(fiveHour ? { fiveHour } : {}),
    ...(weekly ? { weekly } : {}),
  };
}

function normalizeAntigravityUsage(body) {
  const groups = Array.isArray(body?.response?.groups) ? body.response.groups : [];
  const gemini = normalizeAntigravityPool(groups, "gemini");
  if (!gemini) throw new Error("Antigravity response is missing Gemini quota buckets");
  const thirdParty = normalizeAntigravityPool(groups, "3p");
  return {
    ...gemini,
    ...(thirdParty ? { thirdParty } : {}),
  };
}
function startSnapshotServer({
  outputPath,
  host = DEFAULT_SNAPSHOT_HOST,
  port = DEFAULT_SNAPSHOT_PORT,
} = {}) {
  if (host !== DEFAULT_SNAPSHOT_HOST) {
    throw new Error(`Snapshot server host must remain ${DEFAULT_SNAPSHOT_HOST}`);
  }

  const server = http.createServer((request, response) => {
    response.setHeader("Cache-Control", "no-store");
    response.setHeader("Content-Type", "application/json; charset=utf-8");
    response.setHeader("X-Content-Type-Options", "nosniff");

    const localAuthority = `${host}:${server.address().port}`;
    const localOrigin = `http://${localAuthority}`;
    if (request.headers.host !== localAuthority) {
      response.writeHead(403);
      response.end('{"error":"host not allowed"}\n');
      return;
    }
    const origin = request.headers.origin;
    if (origin && origin !== ALLOWED_RENDERER_ORIGIN && origin !== localOrigin) {
      response.writeHead(403);
      response.end('{"error":"origin not allowed"}\n');
      return;
    }
    if (origin) {
      response.setHeader("Access-Control-Allow-Origin", origin);
      response.setHeader("Vary", "Origin");
    }

    const staticAssets = {
      "/monitor": ["index.html", "text/html; charset=utf-8"],
      "/monitor/": ["index.html", "text/html; charset=utf-8"],
      "/monitor/monitor.css": ["monitor.css", "text/css; charset=utf-8"],
      "/monitor/model.js": ["model.js", "text/javascript; charset=utf-8"],
      "/monitor/monitor.js": ["monitor.js", "text/javascript; charset=utf-8"],
      "/monitor/tray": ["tray.html", "text/html; charset=utf-8"],
      "/monitor/tray.css": ["tray.css", "text/css; charset=utf-8"],
      "/monitor/tray.js": ["tray.js", "text/javascript; charset=utf-8"],
      "/monitor/fonts/Lexend.ttf": ["fonts/Lexend.ttf", "font/ttf"],
    };
    const asset = Object.hasOwn(staticAssets, request.url) && staticAssets[request.url];
    if (request.method === "GET" && asset) {
      response.setHeader("Content-Type", asset[1]);
      response.setHeader("Content-Security-Policy", "default-src 'self'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src 'self'; object-src 'none'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'");
      response.setHeader("Referrer-Policy", "no-referrer");
      try {
        response.end(fs.readFileSync(path.join(__dirname, "monitor", asset[0])));
      } catch {
        response.writeHead(503);
        response.end("Monitor assets unavailable");
      }
      return;
    }
    if (request.method !== "GET" || request.url !== "/usage.json") {
      response.writeHead(404);
      response.end('{"error":"not found"}\n');
      return;
    }

    try {
      const snapshot = sanitizePublicSnapshot(JSON.parse(fs.readFileSync(outputPath, "utf8")));
      response.writeHead(200);
      response.end(`${JSON.stringify(snapshot)}\n`);
    } catch {
      response.writeHead(503);
      response.end('{"error":"snapshot unavailable"}\n');
    }
  });

  return new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(port, host, () => {
      server.off("error", reject);
      resolve(server);
    });
  });
}

function closeServer(server) {
  if (!server) return Promise.resolve();
  return new Promise((resolve, reject) => {
    server.close((error) => (error ? reject(error) : resolve()));
  });
}

function resolveCodexLaunch({
  env = process.env,
  execPath = process.execPath,
  existsSync = fs.existsSync,
  platform = process.platform,
} = {}) {
  const configured = env.CODEX_COMMAND;
  if (configured) {
    if (/\.ps1$/i.test(configured)) {
      return {
        command: "pwsh.exe",
        args: ["-NoLogo", "-NoProfile", "-File", configured, "app-server", "--stdio"],
      };
    }
    if (/\.js$/i.test(configured)) {
      return { command: execPath, args: [configured, "app-server", "--stdio"] };
    }
    return {
      command: configured,
      args: ["app-server", "--stdio"],
      shell: platform === "win32" && /\.(cmd|bat)$/i.test(configured),
    };
  }

  if (platform === "win32" && env.APPDATA) {
    const npmEntrypoint = path.join(
      env.APPDATA,
      "npm",
      "node_modules",
      "@openai",
      "codex",
      "bin",
      "codex.js",
    );
    if (existsSync(npmEntrypoint)) {
      return {
        command: execPath,
        args: [npmEntrypoint, "app-server", "--stdio"],
      };
    }
  }

  return {
    command: platform === "win32" ? "codex.exe" : "codex",
    args: ["app-server", "--stdio"],
  };
}

function copyWindow(window) {
  if (!window || typeof window.usedPercent !== "number") return null;
  return {
    usedPercent: window.usedPercent,
    windowDurationMins:
      typeof window.windowDurationMins === "number" ? window.windowDurationMins : null,
    resetsAt: typeof window.resetsAt === "number" ? window.resetsAt : null,
  };
}

// Credits are spent once a limit is reached. The app-server reports the balance as
// a decimal string and nothing about when the credits expire; unlimited credits have
// nothing to count.
function readCreditBalance(credits) {
  if (!credits || credits.unlimited === true) return null;
  const text = typeof credits.balance === "string" ? credits.balance.trim() : "";
  const balance = text ? Number(text) : NaN;
  return Number.isFinite(balance) && balance >= 0 && balance <= MAX_CREDIT_AMOUNT ? { balance } : null;
}

function normalizeRateLimits(result) {
  const buckets = result?.rateLimitsByLimitId;
  const codexBucket = buckets?.codex || result?.rateLimits;
  if (!codexBucket || (codexBucket.limitId && codexBucket.limitId !== "codex")) {
    throw new Error("Codex rate-limit bucket is missing from app-server response");
  }

  const windows = [copyWindow(codexBucket.primary), copyWindow(codexBucket.secondary)].filter(Boolean);
  const findWindow = (durationMins) =>
    windows.find((window) => window.windowDurationMins === durationMins) || null;

  const additionalBuckets = buckets
    ? Object.entries(buckets)
        .filter(([limitId]) => limitId !== "codex")
        .map(([limitId, bucket]) => ({
          limitId,
          limitName: bucket?.limitName || null,
        }))
    : [];
  const fiveHour = findWindow(FIVE_HOUR_MINS);
  const weekly = findWindow(WEEK_MINS);
  if (!fiveHour && !weekly) {
    throw new Error("Codex response has no recognized 5-hour or weekly window");
  }

  const credits = readCreditBalance(codexBucket.credits);
  return {
    limitId: codexBucket.limitId || "codex",
    planType: codexBucket.planType || null,
    fiveHour,
    weekly,
    ...(credits ? { credits } : {}),
    additionalBuckets,
  };
}

function writeJsonAtomic(outputPath, value) {
  const dir = path.dirname(outputPath);
  const tempPath = `${outputPath}.${process.pid}.${Date.now()}.tmp`;
  fs.mkdirSync(dir, { recursive: true });
  try {
    fs.writeFileSync(tempPath, `${JSON.stringify(value, null, 2)}\n`, "utf8");
    fs.renameSync(tempPath, outputPath);
  } catch (error) {
    fs.rmSync(tempPath, { force: true });
    throw error;
  }
}

function errorMessage(error, homeDir = os.homedir()) {
  let message = String(error?.message || error || "Unknown error");
  for (const homePath of new Set([homeDir, homeDir?.replaceAll("\\", "/")])) {
    if (homePath) message = message.replaceAll(homePath, "%USERPROFILE%");
  }
  return message.replace(/[\r\n]+/g, " ").slice(0, 500);
}

function diagnosticMessage(error, homeDir = os.homedir()) {
  return errorMessage(error, homeDir)
    .replace(/(authorization\s*[:=]?\s*bearer\s+)[^\s,;]+/gi, "$1[REDACTED]")
    .replace(/\bbearer\s+[^\s,;]+/gi, "Bearer [REDACTED]")
    .replace(
      /(["']?(?:access[_-]?token|refresh[_-]?token|id[_-]?token|api[_-]?key|password|secret|token)["']?\s*[:=]\s*)["']?[^"',;\s}\]]+["']?/gi,
      '$1"[REDACTED]"',
    )
    .replace(/(?:AKIA|ghp_|github_pat_|sk-ant-|sk-proj-|xox[baprs]-)[A-Za-z0-9_-]{8,}/g, "[REDACTED]")
    .replace(/\beyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\b/g, "[REDACTED]")
    .replace(/(["'])(?:[A-Za-z]:[\\/]|\\\\)[^"'`\r\n]+\1/g, "%REDACTED_PATH%")
    .replace(
      /(?:\b[A-Za-z]:[\\/]|\\\\)(?:(?!\s+(?:and|at|because|from|in|on|to|while|with)\b|[,;"'`\r\n]).)+/gi,
      "%REDACTED_PATH%",
    )
    .slice(0, 500);
}

function writeDiagnostic(
  logPath,
  event,
  error,
  context = {},
  { maxBytes = DEFAULT_LOG_BYTES, now = new Date() } = {},
) {
  if (!logPath) return false;
  try {
    const safeContext = Object.fromEntries(
      Object.entries(context).map(([key, value]) => [
        key,
        typeof value === "string" ? diagnosticMessage(value) : value,
      ]),
    );
    const record = {
      timestamp: now.toISOString(),
      event,
      ...safeContext,
      ...(error?.code ? { errorCode: error.code } : {}),
      ...(error?.httpStatus ? { httpStatus: error.httpStatus } : {}),
      ...(error?.requestId ? { requestId: diagnosticMessage(error.requestId) } : {}),
      ...(Number.isInteger(error?.codexStderrBytes)
        ? { codexStderrBytes: error.codexStderrBytes }
        : {}),
      ...(typeof error?.codexStderrTruncated === "boolean"
        ? { codexStderrTruncated: error.codexStderrTruncated }
        : {}),
      message: diagnosticMessage(error),
    };
    const line = `${JSON.stringify(record)}\n`;
    const lineBytes = Buffer.byteLength(line);
    if (lineBytes > maxBytes) return false;

    fs.mkdirSync(path.dirname(logPath), { recursive: true });
    const currentBytes = fs.existsSync(logPath) ? fs.statSync(logPath).size : 0;
    if (currentBytes + lineBytes > maxBytes) {
      const backupPath = `${logPath}.1`;
      fs.rmSync(backupPath, { force: true });
      fs.renameSync(logPath, backupPath);
    }
    fs.appendFileSync(logPath, line, "utf8");
    return true;
  } catch {
    return false;
  }
}

// A provider that stays down fails the same way on every poll, and a bounded log
// then holds nothing else. An identical failure (same event, provider, code, and
// message) is written at most once per REPEATED_LOG_INTERVAL_MS; the next line for
// that event and provider carries how many were skipped in between as `repeated`.
// The record is kept in memory per log file, so every caller writing to that file
// is covered, whatever options object it holds.
const logRepeats = new Map();
function logBridgeError(options, event, error, context = {}, now = new Date()) {
  const logPath = options?.logPath;
  if (!logPath) return;
  const key = `${logPath}\n${event}\n${context.provider ?? ""}`;
  const signature = JSON.stringify([error?.code ?? null, error?.httpStatus ?? null, diagnosticMessage(error)]);
  const last = logRepeats.get(key);
  if (last?.signature === signature && now.getTime() - last.loggedAt < REPEATED_LOG_INTERVAL_MS) {
    last.skipped += 1;
    return;
  }
  const written = writeDiagnostic(logPath, event, error, last?.skipped ? { ...context, repeated: last.skipped } : context, { now });
  // A line that could not be written is not remembered, so the next failure tries again.
  if (written) logRepeats.set(key, { signature, loggedAt: now.getTime(), skipped: 0 });
}

// A provider that answers again ends its run of failures: the count skipped since
// the last line is written out as provider_recovered, and its next failure is
// logged afresh even when it is the same one.
function logProviderRecovered(options, provider, now = new Date()) {
  const logPath = options?.logPath;
  const key = `${logPath}\nprovider_refresh_failed\n${provider}`;
  const last = logPath ? logRepeats.get(key) : undefined;
  if (!last) return;
  logRepeats.delete(key);
  if (last.skipped) {
    writeDiagnostic(logPath, "provider_recovered", "Provider answered again", { provider, repeated: last.skipped }, { now });
  }
}

class JsonRpcConnection {
  constructor(child, requestTimeoutMs, maxBufferChars = MAX_CODEX_JSONL_CHARS) {
    this.child = child;
    this.requestTimeoutMs = requestTimeoutMs;
    this.nextId = 1;
    this.pending = new Map();
    this.buffer = "";
    this.closedError = null;
    this.maxBufferChars = maxBufferChars;

    child.stdout.setEncoding("utf8");
    child.stdout.on("data", (chunk) => this.handleData(chunk));
    child.on("error", (error) => this.closeWithError(error));
    child.on("exit", (code, signal) => {
      this.closeWithError(
        new Error(`Codex app-server exited (code=${code ?? "null"}, signal=${signal || "none"})`),
      );
    });
  }

  handleData(chunk) {
    this.buffer += chunk;
    while (true) {
      const newline = this.buffer.indexOf("\n");
      if (newline < 0) {
        if (this.buffer.length > this.maxBufferChars) this.closeOversizedRecord();
        return;
      }
      if (newline > this.maxBufferChars) {
        this.closeOversizedRecord();
        return;
      }
      const line = this.buffer.slice(0, newline).trim();
      this.buffer = this.buffer.slice(newline + 1);
      if (!line) continue;

      let message;
      try {
        message = JSON.parse(line);
      } catch {
        continue;
      }

      if (Object.prototype.hasOwnProperty.call(message, "id")) {
        const pending = this.pending.get(message.id);
        if (!pending) continue;
        clearTimeout(pending.timer);
        this.pending.delete(message.id);
        if (message.error) {
          pending.reject(new Error(message.error.message || JSON.stringify(message.error)));
        } else {
          pending.resolve(message.result);
        }
      }
    }
  }

  closeOversizedRecord() {
    this.buffer = "";
    const error = new Error("Codex app-server emitted an oversized JSONL record");
    error.code = "codex_jsonl_too_large";
    this.closeWithError(error);
  }

  closeWithError(error) {
    if (this.closedError) return;
    this.closedError = error;
    for (const pending of this.pending.values()) {
      clearTimeout(pending.timer);
      pending.reject(error);
    }
    this.pending.clear();
  }

  send(message) {
    if (this.closedError) throw this.closedError;
    this.child.stdin.write(`${JSON.stringify(message)}\n`);
  }

  notify(method, params) {
    this.send(params === undefined ? { method } : { method, params });
  }

  request(method, params) {
    const id = this.nextId++;
    const message = params === undefined ? { id, method } : { id, method, params };
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(`${method} timed out after ${this.requestTimeoutMs}ms`));
      }, this.requestTimeoutMs);
      this.pending.set(id, { resolve, reject, timer });
      try {
        this.send(message);
      } catch (error) {
        clearTimeout(timer);
        this.pending.delete(id);
        reject(error);
      }
    });
  }
}

function terminateChildProcess(
  child,
  { platform = process.platform, tree = false, spawnSyncImpl = spawnSync } = {},
) {
  if (!child || child.killed) return;
  if (platform === "win32" && tree && Number.isInteger(child.pid) && child.pid > 0) {
    const result = spawnSyncImpl(
      "taskkill.exe",
      ["/PID", String(child.pid), "/T", "/F"],
      { stdio: "ignore", windowsHide: true },
    );
    if (result.status === 0) return;
  }
  child.kill();
}

class CodexAppServer {
  constructor({ env = process.env, requestTimeoutMs = DEFAULT_REQUEST_TIMEOUT_MS } = {}) {
    this.env = env;
    this.requestTimeoutMs = requestTimeoutMs;
    this.child = null;
    this.rpc = null;
    this.stderrBuffer = "";
    this.stderrTruncated = false;
    this.killProcessTree = false;
  }

  async start() {
    const launch = resolveCodexLaunch({ env: this.env });
    this.killProcessTree = Boolean(launch.shell);
    this.child = spawn(launch.command, launch.args, {
      env: this.env,
      shell: launch.shell || false,
      stdio: ["pipe", "pipe", "pipe"],
      windowsHide: true,
    });
    this.child.stderr.setEncoding("utf8");
    this.child.stderr.on("data", (chunk) => {
      const combined = `${this.stderrBuffer}${chunk}`;
      if (combined.length > MAX_CODEX_STDERR_CHARS) this.stderrTruncated = true;
      this.stderrBuffer = combined.slice(-MAX_CODEX_STDERR_CHARS);
    });
    this.rpc = new JsonRpcConnection(this.child, this.requestTimeoutMs);

    await this.rpc.request("initialize", {
      clientInfo: {
        name: "claude_usage_hwinfo_bridge",
        title: "Claude Usage HWiNFO Bridge",
        version: "1.0.0",
      },
    });
    this.rpc.notify("initialized", {});
  }

  readRateLimits() {
    return this.rpc.request("account/rateLimits/read");
  }

  withDiagnostics(error) {
    if (!this.stderrBuffer) return error;
    const enriched = new Error(errorMessage(error));
    for (const property of ["code", "httpStatus", "requestId"]) {
      if (error?.[property] !== undefined) enriched[property] = error[property];
    }
    enriched.codexStderrBytes = Buffer.byteLength(this.stderrBuffer);
    enriched.codexStderrTruncated = this.stderrTruncated;
    return enriched;
  }

  close() {
    if (!this.child) return;
    terminateChildProcess(this.child, { tree: this.killProcessTree });
    this.child = null;
  }
}

function successSnapshot(result, now = new Date(), claude = null) {
  const fetchedAt = now.toISOString();
  return {
    schemaVersion: SCHEMA_VERSION,
    status: "ok",
    fetchedAt,
    ...(claude ? { claude: successfulProviderSnapshot(claude, fetchedAt) } : {}),
    codex: successfulProviderSnapshot(normalizeRateLimits(result), fetchedAt),
  };
}

function successfulProviderSnapshot(provider, fetchedAt) {
  return {
    ...provider,
    status: "ok",
    fetchedAt,
  };
}

function failedProviderSnapshot(
  previous,
  fallbackFetchedAt,
  lastAttemptAt,
  publicError,
  { preserveHealthy = false, retryDelayMs = null } = {},
) {
  const snapshot = {
    ...(previous || {}),
    ...(previous?.fetchedAt || fallbackFetchedAt
      ? { fetchedAt: previous?.fetchedAt || fallbackFetchedAt }
      : {}),
    status: preserveHealthy ? "ok" : "error",
    lastAttemptAt,
  };
  if (preserveHealthy) delete snapshot.error;
  else snapshot.error = publicError;
  if (Number.isFinite(retryDelayMs) && retryDelayMs > 0) {
    snapshot._retryDelayMs = retryDelayMs;
  } else {
    delete snapshot._retryDelayMs;
  }
  return snapshot;
}

function failureSnapshot(
  previous,
  now = new Date(),
  publicError = "bridge_unavailable",
  failedProvider = null,
) {
  const lastAttemptAt = now.toISOString();
  if (failedProvider) {
    const otherKeys = PROVIDER_KEYS.filter((key) => key !== failedProvider && previous?.[key]);
    const anyHealthy = otherKeys.some(
      (key) => !previous[key].status || previous[key].status === "ok",
    );
    const snapshot = {
      schemaVersion: SCHEMA_VERSION,
      ...(previous?.fetchedAt ? { fetchedAt: previous.fetchedAt } : {}),
      status: anyHealthy ? "partial" : "error",
      lastAttemptAt,
      error: publicError,
    };
    for (const key of otherKeys) snapshot[key] = previous[key];
    snapshot[failedProvider] = failedProviderSnapshot(
      previous?.[failedProvider],
      previous?.fetchedAt,
      lastAttemptAt,
      publicError,
    );
    return snapshot;
  }

  const retainedKeys = PROVIDER_KEYS.filter((key) => previous?.[key]);
  const retainedData = {};
  if (retainedKeys.length) {
    retainedData.fetchedAt = previous.fetchedAt;
    for (const key of retainedKeys) {
      retainedData[key] = failedProviderSnapshot(
        previous[key],
        previous.fetchedAt,
        lastAttemptAt,
        publicError,
      );
    }
  }
  return {
    schemaVersion: SCHEMA_VERSION,
    ...retainedData,
    status: "error",
    lastAttemptAt,
    error: publicError,
  };
}

function partialSnapshot(previous, results, now = new Date(), claudeFailureOptions = {}) {
  const lastAttemptAt = now.toISOString();
  const providers = {};
  const failedProviders = [];
  let healthyCount = 0;

  for (const key of PROVIDER_KEYS) {
    const result = results[key];
    if (!result) continue;
    if (result.status === "fulfilled" && result.value?.[SKIPPED_PROVIDER]) continue;
    const preserved = result.status === "fulfilled" ? result.value?.[PRESERVED_PROVIDER] : null;
    let providerSnapshot;
    if (preserved) {
      providerSnapshot = preserved;
    } else if (result.status === "fulfilled") {
      providerSnapshot = successfulProviderSnapshot(result.value, lastAttemptAt);
    } else {
      providerSnapshot = failedProviderSnapshot(
        previous?.[key],
        previous?.fetchedAt,
        lastAttemptAt,
        `${key}_unavailable`,
        key === "claude" ? claudeFailureOptions : {},
      );
    }
    providers[key] = providerSnapshot;
    if (providerSnapshot.status === "ok") healthyCount += 1;
    else failedProviders.push(key);
  }

  let status = "error";
  let publicError = "bridge_unavailable";
  if (Object.keys(providers).length > 0 && failedProviders.length === 0) {
    status = "ok";
    publicError = null;
  } else if (healthyCount > 0) {
    status = "partial";
    publicError = `${failedProviders[0]}_unavailable`;
  }
  const fetchedAt = healthyCount > 0 ? lastAttemptAt : previous?.fetchedAt;
  const snapshot = {
    schemaVersion: SCHEMA_VERSION,
    status,
    ...(fetchedAt ? { fetchedAt } : {}),
    ...providers,
  };
  if (status !== "ok") {
    snapshot.lastAttemptAt = lastAttemptAt;
    snapshot.error = publicError;
  }
  return snapshot;
}

function shouldRestartCodex(snapshot) {
  return snapshot?.codex?.status === "error";
}

function readPreviousSnapshot(outputPath) {
  try {
    const parsed = JSON.parse(fs.readFileSync(outputPath, "utf8"));
    return parsed?.schemaVersion === SCHEMA_VERSION ? parsed : null;
  } catch {
    return null;
  }
}

async function runOnce(options) {
  const server = new CodexAppServer(options);
  try {
    await server.start();
    return await refreshSnapshot(server, options);
  } catch (error) {
    throw server.withDiagnostics(error);
  } finally {
    server.close();
  }
}

async function refreshProviders(
  readCodex,
  options,
  previous,
  allowPartialFailure,
  enrichCodexError = (error) => error,
  preserveClaude = false,
  preserveAntigravity = false,
) {
  // Kimi is only polled when a credentials path is configured; a missing file
  // disables the provider silently instead of degrading the global status.
  // While Kimi keeps failing it is asked again on a doubling delay instead of on
  // every poll: each attempt may rotate the OAuth token that a running Kimi CLI
  // rotates too, and an inactive subscription fails the same way for weeks. The
  // last snapshot is carried forward in between. The delay lives on the options
  // object, so a restarted bridge asks once straight away.
  const kimiHeld = Boolean(previous?.kimi) && Date.now() < (options?._kimiRetry?.at ?? 0);
  const kimiTask = !options?.kimiCredentialsPath
    ? Promise.resolve({ [SKIPPED_PROVIDER]: true })
    : kimiHeld
      ? Promise.resolve({ [PRESERVED_PROVIDER]: previous.kimi })
      : Promise.resolve()
          .then(() =>
            fetchKimiUsage({
              credentialsPath: options.kimiCredentialsPath,
              fetchImpl: options.kimiFetchImpl,
              requestTimeoutMs: options.requestTimeoutMs,
            }),
          )
          .then(normalizeKimiUsage)
          .then(
            (usage) => {
              delete options._kimiRetry;
              return usage;
            },
            (error) => {
              if (error?.code === "kimi_not_configured") {
                if (!options._kimiDisabledLogged) {
                  options._kimiDisabledLogged = true;
                  logBridgeError(options, "kimi_provider_disabled", error, { provider: "kimi" });
                }
                delete options._kimiRetry;
                return { [SKIPPED_PROVIDER]: true };
              }
              const delayMs = nextKimiRetryDelayMs(options._kimiRetry?.delayMs, options.pollMs);
              // A second short of the delay, so a poll landing right on it still asks.
              options._kimiRetry = { delayMs, at: Date.now() + delayMs - 1_000 };
              throw error;
            },
          );
  const antigravityTask = !options?.antigravityEnabled
    ? Promise.resolve({ [SKIPPED_PROVIDER]: true })
    : preserveAntigravity
      ? Promise.resolve({ [PRESERVED_PROVIDER]: previous?.antigravity })
      : Promise.resolve()
          .then(() =>
            (options.antigravityFetchImpl || fetchAntigravityUsage)({
              env: options.env,
              spawnSyncImpl: options.antigravitySpawnSyncImpl,
              requestImpl: options.antigravityRequestImpl,
              requestTimeoutMs: options.requestTimeoutMs,
            }),
          )
          .then(normalizeAntigravityUsage)
          .catch((error) => {
            if (error?.code === "antigravity_not_running" && !previous?.antigravity) {
              if (!options._antigravityDisabledLogged) {
                options._antigravityDisabledLogged = true;
                logBridgeError(options, "antigravity_provider_disabled", error, {
                  provider: "antigravity",
                });
              }
              return { [SKIPPED_PROVIDER]: true };
            }
            throw error;
          });
  // Read every tick: a local file read costs nothing against the usage rate limit.
  const sharedUsage = readSharedClaudeUsage(options?.claudeUsageCachePath);
  const ownFableRequest = !sharedUsageFresh(sharedUsage);
  const [codexResult, claudeResult, kimiResult, antigravityResult] = await Promise.allSettled([
    Promise.resolve().then(readCodex).then(normalizeRateLimits),
    preserveClaude
      ? (ownFableRequest && fableRetryDue(previous?.claude)
          ? refreshClaudeFable(options, previous.claude)
          : Promise.resolve(previous?.claude)
        ).then((claude) => ({ [PRESERVED_PROVIDER]: adoptSharedFable(claude, sharedUsage) }))
      : fetchClaudeRateLimits({ ...options, includeFable: ownFableRequest }).then((usage) =>
          adoptSharedFable(
            retainClaudeFable(
              retainClaudeCredits(usage, previous?.claude),
              previous?.claude,
              options.pollMs ?? DEFAULT_POLL_MS,
            ),
            sharedUsage,
          ),
        ),
    kimiTask,
    antigravityTask,
  ]);
  const finalCodexResult =
    codexResult.status === "rejected"
      ? { status: "rejected", reason: enrichCodexError(codexResult.reason) }
      : codexResult;
  if (!allowPartialFailure) {
    if (finalCodexResult.status === "rejected") throw finalCodexResult.reason;
    if (claudeResult.status === "rejected") throw claudeResult.reason;
    if (kimiResult.status === "rejected") throw kimiResult.reason;
    if (antigravityResult.status === "rejected") throw antigravityResult.reason;
  }
  for (const [provider, result] of [
    ["codex", finalCodexResult],
    ["claude", claudeResult],
    ["kimi", kimiResult],
    ["antigravity", antigravityResult],
  ]) {
    const answered =
      result.status === "fulfilled" && !result.value?.[PRESERVED_PROVIDER] && !result.value?.[SKIPPED_PROVIDER];
    if (answered) logProviderRecovered(options, provider);
  }
  if (finalCodexResult.status === "rejected") {
    logBridgeError(options, "provider_refresh_failed", finalCodexResult.reason, {
      provider: "codex",
    });
  }
  if (claudeResult.status === "rejected") {
    logBridgeError(options, "provider_refresh_failed", claudeResult.reason, { provider: "claude" });
  }
  if (kimiResult.status === "rejected") {
    logBridgeError(options, "provider_refresh_failed", kimiResult.reason, { provider: "kimi" });
  }
  if (antigravityResult.status === "rejected") {
    logBridgeError(options, "provider_refresh_failed", antigravityResult.reason, {
      provider: "antigravity",
    });
  }
  let claudeFailureOptions;
  if (claudeResult.status === "rejected" && isTransientClaudeError(claudeResult.reason)) {
    const normalPollMs = options.claudePollMs ?? DEFAULT_CLAUDE_POLL_MS;
    const baseRetryMs = Math.min(options.pollMs ?? DEFAULT_POLL_MS, normalPollMs);
    const previousRetryMs = previous?.claude?._retryDelayMs;
    const retryDelayMs = Number.isFinite(previousRetryMs)
      ? Math.min(Math.max(baseRetryMs, previousRetryMs * 2), normalPollMs)
      : baseRetryMs;
    claudeFailureOptions = {
      preserveHealthy: previous?.claude?.status === "ok" && Boolean(previous.claude.fetchedAt),
      retryDelayMs,
    };
  }
  const snapshot = partialSnapshot(
    previous,
    {
      codex: finalCodexResult,
      claude: claudeResult,
      kimi: kimiResult,
      antigravity: antigravityResult,
    },
    new Date(),
    claudeFailureOptions,
  );
  writeJsonAtomic(options.outputPath, snapshot);
  return snapshot;
}

async function refreshSnapshot(server, options, previous = null, allowPartialFailure = false) {
  const now = new Date();
  const preserveClaude = !providerRefreshDue(
    previous?.claude,
    now,
    options.claudePollMs ?? DEFAULT_CLAUDE_POLL_MS,
  );
  const preserveAntigravity =
    options.antigravityEnabled &&
    !providerRefreshDue(
      previous?.antigravity,
      now,
      options.antigravityPollMs ?? DEFAULT_ANTIGRAVITY_POLL_MS,
    );
  return refreshProviders(
    () => server.readRateLimits(),
    options,
    previous,
    allowPartialFailure,
    (error) => (typeof server.withDiagnostics === "function" ? server.withDiagnostics(error) : error),
    preserveClaude,
    preserveAntigravity,
  );
}

async function refreshAfterCodexFailure(options, previous, error, now = new Date()) {
  const preserveClaude = !providerRefreshDue(
    previous?.claude,
    now,
    options.claudePollMs ?? DEFAULT_CLAUDE_POLL_MS,
  );
  const preserveAntigravity =
    !options.antigravityEnabled ||
    !providerRefreshDue(
      previous?.antigravity,
      now,
      options.antigravityPollMs ?? DEFAULT_ANTIGRAVITY_POLL_MS,
    );
  const sharedUsage = readSharedClaudeUsage(options.claudeUsageCachePath, now);
  if (
    !preserveClaude ||
    !preserveAntigravity ||
    fableRetryDue(previous?.claude, now) ||
    adoptSharedFable(previous?.claude, sharedUsage, now) !== previous?.claude
  ) {
    return refreshProviders(
      () => Promise.reject(error),
      options,
      previous,
      true,
      (providerError) => providerError,
      preserveClaude,
      preserveAntigravity,
    );
  }
  const snapshot = failureSnapshot(previous, now, "codex_unavailable", "codex");
  writeJsonAtomic(options.outputPath, snapshot);
  return snapshot;
}
function parseLockOwner(source, lockStat = null) {
  const legacyStartedAt = lockStat?.birthtimeMs
    ? new Date(lockStat.birthtimeMs).toISOString()
    : undefined;
  try {
    const parsed = JSON.parse(source);
    if (Number.isInteger(parsed) && parsed > 0) {
      return {
        pid: parsed,
        ...(legacyStartedAt ? { startedAt: legacyStartedAt } : {}),
        lockMtimeMs: lockStat?.mtimeMs,
      };
    }
    if (Number.isInteger(parsed?.pid) && parsed.pid > 0) {
      return { ...parsed, lockMtimeMs: lockStat?.mtimeMs };
    }
  } catch {
    const pid = Number.parseInt(source, 10);
    if (Number.isInteger(pid) && pid > 0) {
      return {
        pid,
        ...(legacyStartedAt ? { startedAt: legacyStartedAt } : {}),
        lockMtimeMs: lockStat?.mtimeMs,
      };
    }
  }
  return null;
}

function probeProcessIdentity(pid) {
  try {
    process.kill(pid, 0);
  } catch {
    return null;
  }
  if (process.platform !== "win32") return { unverified: true };

  const command = [
    `$p = Get-Process -Id ${pid} -ErrorAction SilentlyContinue`,
    "if ($null -ne $p) {",
    "  [pscustomobject]@{",
    "    startedAt = $p.StartTime.ToUniversalTime().ToString('o')",
    "  } | ConvertTo-Json -Compress",
    "}",
  ].join("\n");
  const result = spawnSync(
    "pwsh.exe",
    ["-NoLogo", "-NoProfile", "-NonInteractive", "-Command", command],
    { encoding: "utf8", timeout: 5_000, windowsHide: true },
  );
  if (result.status !== 0 || !result.stdout.trim()) return { unverified: true };
  try {
    return JSON.parse(result.stdout);
  } catch {
    return { unverified: true };
  }
}

function sameLockOwner(
  owner,
  identity,
  { nowMs = Date.now(), unverifiedLockTtlMs = DEFAULT_UNVERIFIED_LOCK_TTL_MS } = {},
) {
  if (!identity) return false;
  if (identity.unverified) {
    return (
      Number.isFinite(owner.lockMtimeMs) && nowMs - owner.lockMtimeMs < unverifiedLockTtlMs
    );
  }
  if (!owner.startedAt && !identity.commandLine) return true;
  if (owner.startedAt && identity.startedAt) {
    const expectedStart = Date.parse(owner.startedAt);
    const actualStart = Date.parse(identity.startedAt);
    if (!Number.isFinite(expectedStart) || !Number.isFinite(actualStart)) return true;
    if (Math.abs(expectedStart - actualStart) >= 5_000) return false;
    if (!identity.commandLine) return true;
  }
  const expectedScript = String(owner.scriptPath || path.basename(__filename))
    .replaceAll("/", "\\")
    .toLowerCase();
  const commandLine = String(identity.commandLine || "").replaceAll("/", "\\").toLowerCase();
  if (!commandLine.includes(expectedScript)) return false;
  return true;
}

function acquireLock(
  lockPath,
  {
    pid = process.pid,
    startedAt = new Date(Date.now() - process.uptime() * 1000).toISOString(),
    scriptPath = path.resolve(__filename),
    probeProcess = probeProcessIdentity,
    unverifiedLockTtlMs = DEFAULT_UNVERIFIED_LOCK_TTL_MS,
    nowMs = Date.now(),
  } = {},
) {
  fs.mkdirSync(path.dirname(lockPath), { recursive: true });
  const owner = { pid, startedAt, scriptPath };
  for (let attempt = 0; attempt < 2; attempt++) {
    try {
      fs.writeFileSync(lockPath, JSON.stringify(owner), { encoding: "utf8", flag: "wx" });
      return;
    } catch (error) {
      if (error.code !== "EEXIST") throw error;
      const existing = parseLockOwner(fs.readFileSync(lockPath, "utf8"), fs.statSync(lockPath));
      if (
        existing &&
        sameLockOwner(existing, probeProcess(existing.pid), { nowMs, unverifiedLockTtlMs })
      ) {
        const runningError = new Error(`Codex usage bridge is already running (pid ${existing.pid})`);
        runningError.code = "bridge_already_running";
        throw runningError;
      }
      fs.rmSync(lockPath, { force: true });
    }
  }
  throw new Error("Could not acquire Codex usage bridge lock");
}

async function runDaemon(options) {
  const lockPath = path.join(path.dirname(options.outputPath), "bridge.lock");
  const pidPath = path.join(path.dirname(options.outputPath), "bridge.pid");
  acquireLock(lockPath);
  fs.writeFileSync(pidPath, String(process.pid), "utf8");
  const lockHeartbeat = setInterval(() => {
    try {
      const now = new Date();
      fs.utimesSync(lockPath, now, now);
    } catch {
      // Shutdown can race with the final heartbeat after lock cleanup.
    }
  }, Math.min(options.pollMs, 30_000));
  lockHeartbeat.unref();

  let stopping = false;
  let activeServer = null;
  let snapshotServer = null;
  let cancelDelay = null;
  const wait = (ms) =>
    new Promise((resolve) => {
      let settled = false;
      const finish = () => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        if (cancelDelay === finish) cancelDelay = null;
        resolve();
      };
      const timer = setTimeout(finish, ms);
      cancelDelay = finish;
    });
  const stop = () => {
    stopping = true;
    activeServer?.close();
    cancelDelay?.();
  };
  process.once("SIGINT", stop);
  process.once("SIGTERM", stop);

  let previous = readPreviousSnapshot(options.outputPath);
  let restartDelayMs = 1_000;
  try {
    snapshotServer = await startSnapshotServer(options);
    while (!stopping) {
      activeServer = new CodexAppServer(options);
      try {
        await activeServer.start();
        while (!stopping) {
          previous = await refreshSnapshot(activeServer, options, previous, true);
          if (shouldRestartCodex(previous)) break;
          restartDelayMs = 1_000;
          await wait(options.pollMs);
        }
      } catch (error) {
        if (!stopping) {
          const now = new Date();
          const diagnosticError = activeServer.withDiagnostics(error);
          logBridgeError(options, "codex_session_failed", diagnosticError, { provider: "codex" });
          previous = await refreshAfterCodexFailure(options, previous, diagnosticError, now);
        }
      } finally {
        activeServer.close();
        activeServer = null;
      }

      if (!stopping) {
        await wait(restartDelayMs);
        restartDelayMs = Math.min(restartDelayMs * 2, 60_000);
      }
    }
  } finally {
    clearInterval(lockHeartbeat);
    process.removeListener("SIGINT", stop);
    process.removeListener("SIGTERM", stop);
    await closeServer(snapshotServer);
    fs.rmSync(lockPath, { force: true });
    fs.rmSync(pidPath, { force: true });
  }
}

// The first Kimi failure is retried on the next poll; after that the wait doubles,
// up to KIMI_RETRY_MAX_MS.
function nextKimiRetryDelayMs(previousDelayMs, pollMs = DEFAULT_POLL_MS) {
  if (!Number.isFinite(previousDelayMs) || previousDelayMs <= 0) return pollMs;
  return Math.min(Math.max(previousDelayMs * 2, pollMs), Math.max(KIMI_RETRY_MAX_MS, pollMs));
}

function providerRefreshDue(provider, now = new Date(), pollMs = DEFAULT_POLL_MS) {
  const lastRefresh = Date.parse(provider?.lastAttemptAt || provider?.fetchedAt);
  const retryDelayMs = provider?._retryDelayMs;
  const effectivePollMs =
    Number.isFinite(retryDelayMs) && retryDelayMs > 0
      ? Math.min(Math.max(1_000, retryDelayMs), pollMs)
      : pollMs;
  return !Number.isFinite(lastRefresh) || now.getTime() - lastRefresh >= effectivePollMs;
}

function parseArgs(argv, env = process.env) {
  const configuredAntigravityPollMs = Number.parseInt(env.ANTIGRAVITY_POLL_MS, 10);
  const options = {
    once: false,
    outputPath: path.join(getAppDir(env), "usage.json"),
    logPath: path.join(getAppDir(env), "bridge.log"),
    pollMs: DEFAULT_POLL_MS,
    claudePollMs: DEFAULT_CLAUDE_POLL_MS,
    antigravityPollMs: Number.isFinite(configuredAntigravityPollMs)
      ? configuredAntigravityPollMs
      : DEFAULT_ANTIGRAVITY_POLL_MS,
    antigravityEnabled: env.ANTIGRAVITY_ENABLED !== "0",
    requestTimeoutMs: DEFAULT_REQUEST_TIMEOUT_MS,
    credentialsPath: resolveClaudeCredentialsPath(env),
    claudeUsageCachePath: resolveClaudeUsageCachePath(env),
    kimiCredentialsPath: resolveKimiCredentialsPath(env),
    claudeModel: env.CLAUDE_MODEL || DEFAULT_CLAUDE_MODEL,
    host: DEFAULT_SNAPSHOT_HOST,
    port: DEFAULT_SNAPSHOT_PORT,
    env,
  };

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === "--once") options.once = true;
    else if (arg === "--output") options.outputPath = path.resolve(argv[++i]);
    else if (arg === "--log") options.logPath = path.resolve(argv[++i]);
    else if (arg === "--poll-ms") options.pollMs = Number.parseInt(argv[++i], 10);
    else if (arg === "--claude-poll-ms") {
      options.claudePollMs = Number.parseInt(argv[++i], 10);
    } else if (arg === "--antigravity-poll-ms") {
      options.antigravityPollMs = Number.parseInt(argv[++i], 10);
    } else if (arg === "--no-antigravity") {
      options.antigravityEnabled = false;
    } else if (arg === "--credentials") {
      options.credentialsPath = path.resolve(argv[++i]);
    } else if (arg === "--claude-usage-cache") {
      options.claudeUsageCachePath = path.resolve(argv[++i]);
    } else if (arg === "--kimi-credentials") {
      options.kimiCredentialsPath = path.resolve(argv[++i]);
    } else if (arg === "--request-timeout-ms") {
      options.requestTimeoutMs = Number.parseInt(argv[++i], 10);
    } else {
      throw new Error(`Unknown argument: ${arg}`);
    }
  }

  if (!Number.isFinite(options.pollMs) || options.pollMs < 5_000) {
    throw new Error("--poll-ms must be at least 5000");
  }
  if (!Number.isFinite(options.claudePollMs) || options.claudePollMs < options.pollMs) {
    throw new Error("--claude-poll-ms must be at least --poll-ms");
  }
  if (
    !Number.isFinite(options.antigravityPollMs) ||
    options.antigravityPollMs < options.pollMs
  ) {
    throw new Error("--antigravity-poll-ms must be at least --poll-ms");
  }
  if (!Number.isFinite(options.requestTimeoutMs) || options.requestTimeoutMs < 1_000) {
    throw new Error("--request-timeout-ms must be at least 1000");
  }
  return options;
}
async function main() {
  const options = parseArgs(process.argv.slice(2));
  try {
    const snapshot = options.once ? await runOnce(options) : await runDaemon(options);
    if (options.once) process.stdout.write(`${JSON.stringify(snapshot)}\n`);
  } catch (error) {
    if (error?.code === "bridge_already_running") return;

    const previous = readPreviousSnapshot(options.outputPath);
    writeJsonAtomic(
      options.outputPath,
      failureSnapshot(previous, new Date(), "bridge_unavailable"),
    );
    logBridgeError(options, "bridge_failed", error);
    process.stderr.write(`codex-usage-bridge: ${diagnosticMessage(error)}\n`);
    process.exitCode = 1;
  }
}

module.exports = {
  acquireLock,
  CodexAppServer,
  JsonRpcConnection,
  diagnosticMessage,
  discoverAntigravityServers,
  errorMessage,
  fetchAntigravityUsage,
  fetchClaudeRateLimits,
  fetchKimiUsage,
  failureSnapshot,
  normalizeAntigravityUsage,
  normalizeClaudeHeaders,
  normalizeClaudeFableUsage,
  normalizeClaudeCredits,
  pickFableLimit,
  adoptSharedFable,
  readSharedClaudeUsage,
  resolveClaudeUsageCachePath,
  fableRetryDue,
  nextFableRetryDelayMs,
  retainClaudeFable,
  normalizeKimiUsage,
  normalizeRateLimits,
  providerRefreshDue,
  nextKimiRetryDelayMs,
  refreshAfterCodexFailure,
  probeProcessIdentity,
  parseArgs,
  getAppDir,
  readClaudeCredentials,
  refreshSnapshot,
  requestAntigravityQuota,
  resolveClaudeCredentialsPath,
  resolveCodexLaunch,
  resolveKimiCredentialsPath,
  runOnce,
  startSnapshotServer,
  shouldRestartCodex,
  successSnapshot,
  terminateChildProcess,
  writeDiagnostic,
  logBridgeError,
  logProviderRecovered,
  writeJsonAtomic,
};
if (require.main === module) {
  main();
}
