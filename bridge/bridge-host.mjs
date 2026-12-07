/**
 * Chrome Native Messaging Host + Local Unix Domain Socket Bridge (v4.3.1).
 * - Imports shared parser.js normalizer so host & extension enforce identical mathematical invariants.
 * - Strict 0o700 dir / 0o600 file & socket permissions; strict URL, email-redaction & accountPath guards.
 * - Cross-process single-flight refresh lock + 60s regular cooldown + 180s upstream/rate-limit backoff.
 * - Automatic config.json schemaVersion & autoRefreshMinutes disk synchronization + dead-host pruning.
 * - Single-line zero-privacy DOM structure diagnostic logging to host-boot.log on parse/loading timeouts.
 */

import fs from 'node:fs';
import { createRequire } from 'node:module';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const require = createRequire(import.meta.url);

// Resolve shared parser.js whether running from ~/.gemini-usage/host/ or workspace bridge/
const parserCandidates = [
  path.join(__dirname, 'parser.js'),
  path.join(__dirname, '..', 'chrome-bridge', 'parser.js'),
];
const parserPath = parserCandidates.find((p) => fs.existsSync(p));
if (!parserPath) {
  throw new Error('Missing shared parser.js');
}
const { normalizeUsageItems, validateUsageUrl, redactEmail } = require(parserPath);

const SCHEMA_VERSION = 4;
const STATE_DIR = path.join(os.homedir(), '.gemini-usage');
const HOSTS_DIR = path.join(STATE_DIR, 'hosts');
const SNAPSHOT_PATH = path.join(STATE_DIR, 'snapshot.json');
const CONFIG_PATH = path.join(STATE_DIR, 'config.json');
const ACTIVE_HOST_PATH = path.join(STATE_DIR, 'active-host.json');
const REFRESH_LOCK_PATH = path.join(STATE_DIR, 'refresh.lock');
const HOST_INFO_PATH = path.join(HOSTS_DIR, `host-${process.pid}.json`);
const SOCKET_PATH = path.join(STATE_DIR, `bridge-${process.pid}.sock`);
const BOOT_LOG_PATH = path.join(STATE_DIR, 'host-boot.log');

const HEARTBEAT_MS = 20_000;
const STALE_HOST_TTL_MS = 55_000;
const ERROR_BACKOFF_MS = 180_000;
const INFLIGHT_TIMEOUT_MS = 18_000;

// Only genuine upstream outage / rate limiting triggers 180s backoff; transient timeouts use 60s cooldown
const BACKOFF_ERROR_CODES = new Set([
  'upstream_error',
  'rate_limited',
]);

const QUOTA_ALLOWLIST_RE = /(当前用量|每周用量|额度|用量|上限|剩余|已用|重置|usage|limit|quota|remaining|reset)/i;
const VALID_PATH_RE = /^(?:\/u\/\d+)?\/usage$/;

const DEFAULT_CONFIG = {
  schemaVersion: SCHEMA_VERSION,
  targetURL: 'https://gemini.google.com/usage',
  metricMode: 'remaining',
  menuBarStyle: 'sparkle_percent',
  cooldownSec: 60,
  autoRefreshMinutes: 10,
};

if (typeof process.umask === 'function') {
  try { process.umask(0o077); } catch {}
}

fs.mkdirSync(STATE_DIR, { recursive: true, mode: 0o700 });
fs.mkdirSync(HOSTS_DIR, { recursive: true, mode: 0o700 });
try { fs.chmodSync(STATE_DIR, 0o700); } catch {}
try { fs.chmodSync(HOSTS_DIR, 0o700); } catch {}

// Rotate boot log on startup if it exceeds 512 KB (keep last 200 lines, strictly 0o600)
try {
  const st = fs.statSync(BOOT_LOG_PATH);
  if (st.size > 512 * 1024) {
    const tail = fs.readFileSync(BOOT_LOG_PATH, 'utf8').split('\n').slice(-200).join('\n');
    fs.writeFileSync(BOOT_LOG_PATH, tail.endsWith('\n') ? tail : `${tail}\n`, { mode: 0o600 });
  }
} catch {}

let exiting = false;
let inFlight = false;
let inFlightTimer = null;
let pendingSocketReplies = [];

function logLine(msg) {
  try {
    const line = `[${new Date().toISOString()}] pid=${process.pid} ${msg}\n`;
    fs.appendFileSync(BOOT_LOG_PATH, line, { mode: 0o600 });
  } catch {}
}

/**
 * Zero-privacy schema firewall for DOM structure diagnostics:
 * allows ONLY allowlisted usage path, non-negative integer counts, and booleans.
 */
function sanitizeDomDiag(rawDiag) {
  if (!rawDiag || typeof rawDiag !== 'object') return null;
  const rawPath = String(rawDiag.path || '');
  const safePath = VALID_PATH_RE.test(rawPath)
    ? rawPath
    : (rawPath === '' ? '' : '/non_usage');
  const toNonNegInt = (v) =>
    typeof v === 'number' && Number.isFinite(v) && v >= 0 ? Math.floor(v) : 0;
  const safeTags = String(rawDiag.bodyTags || '')
    .toLowerCase()
    .replace(/[^a-z0-9,-]/g, '')
    .slice(0, 120);
  return {
    path: safePath,
    rawBars: toNonNegInt(rawDiag.rawBars),
    validBars: toNonNegInt(rawDiag.validBars),
    textLines: toNonNegInt(rawDiag.textLines),
    rescueLines: toNonNegInt(rawDiag.rescueLines),
    bodyTextLen: toNonNegInt(rawDiag.bodyTextLen),
    bodyTags: safeTags,
    iframeCount: toNonNegInt(rawDiag.iframeCount),
    pctLines: toNonNegInt(rawDiag.pctLines),
    hasCurHeading: Boolean(rawDiag.hasCurHeading),
    hasWkHeading: Boolean(rawDiag.hasWkHeading),
    hasSpinner: Boolean(rawDiag.hasSpinner),
  };
}

function nowMs() {
  return Date.now();
}

function isPidAlive(pid) {
  if (!Number.isInteger(pid) || pid <= 0) return false;
  if (pid === process.pid) return true;
  try {
    process.kill(pid, 0);
    return true;
  } catch (err) {
    return err?.code === 'EPERM';
  }
}

function readJsonSafe(filePath, fallback) {
  try {
    return JSON.parse(fs.readFileSync(filePath, 'utf8'));
  } catch {
    return fallback;
  }
}

function writeJsonAtomic(filePath, obj) {
  const tmpPath = `${filePath}.${process.pid}.${Math.random().toString(16).slice(2)}.tmp`;
  fs.writeFileSync(tmpPath, JSON.stringify(obj, null, 2), { mode: 0o600 });
  try { fs.chmodSync(tmpPath, 0o600); } catch {}
  fs.renameSync(tmpPath, filePath);
}

function normalizeAutoRefreshMinutes(rawVal) {
  if (typeof rawVal === 'number' && Number.isInteger(rawVal) && rawVal >= 0 && rawVal <= 1440) {
    return rawVal;
  }
  return DEFAULT_CONFIG.autoRefreshMinutes;
}

/**
 * Loads config.json and atomically synchronizes schemaVersion, autoRefreshMinutes & normalized fields
 * back to disk (0o600) whenever missing, legacy, or malformed keys are detected.
 */
function loadConfig() {
  const cur = readJsonSafe(CONFIG_PATH, null);
  if (!cur || typeof cur !== 'object') {
    writeJsonAtomic(CONFIG_PATH, DEFAULT_CONFIG);
    return { ...DEFAULT_CONFIG };
  }

  const safeTarget = validateUsageUrl(cur.targetURL) || DEFAULT_CONFIG.targetURL;
  const normalized = {
    schemaVersion: SCHEMA_VERSION,
    targetURL: safeTarget,
    metricMode: cur.metricMode === 'used' ? 'used' : 'remaining',
    menuBarStyle: cur.menuBarStyle === 'sparkle_only' ? 'sparkle_only' : 'sparkle_percent',
    cooldownSec:
      Number.isFinite(cur.cooldownSec) && cur.cooldownSec >= 30 && cur.cooldownSec <= 300
        ? Math.round(cur.cooldownSec)
        : 60,
    autoRefreshMinutes: normalizeAutoRefreshMinutes(cur.autoRefreshMinutes),
  };

  const curKeys = Object.keys(cur);
  const normKeys = Object.keys(normalized);
  const needsSync =
    curKeys.length !== normKeys.length ||
    normKeys.some((k) => cur[k] !== normalized[k]);

  if (needsSync) {
    writeJsonAtomic(CONFIG_PATH, normalized);
  }
  return normalized;
}

function pruneDeadHosts() {
  const ts = nowMs();
  // 1. Clean dead or stale host-<pid>.json files
  try {
    for (const name of fs.readdirSync(HOSTS_DIR)) {
      if (!name.startsWith('host-') || !name.endsWith('.json')) continue;
      const full = path.join(HOSTS_DIR, name);
      const info = readJsonSafe(full, null);
      if (!info || info.pid === process.pid) continue;

      const alive = isPidAlive(info.pid);
      const staleHeartbeat = !info.updatedAtMs || ts - info.updatedAtMs > STALE_HOST_TTL_MS;
      if (!alive || staleHeartbeat) {
        try { fs.unlinkSync(full); } catch {}
        if (info.socketPath && info.socketPath.startsWith(STATE_DIR + path.sep)) {
          try { fs.unlinkSync(info.socketPath); } catch {}
        }
      }
    }
  } catch {}

  // 2. Sweep orphan bridge-<pid>.sock files left behind without host-<pid>.json
  try {
    for (const name of fs.readdirSync(STATE_DIR)) {
      const m = name.match(/^bridge-(\d+)\.sock$/);
      if (!m) continue;
      const pid = parseInt(m[1], 10);
      if (pid === process.pid) continue;
      if (!isPidAlive(pid)) {
        try { fs.unlinkSync(path.join(STATE_DIR, name)); } catch {}
      }
    }
  } catch {}

  // 3. Clear expired cross-process refresh lock
  const lock = readJsonSafe(REFRESH_LOCK_PATH, null);
  if (lock && (lock.expiresAtMs <= ts || !isPidAlive(lock.pid))) {
    try { fs.unlinkSync(REFRESH_LOCK_PATH); } catch {}
  }
}

function sanitizeLogToken(raw, fallback) {
  const clean = String(raw || '').toLowerCase().replace(/[^a-z0-9_]/g, '').slice(0, 40);
  return clean || fallback;
}

function acquireCrossHostLock(ts) {
  const payload = JSON.stringify({
    pid: process.pid,
    startedAtMs: ts,
    expiresAtMs: ts + INFLIGHT_TIMEOUT_MS,
  });

  for (let attempt = 0; attempt < 2; attempt++) {
    try {
      const fd = fs.openSync(REFRESH_LOCK_PATH, 'wx', 0o600);
      try {
        fs.writeFileSync(fd, payload, 'utf8');
      } finally {
        fs.closeSync(fd);
      }
      return { acquired: true, retryAfterSec: 0 };
    } catch (err) {
      if (err?.code !== 'EEXIST') {
        return { acquired: false, retryAfterSec: 5 };
      }
      const existing = readJsonSafe(REFRESH_LOCK_PATH, null);
      if (
        existing &&
        existing.pid !== process.pid &&
        existing.expiresAtMs > ts &&
        isPidAlive(existing.pid)
      ) {
        return {
          acquired: false,
          retryAfterSec: Math.max(1, Math.ceil((existing.expiresAtMs - ts) / 1000)),
        };
      }
      // Lock is stale, dead, or owned by this process: remove and retry atomic create once
      try { fs.unlinkSync(REFRESH_LOCK_PATH); } catch {}
    }
  }
  return { acquired: false, retryAfterSec: 2 };
}

function releaseCrossHostLock() {
  const existing = readJsonSafe(REFRESH_LOCK_PATH, null);
  if (existing && existing.pid === process.pid) {
    try { fs.unlinkSync(REFRESH_LOCK_PATH); } catch {}
  }
}

function loadSnapshot() {
  const raw = readJsonSafe(SNAPSHOT_PATH, {
    schemaVersion: SCHEMA_VERSION,
    status: 'empty',
    updatedAtMs: 0,
    lastAttemptAtMs: 0,
    cooldownUntilMs: 0,
    backoffUntilMs: 0,
    accountPath: '/usage',
    planTier: null,
    items: [],
    summaryLines: [],
    errorCode: null,
    errorText: null,
    source: 'none',
  });
  if (raw && typeof raw === 'object' && 'diag' in raw) {
    delete raw.diag;
  }
  return raw;
}

function writeHostState(connected, markActiveLeader = false) {
  if (exiting) return;
  const ts = nowMs();
  const payload = {
    connected,
    pid: process.pid,
    updatedAtMs: ts,
    socketPath: SOCKET_PATH,
    schemaVersion: SCHEMA_VERSION,
  };
  writeJsonAtomic(HOST_INFO_PATH, payload);
  if (markActiveLeader) {
    writeJsonAtomic(ACTIVE_HOST_PATH, payload);
  }
}

function sendToExtension(message) {
  if (exiting) return;
  const payload = Buffer.from(JSON.stringify(message), 'utf8');
  const header = Buffer.alloc(4);
  header.writeUInt32LE(payload.length, 0);
  process.stdout.write(Buffer.concat([header, payload]));
}

function sendStateSyncToExtension() {
  sendToExtension({
    type: 'state_sync',
    ts: nowMs(),
    pid: process.pid,
    schemaVersion: SCHEMA_VERSION,
    inFlight,
    snapshot: loadSnapshot(),
    config: loadConfig(),
  });
}

function flushSocketReplies(replyObj) {
  const list = pendingSocketReplies;
  pendingSocketReplies = [];
  const line = JSON.stringify(replyObj) + '\n';
  for (const sock of list) {
    try {
      if (!sock.destroyed) sock.end(line);
    } catch {}
  }
}

function clearInFlight() {
  inFlight = false;
  if (inFlightTimer) {
    clearTimeout(inFlightTimer);
    inFlightTimer = null;
  }
  releaseCrossHostLock();
}

/**
 * Shared refresh gate enforced identically for Menu Bar socket ("refresh") and Extension Popup ("request_refresh").
 */
function triggerRefresh(requestedUrl, optionalSock = null) {
  const ts = nowMs();
  const snap = loadSnapshot();
  const cfg = loadConfig();
  const cooldownMs = (cfg.cooldownSec || 60) * 1000;
  const lockUntil = Math.max(snap.cooldownUntilMs || 0, snap.backoffUntilMs || 0);

  if (inFlight) {
    if (optionalSock) pendingSocketReplies.push(optionalSock);
    return;
  }

  if (lockUntil > ts) {
    const retryAfterSec = Math.max(1, Math.ceil((lockUntil - ts) / 1000));
    const reason = (snap.backoffUntilMs || 0) > (snap.cooldownUntilMs || 0) && (snap.backoffUntilMs || 0) > ts
      ? 'backoff'
      : 'cooldown';
    if (optionalSock) {
      optionalSock.end(JSON.stringify({ status: reason, retryAfterSec, snapshot: snap }) + '\n');
    } else {
      sendStateSyncToExtension();
    }
    return;
  }

  const crossLock = acquireCrossHostLock(ts);
  if (!crossLock.acquired) {
    if (optionalSock) {
      optionalSock.end(
        JSON.stringify({ status: 'cooldown', retryAfterSec: crossLock.retryAfterSec, snapshot: snap }) + '\n'
      );
    } else {
      sendStateSyncToExtension();
    }
    return;
  }

  const targetUrl = validateUsageUrl(requestedUrl) || cfg.targetURL;
  inFlight = true;
  if (optionalSock) pendingSocketReplies.push(optionalSock);

  writeJsonAtomic(SNAPSHOT_PATH, {
    ...snap,
    schemaVersion: SCHEMA_VERSION,
    lastAttemptAtMs: ts,
  });

  inFlightTimer = setTimeout(() => {
    clearInFlight();
    const cur = loadSnapshot();
    const now = nowMs();
    const isBackoff = BACKOFF_ERROR_CODES.has('timeout');
    const lockMs = isBackoff ? ERROR_BACKOFF_MS : cooldownMs;
    const timedOutSnap = {
      ...cur,
      schemaVersion: SCHEMA_VERSION,
      status: cur.updatedAtMs > 0 ? 'stale_error' : 'error',
      lastAttemptAtMs: now,
      cooldownUntilMs: now + cooldownMs,
      backoffUntilMs: isBackoff ? now + ERROR_BACKOFF_MS : 0,
      errorCode: 'timeout',
      errorText: '等待浏览器同步超时，请稍后再试',
    };
    writeJsonAtomic(SNAPSHOT_PATH, timedOutSnap);
    flushSocketReplies({
      status: 'timeout',
      retryAfterSec: Math.ceil(lockMs / 1000),
      snapshot: timedOutSnap,
    });
    sendStateSyncToExtension();
  }, INFLIGHT_TIMEOUT_MS);

  sendToExtension({
    type: 'fetch_usage',
    url: targetUrl,
    ts,
  });
}

function handleExtensionPayload(msg) {
  if (!msg || typeof msg !== 'object') return;

  if (msg.type === 'hello' || msg.type === 'ping') {
    writeHostState(true, true);
    sendToExtension({
      type: 'pong',
      ts: nowMs(),
      pid: process.pid,
      schemaVersion: SCHEMA_VERSION,
      inFlight,
      snapshot: loadSnapshot(),
      config: loadConfig(),
    });
    return;
  }

  if (msg.type === 'request_refresh') {
    writeHostState(true, true);
    triggerRefresh(msg.url, null);
    return;
  }

  if (msg.type === 'usage_result') {
    if (msg.errorCode === 'busy') {
      return;
    }

    const prev = loadSnapshot();
    const cfg = loadConfig();
    const cooldownMs = (cfg.cooldownSec || 60) * 1000;
    const ts = nowMs();

    const configuredPath = (() => {
      try { return new URL(cfg.targetURL).pathname; } catch { return '/usage'; }
    })();
    const incomingPath = VALID_PATH_RE.test(String(msg.accountPath || '')) ? String(msg.accountPath) : null;

    // Cross-account guard on passive_tab MUST run BEFORE clearInFlight() so unrelated passive tabs
    // never abort an active refresh or drop waiting menu-bar socket replies!
    if (
      msg.source === 'passive_tab' &&
      incomingPath &&
      incomingPath !== configuredPath &&
      !(configuredPath === '/usage' && incomingPath === '/u/0/usage') &&
      incomingPath !== prev.accountPath
    ) {
      return;
    }

    if (msg.source !== 'passive_tab') {
      clearInFlight();
    }

    const cleanItems = normalizeUsageItems(msg.items || [], ts);
    const cleanSummary =
      cleanItems.length > 0
        ? []
        : (Array.isArray(msg.summaryLines) ? msg.summaryLines : [])
            .map((s) => redactEmail(String(s || '')).slice(0, 80))
            .filter((s) => s.length > 0 && QUOTA_ALLOWLIST_RE.test(s))
            .slice(0, 4);

    if (msg.ok && (cleanItems.length > 0 || cleanSummary.length > 0)) {
      const planTier =
        typeof msg.planTier === 'string' && /^(ULTRA|PRO|PLUS|ADVANCED)$/i.test(msg.planTier.trim())
          ? msg.planTier.trim().toUpperCase()
          : (prev.planTier || null);

      const next = {
        schemaVersion: SCHEMA_VERSION,
        status: 'ok',
        updatedAtMs: ts,
        lastAttemptAtMs: ts,
        cooldownUntilMs: ts + cooldownMs,
        backoffUntilMs: 0,
        accountPath: incomingPath || prev.accountPath || configuredPath,
        planTier,
        items: cleanItems,
        summaryLines: cleanSummary,
        errorCode: null,
        errorText: null,
        source: msg.source || 'chrome_bridge',
      };
      writeJsonAtomic(SNAPSHOT_PATH, next);
      writeHostState(true, true);
      flushSocketReplies({ status: 'ok', snapshot: next });
      sendStateSyncToExtension();
      return;
    }

    const errCode = sanitizeLogToken(msg.errorCode, 'fetch_failed');
    const safeSource = sanitizeLogToken(msg.source, 'chrome_bridge');
    const safeDiag = sanitizeDomDiag(msg.diag);
    if (safeDiag && (errCode === 'parse_timeout' || errCode === 'spa_loading_timeout')) {
      logLine(`usage_diag errorCode=${errCode} source=${safeSource} diag=${JSON.stringify(safeDiag)}`);
    }

    const isBackoff = BACKOFF_ERROR_CODES.has(errCode);
    const lockMs = isBackoff ? ERROR_BACKOFF_MS : cooldownMs;
    const prevItems = normalizeUsageItems(prev.items || [], ts);
    const next = {
      ...prev,
      schemaVersion: SCHEMA_VERSION,
      items: prevItems,
      summaryLines: prevItems.length > 0 ? [] : (prev.summaryLines || []),
      status: prev.updatedAtMs > 0 ? 'stale_error' : 'error',
      lastAttemptAtMs: ts,
      cooldownUntilMs: ts + cooldownMs,
      backoffUntilMs: isBackoff ? ts + ERROR_BACKOFF_MS : 0,
      errorCode: errCode,
      errorText: redactEmail(msg.errorText || '本次刷新未成功，稍后可重试').slice(0, 120),
      source: msg.source || 'chrome_bridge',
    };
    delete next.diag;
    writeJsonAtomic(SNAPSHOT_PATH, next);
    writeHostState(true, true);
    flushSocketReplies({
      status: 'error',
      errorCode: errCode,
      retryAfterSec: Math.ceil(lockMs / 1000),
      snapshot: next,
    });
    sendStateSyncToExtension();
  }
}

let readBuffer = Buffer.alloc(0);
process.stdin.on('data', (chunk) => {
  readBuffer = Buffer.concat([readBuffer, chunk]);
  while (readBuffer.length >= 4) {
    const msgLen = readBuffer.readUInt32LE(0);
    if (msgLen > 4 * 1024 * 1024) {
      logLine(`invalid message length ${msgLen}, exiting`);
      cleanupAndExit(1);
      return;
    }
    if (readBuffer.length < 4 + msgLen) break;
    const body = readBuffer.subarray(4, 4 + msgLen).toString('utf8');
    readBuffer = readBuffer.subarray(4 + msgLen);
    try {
      handleExtensionPayload(JSON.parse(body));
    } catch (e) {
      logLine(`json parse error: ${e.message}`);
    }
  }
});

process.stdin.on('end', () => cleanupAndExit(0));
process.on('SIGTERM', () => cleanupAndExit(0));
process.on('SIGINT', () => cleanupAndExit(0));
process.on('uncaughtException', (err) => {
  logLine(`uncaughtException: ${err.stack || err.message}`);
  cleanupAndExit(1);
});

function startSocketServer() {
  try {
    if (fs.existsSync(SOCKET_PATH)) fs.unlinkSync(SOCKET_PATH);
  } catch {}

  const server = net.createServer((sock) => {
    let raw = '';
    sock.setEncoding('utf8');
    sock.setTimeout(25_000, () => {
      try { sock.destroy(); } catch {}
    });
    sock.on('data', (chunk) => {
      raw += chunk;
      if (raw.length > 64 * 1024) {
        sock.destroy();
        return;
      }
      const idx = raw.indexOf('\n');
      if (idx === -1) return;
      const line = raw.slice(0, idx).trim();
      raw = raw.slice(idx + 1);

      let req;
      try {
        req = JSON.parse(line);
      } catch {
        sock.end(JSON.stringify({ status: 'bad_request' }) + '\n');
        return;
      }

      if (req.cmd === 'status') {
        sock.end(
          JSON.stringify({
            status: 'ok',
            connected: true,
            inFlight,
            snapshot: loadSnapshot(),
            config: loadConfig(),
          }) + '\n'
        );
        return;
      }

      if (req.cmd === 'refresh') {
        triggerRefresh(req.url, sock);
        return;
      }

      sock.end(JSON.stringify({ status: 'unknown_cmd' }) + '\n');
    });
  });

  server.listen(SOCKET_PATH, () => {
    if (exiting) return;
    try { fs.chmodSync(SOCKET_PATH, 0o600); } catch {}
    writeHostState(true, true);
    logLine(`v4.3.1 listening on ${SOCKET_PATH}`);
  });

  server.on('error', (err) => {
    logLine(`v4.3 socket error: ${err.message}`);
  });

  return server;
}

loadConfig();
pruneDeadHosts();
const server = startSocketServer();
const heartbeat = setInterval(() => {
  if (exiting) return;
  if (process.ppid === 1) {
    logLine('parent process exited (ppid=1), shutting down cleanly');
    cleanupAndExit(0);
    return;
  }
  pruneDeadHosts();
  writeHostState(true, false);
}, HEARTBEAT_MS);
if (typeof heartbeat.unref === 'function') heartbeat.unref();

function cleanupAndExit(code) {
  if (exiting) return;
  exiting = true;
  clearInFlight();
  clearInterval(heartbeat);
  flushSocketReplies({ status: 'disconnected' });
  try { server.close(); } catch {}
  try { if (fs.existsSync(HOST_INFO_PATH)) fs.unlinkSync(HOST_INFO_PATH); } catch {}
  try { if (fs.existsSync(SOCKET_PATH)) fs.unlinkSync(SOCKET_PATH); } catch {}
  const activeInfo = readJsonSafe(ACTIVE_HOST_PATH, null);
  if (activeInfo && activeInfo.pid === process.pid) {
    try { fs.unlinkSync(ACTIVE_HOST_PATH); } catch {}
  }
  process.exit(code);
}
