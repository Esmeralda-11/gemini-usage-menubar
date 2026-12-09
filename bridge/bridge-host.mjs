/**
 * Chrome Native Messaging Host + Local Unix Domain Socket Bridge (v4.4.0).
 * - Imports shared parser.js normalizer so host & extension enforce identical mathematical invariants.
 * - Schema v5 config (zero targetURL, canonical https://gemini.google.com/usage, activeProfileDir).
 * - Per-profile isolated snapshots (~/.gemini-usage/snapshots/<safeKey>.json, 0o600) + lazy v4 migration.
 * - Read-only Chrome Profile discovery (Local State + Secure Preferences / Preferences, ZERO email/gaia_id leakage).
 * - Zero-email profile binding: single-profile auto-bind + multi-profile 1-time hex nonce claim_bind.
 * - Strict 0o700 dir / 0o600 file & socket permissions; cross-process single-flight lock + 60s/180s gates.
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
const { normalizeUsageItems, redactEmail } = require(parserPath);

const SCHEMA_VERSION = 5;
const EXTENSION_ID = 'nnicicidikekpkldgibphoolhpaaegjg';
const CANONICAL_USAGE_URL = 'https://gemini.google.com/usage';
const PROFILE_DIR_RE = /^[A-Za-z0-9 _.-]+$/;
const HEX_NONCE_RE = /^[0-9a-f]{16,64}$/i;

const STATE_DIR = path.join(os.homedir(), '.gemini-usage');
const HOSTS_DIR = path.join(STATE_DIR, 'hosts');
const SNAPSHOTS_DIR = path.join(STATE_DIR, 'snapshots');
const LEGACY_SNAPSHOT_PATH = path.join(STATE_DIR, 'snapshot.json');
const CONFIG_PATH = path.join(STATE_DIR, 'config.json');
const PENDING_BIND_PATH = path.join(STATE_DIR, 'pending-bind.json');
const PROFILES_CACHE_PATH = path.join(STATE_DIR, 'chrome-profiles-cache.json');
const HOST_INFO_PATH = path.join(HOSTS_DIR, `host-${process.pid}.json`);
const SOCKET_PATH = path.join(STATE_DIR, `bridge-${process.pid}.sock`);
const BOOT_LOG_PATH = path.join(STATE_DIR, 'host-boot.log');

const HEARTBEAT_MS = 20_000;
const STALE_HOST_TTL_MS = 60_000;
const ERROR_BACKOFF_MS = 180_000;
const INFLIGHT_TIMEOUT_MS = 18_000;

// Only genuine upstream outage / rate limiting triggers 180s backoff; transient timeouts use 60s cooldown
const BACKOFF_ERROR_CODES = new Set([
  'upstream_error',
  'rate_limited',
]);

const QUOTA_ALLOWLIST_RE = /(当前用量|每周用量|每周限额|额度|用量|上限|剩余|已用|已使用|重置|usage|limit|quota|remaining|reset)/i;
const VALID_PATH_RE = /^(?:\/u\/0)?\/usage$/;
const DIAG_VALID_PATH_RE = /^(?:\/u\/\d+)?\/usage$/;

const DEFAULT_CONFIG = {
  schemaVersion: SCHEMA_VERSION,
  activeProfileDir: 'Default',
  autoRefreshMinutes: 10,
  cooldownSec: 60,
  metricMode: 'remaining',
  menuBarStyle: 'sparkle_only',
};

if (typeof process.umask === 'function') {
  try { process.umask(0o077); } catch {}
}

for (const dir of [STATE_DIR, HOSTS_DIR, SNAPSHOTS_DIR]) {
  fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
  try { fs.chmodSync(dir, 0o700); } catch {}
}

// Rotate boot log on startup if it exceeds 512 KB (keep last 200 lines, strictly 0o600)
try {
  const st = fs.statSync(BOOT_LOG_PATH);
  if (st.size > 512 * 1024) {
    const tail = fs.readFileSync(BOOT_LOG_PATH, 'utf8').split('\n').slice(-200).join('\n');
    fs.writeFileSync(BOOT_LOG_PATH, tail.endsWith('\n') ? tail : `${tail}\n`, { mode: 0o600 });
  }
} catch {}

let exiting = false;
let boundProfileDir = null;
let inFlight = false;
let inFlightTimer = null;
let pendingSocketReplies = [];

function logLine(msg) {
  try {
    const line = `[${new Date().toISOString()}] pid=${process.pid} ${msg}\n`;
    fs.appendFileSync(BOOT_LOG_PATH, line, { mode: 0o600 });
  } catch {}
}

function nowMs() {
  return Date.now();
}

function readJsonSafe(filePath, fallback) {
  try {
    return JSON.parse(fs.readFileSync(filePath, 'utf8'));
  } catch {
    return fallback;
  }
}

function writeJsonAtomic(filePath, obj) {
  const parentDir = path.dirname(filePath);
  try {
    fs.mkdirSync(parentDir, { recursive: true, mode: 0o700 });
  } catch {}
  const tmpPath = `${filePath}.${process.pid}.${Math.random().toString(16).slice(2)}.tmp`;
  fs.writeFileSync(tmpPath, JSON.stringify(obj, null, 2), { mode: 0o600 });
  try { fs.chmodSync(tmpPath, 0o600); } catch {}
  fs.renameSync(tmpPath, filePath);
}

/**
 * Validates trimmed profile directory name and converts spaces to underscores for safe snapshot filenames.
 * Rejects empty strings, '..', '/', '\', or any character outside [A-Za-z0-9 _.-].
 */
export function safeProfileKey(rawDir) {
  if (typeof rawDir !== 'string') return null;
  const dir = rawDir.trim();
  if (!dir || dir === '.' || dir.includes('..') || dir.includes('/') || dir.includes('\\')) {
    return null;
  }
  if (!PROFILE_DIR_RE.test(dir)) return null;
  return dir.replace(/ /g, '_');
}

function normalizeProfileDir(rawDir) {
  if (typeof rawDir !== 'string') return null;
  const dir = rawDir.trim();
  return safeProfileKey(dir) ? dir : null;
}

function resolveChromeUserDataDir() {
  const envDir = typeof process.env.GEMINI_USAGE_CHROME_DIR === 'string'
    ? process.env.GEMINI_USAGE_CHROME_DIR.trim()
    : '';
  if (envDir) return envDir;
  return path.join(os.homedir(), 'Library', 'Application Support', 'Google', 'Chrome');
}

function checkExtensionInstalledInProfile(chromeDir, profileDir) {
  for (const prefFile of ['Secure Preferences', 'Preferences']) {
    const prefPath = path.join(chromeDir, profileDir, prefFile);
    if (!fs.existsSync(prefPath)) continue;
    const data = readJsonSafe(prefPath, null);
    const settings = data?.extensions?.settings;
    if (settings && typeof settings === 'object' && Object.prototype.hasOwnProperty.call(settings, EXTENSION_ID)) {
      const entry = settings[EXTENSION_ID];
      if (!entry || typeof entry !== 'object') return false;
      const enabledState = entry.state !== 0;
      const dr = entry.disable_reasons;
      const hasDisableReasons =
        (Array.isArray(dr) && dr.length > 0) ||
        (typeof dr === 'number' && dr !== 0);
      return Boolean(enabledState && !hasDisableReasons);
    }
  }
  return false;
}

function cleanDisplayLabel(rawValue) {
  if (typeof rawValue !== 'string') return '';
  const cleaned = redactEmail(rawValue).replace(/\s+/g, ' ').trim();
  return cleaned.slice(0, 64);
}

function readCustomProfilesFromConfig() {
  const cur = readJsonSafe(CONFIG_PATH, null);
  if (!cur || !Array.isArray(cur.customProfiles)) return [];
  const seen = new Set();
  const out = [];
  for (const item of cur.customProfiles) {
    if (!item || typeof item !== 'object') continue;
    const dir = normalizeProfileDir(item.dir);
    if (!dir || seen.has(dir)) continue;
    seen.add(dir);
    const displayName = cleanDisplayLabel(item.displayName) || dir;
    out.push({ dir, displayName });
  }
  return out;
}

function mergeCustomProfiles(baseProfiles, includeConfigCustom = true) {
  const map = new Map();
  for (const item of baseProfiles) {
    map.set(item.dir, { ...item });
  }
  if (includeConfigCustom) {
    for (const custom of readCustomProfilesFromConfig()) {
      const existing = map.get(custom.dir);
      if (existing) {
        if (custom.displayName && custom.displayName !== custom.dir) {
          existing.displayName = custom.displayName;
        }
      } else {
        map.set(custom.dir, {
          dir: custom.dir,
          displayName: custom.displayName,
          extensionInstalled: false,
        });
      }
    }
  }
  const merged = Array.from(map.values());
  merged.sort((a, b) => {
    if (a.dir === 'Default' && b.dir !== 'Default') return -1;
    if (b.dir === 'Default' && a.dir !== 'Default') return 1;
    return a.dir.localeCompare(b.dir, 'en', { numeric: true });
  });
  return merged;
}

function sanitizeCachedProfileList(rawList) {
  if (!Array.isArray(rawList)) return [];
  const seen = new Set();
  const clean = [];
  for (const item of rawList) {
    if (!item || typeof item !== 'object') continue;
    const dir = normalizeProfileDir(item.dir);
    if (!dir || seen.has(dir)) continue;
    seen.add(dir);
    const displayName = cleanDisplayLabel(item.displayName) || dir;
    clean.push({
      dir,
      displayName,
      extensionInstalled: Boolean(item.extensionInstalled),
    });
  }
  clean.sort((a, b) => {
    if (a.dir === 'Default' && b.dir !== 'Default') return -1;
    if (b.dir === 'Default' && a.dir !== 'Default') return 1;
    return a.dir.localeCompare(b.dir, 'en', { numeric: true });
  });
  return clean;
}

export function writeChromeProfilesCache(profiles, customCachePath) {
  const clean = sanitizeCachedProfileList(profiles);
  if (clean.length === 0) return false;
  const targetPath = typeof customCachePath === 'string' && customCachePath.trim()
    ? customCachePath.trim()
    : PROFILES_CACHE_PATH;
  writeJsonAtomic(targetPath, {
    schemaVersion: SCHEMA_VERSION,
    updatedAtMs: nowMs(),
    profiles: clean,
  });
  return true;
}

function readChromeProfilesCache(customCachePath) {
  const targetPath = typeof customCachePath === 'string' && customCachePath.trim()
    ? customCachePath.trim()
    : PROFILES_CACHE_PATH;
  const cached = readJsonSafe(targetPath, null);
  const rawList = Array.isArray(cached) ? cached : cached?.profiles;
  return sanitizeCachedProfileList(rawList);
}

/**
 * Read-only Chrome Profile discovery with ZERO email / gaia_id leakage.
 * Honors Chrome's `is_using_default_name` flag (preferring `gaia_name` over placeholder "用户1"/"Person 1"),
 * falls back cleanly to ~/.gemini-usage/chrome-profiles-cache.json under macOS 15+ App Data Protection,
 * and merges user-configured `customProfiles` from config.json.
 * Returns array of strictly `{ dir, displayName, extensionInstalled }`.
 */
export function discoverChromeProfiles(customChromeDir, options = {}) {
  const hasExplicitDir = typeof customChromeDir === 'string' && customChromeDir.trim().length > 0;
  const hasEnvChromeDir = typeof process.env.GEMINI_USAGE_CHROME_DIR === 'string' && process.env.GEMINI_USAGE_CHROME_DIR.trim().length > 0;
  const includeConfigCustom = options?.includeConfigCustom ?? (!hasExplicitDir);
  const chromeDir = hasExplicitDir ? customChromeDir.trim() : resolveChromeUserDataDir();
  const localStatePath = path.join(chromeDir, 'Local State');
  const localState = readJsonSafe(localStatePath, null);
  const infoCache = localState?.profile?.info_cache;
  if (!infoCache || typeof infoCache !== 'object') {
    const cachePath = typeof options?.cachePath === 'string'
      ? options.cachePath
      : (hasExplicitDir ? null : PROFILES_CACHE_PATH);
    const cached = cachePath ? readChromeProfilesCache(cachePath) : [];
    return mergeCustomProfiles(cached, includeConfigCustom);
  }

  const profiles = [];
  for (const [rawDir, meta] of Object.entries(infoCache)) {
    const dir = normalizeProfileDir(rawDir);
    if (!dir || !meta || typeof meta !== 'object') continue;
    if (meta.is_ephemeral === true) continue;

    // Strictly read ONLY non-email display fields (name / gaia_name); NEVER read user_name or gaia_id.
    const cleanName = cleanDisplayLabel(meta.name);
    const cleanGaia = cleanDisplayLabel(meta.gaia_name);
    const usingDefaultName = meta.is_using_default_name === true;
    const displayName = usingDefaultName
      ? (cleanGaia || cleanName || dir)
      : (cleanName || cleanGaia || dir);

    const extensionInstalled = checkExtensionInstalledInProfile(chromeDir, dir);
    profiles.push({
      dir,
      displayName,
      extensionInstalled,
    });
  }

  profiles.sort((a, b) => {
    if (a.dir === 'Default' && b.dir !== 'Default') return -1;
    if (b.dir === 'Default' && a.dir !== 'Default') return 1;
    return a.dir.localeCompare(b.dir, 'en', { numeric: true });
  });

  if (profiles.length > 0) {
    if (!hasExplicitDir && !hasEnvChromeDir && options?.allowCacheWrite !== false) {
      try { writeChromeProfilesCache(profiles); } catch {}
    }
    return mergeCustomProfiles(profiles, includeConfigCustom);
  }

  const cachePath = typeof options?.cachePath === 'string'
    ? options.cachePath
    : (hasExplicitDir ? null : PROFILES_CACHE_PATH);
  const cached = cachePath ? readChromeProfilesCache(cachePath) : [];
  return mergeCustomProfiles(cached, includeConfigCustom);
}

function pickDefaultActiveProfileDir(profiles) {
  const installed = profiles.filter((p) => p.extensionInstalled);
  if (installed.length === 1) return installed[0].dir;
  if (profiles.length === 1) return profiles[0].dir;
  return 'Default';
}

function isAcceptableProfileBinding(dir, profiles) {
  const clean = normalizeProfileDir(dir);
  if (!clean) return false;
  if (clean === 'Default') return true;
  if (profiles.length > 0) {
    return profiles.some((p) => p.dir === clean);
  }
  return true;
}

/**
 * Zero-privacy schema firewall for DOM structure diagnostics:
 * allows ONLY allowlisted usage path, non-negative integer counts, and booleans.
 */
function sanitizeDomDiag(rawDiag) {
  if (!rawDiag || typeof rawDiag !== 'object') return null;
  const rawPath = String(rawDiag.path || '');
  const safePath = DIAG_VALID_PATH_RE.test(rawPath)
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

function normalizeAutoRefreshMinutes(rawVal) {
  if (typeof rawVal === 'number' && Number.isInteger(rawVal) && rawVal >= 0 && rawVal <= 1440) {
    return rawVal;
  }
  return DEFAULT_CONFIG.autoRefreshMinutes;
}

/**
 * Loads config.json (schemaVersion: 5), seamlessly migrating v2..v4 configs:
 * preserves autoRefreshMinutes, cooldownSec, metricMode, menuBarStyle, drops targetURL,
 * and defaults activeProfileDir to sole installed Chrome profile or "Default".
 */
function loadConfig(profilesOverride = null) {
  const profiles = Array.isArray(profilesOverride) ? profilesOverride : discoverChromeProfiles();
  const fallbackProfileDir = pickDefaultActiveProfileDir(profiles);
  const cur = readJsonSafe(CONFIG_PATH, null);

  if (!cur || typeof cur !== 'object') {
    const initial = {
      ...DEFAULT_CONFIG,
      activeProfileDir: fallbackProfileDir,
    };
    writeJsonAtomic(CONFIG_PATH, initial);
    return initial;
  }

  const validCurProfile = normalizeProfileDir(cur.activeProfileDir);
  const cleanCustomProfiles = Array.isArray(cur.customProfiles)
    ? cur.customProfiles
        .filter((p) => p && typeof p === 'object' && normalizeProfileDir(p.dir))
        .map((p) => {
          const dir = normalizeProfileDir(p.dir);
          const displayName = cleanDisplayLabel(p.displayName) || dir;
          return { dir, displayName };
        })
    : [];

  const normalized = {
    schemaVersion: SCHEMA_VERSION,
    activeProfileDir: validCurProfile || fallbackProfileDir,
    autoRefreshMinutes: normalizeAutoRefreshMinutes(cur.autoRefreshMinutes),
    cooldownSec:
      Number.isFinite(cur.cooldownSec) && cur.cooldownSec >= 30 && cur.cooldownSec <= 300
        ? Math.round(cur.cooldownSec)
        : DEFAULT_CONFIG.cooldownSec,
    metricMode: cur.metricMode === 'used' ? 'used' : 'remaining',
    menuBarStyle:
      cur.menuBarStyle === 'sparkle_percent'
        ? 'sparkle_percent'
        : (cur.menuBarStyle === 'sparkle_only' ? 'sparkle_only' : DEFAULT_CONFIG.menuBarStyle),
  };
  if (cleanCustomProfiles.length > 0) {
    normalized.customProfiles = cleanCustomProfiles;
  }

  // Strictly single-writer for valid v5 configs: only write on legacy migration (schemaVersion < 5 / targetURL)
  // or when repairing genuinely invalid/out-of-range scalar values so normal operation never races with Swift.
  const hasInvalidScalar =
    cur.autoRefreshMinutes !== normalized.autoRefreshMinutes ||
    cur.cooldownSec !== normalized.cooldownSec ||
    cur.metricMode !== normalized.metricMode ||
    cur.menuBarStyle !== normalized.menuBarStyle ||
    (cur.activeProfileDir !== undefined && cur.activeProfileDir !== normalized.activeProfileDir);
  const needsMigrationOrRepair =
    (typeof cur.schemaVersion !== 'number' || cur.schemaVersion < SCHEMA_VERSION) ||
    Object.prototype.hasOwnProperty.call(cur, 'targetURL') ||
    hasInvalidScalar;

  if (needsMigrationOrRepair) {
    writeJsonAtomic(CONFIG_PATH, normalized);
  }
  return normalized;
}

function makeEmptySnapshot() {
  return {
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
  };
}

function getProfileSnapshotPath(profileDir) {
  const key = safeProfileKey(profileDir);
  if (!key) return null;
  return path.join(SNAPSHOTS_DIR, `${key}.json`);
}

function canLazyMigrateLegacySnapshot(profileDir, profiles) {
  if (profileDir === 'Default') return true;
  const installed = profiles.filter((p) => p.extensionInstalled);
  if (installed.length === 1 && installed[0].dir === profileDir) return true;
  if (profiles.length === 1 && profiles[0].dir === profileDir) return true;
  return false;
}

/**
 * Loads per-profile snapshot from ~/.gemini-usage/snapshots/<safeKey>.json.
 * Performs one-time lazy migration from legacy ~/.gemini-usage/snapshot.json if eligible.
 * When unbound (profileDir === null), returns an in-memory empty snapshot without touching disk.
 */
function loadSnapshotForProfile(profileDir, profilesOverride = null) {
  const snapPath = getProfileSnapshotPath(profileDir);
  if (!snapPath) {
    return makeEmptySnapshot();
  }

  if (!fs.existsSync(snapPath) && fs.existsSync(LEGACY_SNAPSHOT_PATH)) {
    const profiles = Array.isArray(profilesOverride) ? profilesOverride : discoverChromeProfiles();
    if (canLazyMigrateLegacySnapshot(profileDir, profiles)) {
      const legacy = readJsonSafe(LEGACY_SNAPSHOT_PATH, null);
      if (legacy && typeof legacy === 'object') {
        const migrated = {
          ...makeEmptySnapshot(),
          ...legacy,
          schemaVersion: SCHEMA_VERSION,
          accountPath: VALID_PATH_RE.test(String(legacy.accountPath || '')) ? legacy.accountPath : '/usage',
        };
        delete migrated.diag;
        writeJsonAtomic(snapPath, migrated);
        try { fs.unlinkSync(LEGACY_SNAPSHOT_PATH); } catch {}
        return migrated;
      }
    }
  }

  const raw = readJsonSafe(snapPath, null);
  if (!raw || typeof raw !== 'object') {
    return makeEmptySnapshot();
  }
  if ('diag' in raw) {
    delete raw.diag;
  }
  return {
    ...makeEmptySnapshot(),
    ...raw,
    schemaVersion: SCHEMA_VERSION,
  };
}

function saveSnapshotForBoundProfile(snapshotObj) {
  if (!boundProfileDir) return false;
  const snapPath = getProfileSnapshotPath(boundProfileDir);
  if (!snapPath) return false;
  const clean = {
    ...snapshotObj,
    schemaVersion: SCHEMA_VERSION,
  };
  delete clean.diag;
  writeJsonAtomic(snapPath, clean);
  return true;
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

  // 3. Clear expired per-profile refresh locks (and any legacy global refresh.lock)
  try {
    for (const name of fs.readdirSync(STATE_DIR)) {
      if (name !== 'refresh.lock' && !/^refresh-.+\.lock$/.test(name)) continue;
      const fullLock = path.join(STATE_DIR, name);
      const lock = readJsonSafe(fullLock, null);
      if (!lock || lock.expiresAtMs <= ts || !isPidAlive(lock.pid)) {
        try { fs.unlinkSync(fullLock); } catch {}
      }
    }
  } catch {}

  // 4. Clean expired pending-bind.json if stale
  const pending = readJsonSafe(PENDING_BIND_PATH, null);
  if (pending && typeof pending.expiresAtMs === 'number' && pending.expiresAtMs < ts) {
    try { fs.unlinkSync(PENDING_BIND_PATH); } catch {}
  }
}

function sanitizeLogToken(raw, fallback) {
  const clean = String(raw || '').toLowerCase().replace(/[^a-z0-9_]/g, '').slice(0, 40);
  return clean || fallback;
}

let activeRefreshLockPath = null;

function getRefreshLockPath(profileDir) {
  const key = safeProfileKey(profileDir);
  if (!key) return null;
  return path.join(STATE_DIR, `refresh-${key}.lock`);
}

function acquireCrossHostLock(ts, profileDir) {
  const lockPath = getRefreshLockPath(profileDir);
  if (!lockPath) return { acquired: false, retryAfterSec: 2 };
  const payload = JSON.stringify({
    pid: process.pid,
    profileDir: profileDir || null,
    startedAtMs: ts,
    expiresAtMs: ts + INFLIGHT_TIMEOUT_MS,
  });

  for (let attempt = 0; attempt < 2; attempt++) {
    try {
      const fd = fs.openSync(lockPath, 'wx', 0o600);
      try {
        fs.writeFileSync(fd, payload, 'utf8');
      } finally {
        fs.closeSync(fd);
      }
      activeRefreshLockPath = lockPath;
      return { acquired: true, retryAfterSec: 0 };
    } catch (err) {
      if (err?.code !== 'EEXIST') {
        return { acquired: false, retryAfterSec: 5 };
      }
      const existing = readJsonSafe(lockPath, null);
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
      try { fs.unlinkSync(lockPath); } catch {}
    }
  }
  return { acquired: false, retryAfterSec: 2 };
}

function releaseCrossHostLock() {
  const lockPath = activeRefreshLockPath || getRefreshLockPath(boundProfileDir);
  activeRefreshLockPath = null;
  if (!lockPath) return;
  const existing = readJsonSafe(lockPath, null);
  if (existing && existing.pid === process.pid) {
    try { fs.unlinkSync(lockPath); } catch {}
  }
}

function writeHostState(connected) {
  if (exiting) return;
  const ts = nowMs();
  const payload = {
    connected,
    pid: process.pid,
    profileDir: boundProfileDir || null,
    updatedAtMs: ts,
    socketPath: SOCKET_PATH,
    schemaVersion: SCHEMA_VERSION,
  };
  writeJsonAtomic(HOST_INFO_PATH, payload);
}

function sendToExtension(message) {
  if (exiting) return;
  const payload = Buffer.from(JSON.stringify(message), 'utf8');
  const header = Buffer.alloc(4);
  header.writeUInt32LE(payload.length, 0);
  process.stdout.write(Buffer.concat([header, payload]));
}

function buildStateEnvelope(type = 'state_sync', extra = null) {
  const availableProfiles = discoverChromeProfiles();
  const config = loadConfig(availableProfiles);
  const snapshot = loadSnapshotForProfile(boundProfileDir, availableProfiles);
  return {
    type,
    ts: nowMs(),
    pid: process.pid,
    schemaVersion: SCHEMA_VERSION,
    boundProfileDir: boundProfileDir || null,
    availableProfiles,
    snapshot,
    config,
    inFlight,
    ...(extra && typeof extra === 'object' ? extra : {}),
  };
}

function sendStateSyncToExtension(extra = null) {
  sendToExtension(buildStateEnvelope('state_sync', extra));
}

function getOtherLiveHostProfiles() {
  const ts = nowMs();
  const claimed = new Set();
  let otherLiveCount = 0;
  let entries = [];
  try {
    entries = fs.readdirSync(HOSTS_DIR);
  } catch {
    return { otherLiveCount: 0, claimed };
  }
  for (const name of entries) {
    if (!name.startsWith('host-') || !name.endsWith('.json')) continue;
    const info = readJsonSafe(path.join(HOSTS_DIR, name), null);
    if (!info || typeof info.pid !== 'number' || info.pid === process.pid) continue;
    const fresh = typeof info.updatedAtMs === 'number' && (ts - info.updatedAtMs) <= STALE_HOST_TTL_MS;
    if (fresh && isPidAlive(info.pid)) {
      otherLiveCount += 1;
      const dir = normalizeProfileDir(info.profileDir);
      if (dir) claimed.add(dir);
    }
  }
  return { otherLiveCount, claimed };
}

function markProfileInstalledInCache(profileDir) {
  const hasEnvChromeDir = typeof process.env.GEMINI_USAGE_CHROME_DIR === 'string' && process.env.GEMINI_USAGE_CHROME_DIR.trim().length > 0;
  if (hasEnvChromeDir) return;
  const cleanDir = normalizeProfileDir(profileDir);
  if (!cleanDir) return;
  const cached = readChromeProfilesCache(PROFILES_CACHE_PATH);
  if (cached.length === 0) return;
  let found = false;
  let changed = false;
  const updated = cached.map((item) => {
    if (item.dir === cleanDir) {
      found = true;
      if (!item.extensionInstalled) changed = true;
      return { ...item, extensionInstalled: true };
    }
    return item;
  });
  if (!found) {
    updated.push({ dir: cleanDir, displayName: cleanDir, extensionInstalled: true });
    changed = true;
  }
  if (changed) {
    try { writeChromeProfilesCache(updated); } catch {}
  }
}

function applyProfileBinding(profileDir, availableProfiles = null, notifyResolved = false) {
  const profiles = Array.isArray(availableProfiles) ? availableProfiles : discoverChromeProfiles();
  if (!isAcceptableProfileBinding(profileDir, profiles)) {
    return false;
  }
  const clean = normalizeProfileDir(profileDir);
  boundProfileDir = clean;
  markProfileInstalledInCache(clean);
  // Trigger lazy snapshot migration immediately on bind if applicable
  loadSnapshotForProfile(boundProfileDir, profiles);
  writeHostState(true, true);
  if (notifyResolved) {
    sendToExtension({ type: 'profile_resolved', profileDir: boundProfileDir });
  }
  return true;
}

function tryAutoBindSingleProfile(availableProfiles = null, notifyResolved = true) {
  if (boundProfileDir) return false;
  const { otherLiveCount, claimed } = getOtherLiveHostProfiles();
  const profiles = Array.isArray(availableProfiles) ? availableProfiles : discoverChromeProfiles();
  const installed = profiles.filter((p) => p.extensionInstalled);

  // Never hijack a profile already claimed by another live Chrome profile host!
  if (installed.length === 1 && !claimed.has(installed[0].dir) && otherLiveCount === 0) {
    return applyProfileBinding(installed[0].dir, profiles, notifyResolved);
  }
  // macOS App Data Protection fallback: if no installed profile is known yet AND no other
  // bridge host process is live, bind cleanly to activeProfileDir (default "Default") instead of deadlocking at null.
  if (installed.length === 0 && otherLiveCount === 0) {
    const cfg = loadConfig(profiles);
    const fallbackDir = normalizeProfileDir(cfg.activeProfileDir) || 'Default';
    if (!claimed.has(fallbackDir)) {
      return applyProfileBinding(fallbackDir, profiles, notifyResolved);
    }
  }
  return false;
}

function handleClaimBind(rawNonce) {
  if (typeof rawNonce !== 'string' || !HEX_NONCE_RE.test(rawNonce)) {
    return false;
  }
  const incomingNonce = rawNonce.toLowerCase();
  if (!fs.existsSync(PENDING_BIND_PATH)) {
    return false;
  }

  const pending = readJsonSafe(PENDING_BIND_PATH, null);
  if (!pending || typeof pending !== 'object') {
    return false;
  }

  const expectedNonce = typeof pending.nonce === 'string' && HEX_NONCE_RE.test(pending.nonce)
    ? pending.nonce.toLowerCase()
    : '';
  const targetDir = normalizeProfileDir(pending.profileDir);
  const expiresAtMs = typeof pending.expiresAtMs === 'number' ? pending.expiresAtMs : 0;
  const now = nowMs();

  if (expiresAtMs < now) {
    try { fs.unlinkSync(PENDING_BIND_PATH); } catch {}
    return false;
  }

  if (!expectedNonce || incomingNonce !== expectedNonce || !targetDir) {
    return false;
  }

  const profiles = discoverChromeProfiles();
  if (!safeProfileKey(targetDir)) {
    return false;
  }

  // Atomically consume pending-bind.json via rename-then-unlink so concurrent hosts cannot double-claim
  const claimTmp = `${PENDING_BIND_PATH}.claimed.${process.pid}.${Math.random().toString(16).slice(2)}`;
  try {
    fs.renameSync(PENDING_BIND_PATH, claimTmp);
  } catch {
    return false;
  }
  try { fs.unlinkSync(claimTmp); } catch {}

  // One-time nonce in pending-bind.json was authored by our own macOS app; allow binding even for newly added custom profiles.
  boundProfileDir = targetDir;
  markProfileInstalledInCache(targetDir);
  loadSnapshotForProfile(boundProfileDir, profiles);
  writeHostState(true);
  sendToExtension({ type: 'profile_resolved', profileDir: boundProfileDir });
  return true;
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
 * Always fetches canonical https://gemini.google.com/usage; refuses to clobber snapshots if unbound.
 */
function triggerRefresh(requestedUrl, optionalSock = null) {
  if (requestedUrl !== undefined && requestedUrl !== null && requestedUrl !== '') {
    if (String(requestedUrl).trim() !== CANONICAL_USAGE_URL) {
      if (optionalSock) {
        optionalSock.end(
          JSON.stringify({
            status: 'invalid_url',
            errorCode: 'invalid_url',
            snapshot: loadSnapshotForProfile(boundProfileDir),
          }) + '\n'
        );
      } else {
        sendStateSyncToExtension();
      }
      return;
    }
  }

  const availableProfiles = discoverChromeProfiles();
  if (!boundProfileDir) {
    tryAutoBindSingleProfile(availableProfiles);
  }

  if (!boundProfileDir) {
    if (optionalSock) {
      optionalSock.end(
        JSON.stringify({
          status: 'unbound_profile',
          errorCode: 'unbound_profile',
          snapshot: makeEmptySnapshot(),
        }) + '\n'
      );
    } else {
      sendStateSyncToExtension();
    }
    return;
  }

  const ts = nowMs();
  const snap = loadSnapshotForProfile(boundProfileDir, availableProfiles);
  const cfg = loadConfig(availableProfiles);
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

  const crossLock = acquireCrossHostLock(ts, boundProfileDir);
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

  inFlight = true;
  if (optionalSock) pendingSocketReplies.push(optionalSock);

  saveSnapshotForBoundProfile({
    ...snap,
    schemaVersion: SCHEMA_VERSION,
    lastAttemptAtMs: ts,
  });

  inFlightTimer = setTimeout(() => {
    clearInFlight();
    const cur = loadSnapshotForProfile(boundProfileDir);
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
    saveSnapshotForBoundProfile(timedOutSnap);
    flushSocketReplies({
      status: 'timeout',
      retryAfterSec: Math.ceil(lockMs / 1000),
      snapshot: timedOutSnap,
    });
    sendStateSyncToExtension();
  }, INFLIGHT_TIMEOUT_MS);

  sendToExtension({
    type: 'fetch_usage',
    url: CANONICAL_USAGE_URL,
    ts,
  });
}

function handleExtensionPayload(msg) {
  if (!msg || typeof msg !== 'object') return;

  if (msg.type === 'hello' || msg.type === 'ping') {
    const reqExtra = typeof msg.reqId === 'number' ? { reqId: msg.reqId } : null;
    const profiles = discoverChromeProfiles();
    const incomingDir = normalizeProfileDir(msg.profileDir);
    const { claimed } = getOtherLiveHostProfiles();
    let shouldNotifyResolved = false;
    let clearedByConflict = false;
    if (incomingDir && isAcceptableProfileBinding(incomingDir, profiles) && !claimed.has(incomingDir)) {
      applyProfileBinding(incomingDir, profiles, false);
    } else if (incomingDir && claimed.has(incomingDir)) {
      // Another live Chrome profile already owns this profileDir: refuse duplicate ownership
      // and notify extension to clear stale storage so two profiles never clobber the same snapshot.
      boundProfileDir = null;
      clearedByConflict = true;
    } else if (!boundProfileDir) {
      shouldNotifyResolved = tryAutoBindSingleProfile(profiles, false);
    } else if (!incomingDir && msg.type === 'hello') {
      shouldNotifyResolved = true;
    }
    writeHostState(true);
    sendToExtension(buildStateEnvelope('pong', reqExtra));
    if (clearedByConflict) {
      sendToExtension({ type: 'profile_resolved', profileDir: null });
    } else if (shouldNotifyResolved && boundProfileDir) {
      sendToExtension({ type: 'profile_resolved', profileDir: boundProfileDir });
    }
    sendStateSyncToExtension(reqExtra);
    return;
  }

  if (msg.type === 'set_profile_binding') {
    const reqExtra = typeof msg.reqId === 'number' ? { reqId: msg.reqId } : {};
    const profiles = discoverChromeProfiles();
    const incomingDir = normalizeProfileDir(msg.profileDir);
    const { claimed } = getOtherLiveHostProfiles();
    if (incomingDir && claimed.has(incomingDir)) {
      sendStateSyncToExtension({
        ...reqExtra,
        conflictError: '该 Chrome 账号已由另一窗口占用，请勿重复绑定',
      });
      return;
    }
    if (incomingDir && isAcceptableProfileBinding(incomingDir, profiles)) {
      applyProfileBinding(incomingDir, profiles, true);
    }
    sendStateSyncToExtension(reqExtra);
    return;
  }

  if (msg.type === 'claim_bind') {
    handleClaimBind(msg.nonce);
    sendStateSyncToExtension();
    return;
  }

  if (msg.type === 'request_refresh') {
    writeHostState(true);
    triggerRefresh(msg.url, null);
    return;
  }

  if (msg.type === 'usage_result') {
    if (msg.errorCode === 'busy') {
      return;
    }

    const isPassive = msg.source === 'passive_tab';

    // Never allow a passive tab event to interfere with or flush an active in-flight silent refresh
    if (isPassive && inFlight) {
      return;
    }

    const profiles = discoverChromeProfiles();
    if (!boundProfileDir) {
      tryAutoBindSingleProfile(profiles);
    }

    const rawAccountPath = typeof msg.accountPath === 'string' ? msg.accountPath.trim() : '';
    const isCanonicalPath = rawAccountPath === '' || VALID_PATH_RE.test(rawAccountPath);

    // Secondary /u/1, /u/2 tabs in the same Chrome Profile must NEVER pollute this profile's primary snapshot
    // or abort an active canonical /usage refresh!
    if (isPassive && !isCanonicalPath) {
      return;
    }

    // If this host process is still unbound in a multi-profile setup, NEVER clobber any profile's snapshot!
    if (!boundProfileDir) {
      if (!isPassive) {
        clearInFlight();
        flushSocketReplies({
          status: 'unbound_profile',
          errorCode: 'unbound_profile',
          snapshot: makeEmptySnapshot(),
        });
      }
      sendStateSyncToExtension();
      return;
    }

    if (!isPassive) {
      clearInFlight();
    }

    const prev = loadSnapshotForProfile(boundProfileDir, profiles);
    const cfg = loadConfig(profiles);
    const cooldownMs = (cfg.cooldownSec || 60) * 1000;
    const ts = nowMs();
    const incomingPath = VALID_PATH_RE.test(rawAccountPath) ? rawAccountPath : null;

    const cleanItems = normalizeUsageItems(msg.items || [], ts);
    const cleanSummary =
      cleanItems.length > 0
        ? []
        : (Array.isArray(msg.summaryLines) ? msg.summaryLines : [])
            .map((s) => redactEmail(String(s || '')).slice(0, 80))
            .filter((s) => s.length > 0 && QUOTA_ALLOWLIST_RE.test(s))
            .slice(0, 4);

    if (msg.ok && isCanonicalPath && (cleanItems.length > 0 || cleanSummary.length > 0)) {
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
        accountPath: incomingPath || prev.accountPath || '/usage',
        planTier,
        items: cleanItems,
        summaryLines: cleanSummary,
        errorCode: null,
        errorText: null,
        source: msg.source || 'chrome_bridge',
      };
      saveSnapshotForBoundProfile(next);
      writeHostState(true);
      if (!isPassive) {
        flushSocketReplies({ status: 'ok', snapshot: next });
      }
      sendStateSyncToExtension();
      return;
    }

    // Passive tab transient/parse errors must NEVER overwrite a valid snapshot or trigger global 180s backoff
    if (isPassive && prev.updatedAtMs > 0) {
      return;
    }

    const errCode = sanitizeLogToken(
      !isCanonicalPath ? 'non_canonical_account_path' : msg.errorCode,
      'fetch_failed'
    );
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
    saveSnapshotForBoundProfile(next);
    writeHostState(true);
    if (!isPassive) {
      flushSocketReplies({
        status: 'error',
        errorCode: errCode,
        retryAfterSec: Math.ceil(lockMs / 1000),
        snapshot: next,
      });
    }
    sendStateSyncToExtension();
  }
}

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
        const availableProfiles = discoverChromeProfiles();
        sock.end(
          JSON.stringify({
            status: 'ok',
            connected: true,
            pid: process.pid,
            schemaVersion: SCHEMA_VERSION,
            boundProfileDir: boundProfileDir || null,
            availableProfiles,
            inFlight,
            snapshot: loadSnapshotForProfile(boundProfileDir, availableProfiles),
            config: loadConfig(availableProfiles),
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
    writeHostState(true);
    logLine(`v4.4.0 listening on ${SOCKET_PATH}`);
  });

  server.on('error', (err) => {
    logLine(`v4.4.0 socket error: ${err.message}`);
    // Avoid turning into an unreachable zombie host on real macOS (keep running only if sandbox EPERM in isolated test harness)
    if (err?.code !== 'EPERM' || !process.env.GEMINI_USAGE_CHROME_DIR) {
      cleanupAndExit(1);
    }
  });

  return server;
}

const isMainModule =
  process.argv[1] &&
  path.resolve(process.argv[1]) === path.resolve(fileURLToPath(import.meta.url));

if (isMainModule) {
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

  pruneDeadHosts();
  // Register unbound placeholder immediately BEFORE auto-bind check to eliminate dual-host cold-start races
  writeHostState(true);
  const startupProfiles = discoverChromeProfiles();
  loadConfig(startupProfiles);
  tryAutoBindSingleProfile(startupProfiles, false);
  const server = startSocketServer();
  const heartbeat = setInterval(() => {
    if (exiting) return;
    if (process.ppid === 1) {
      logLine('parent process exited (ppid=1), shutting down cleanly');
      cleanupAndExit(0);
      return;
    }
    pruneDeadHosts();
    writeHostState(true);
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
    process.exit(code);
  }
}
