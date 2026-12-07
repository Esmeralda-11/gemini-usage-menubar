const HOST_NAME = 'com.esmeralda.gemini_usage_bridge';
const RECONNECT_ALARM = 'gemini_usage_keepalive';
const VALID_USAGE_PATH_RE = /^(?:\/u\/\d+)?\/usage$/;
const REDIRECT_CACHE_TTL_MS = 30 * 60_000;
const PORT_MIN_RECONNECT_AGE_MS = 3_000;

let nativePort = null;
let portOpenedAt = 0;
let hostPid = null;
let lastPongAt = 0;
let lastErrorMessage = '';
let lastHostSnapshot = null;
let lastHostConfig = null;
let fetchInProgress = false;
let activeSilentTabId = null;
let pendingPingResolvers = [];

// Remembers verified "/u/1/usage" -> "/u/0/usage" redirects so open tabs can be reused cleanly
const resolvedAccountMap = new Map();

function validateUsageUrl(rawUrl) {
  try {
    const u = new URL(String(rawUrl || ''));
    if (u.protocol !== 'https:' || u.hostname !== 'gemini.google.com') return null;
    if (u.port !== '' || u.username !== '' || u.password !== '') return null;
    if (!VALID_USAGE_PATH_RE.test(u.pathname)) return null;
    return u.toString();
  } catch {
    return null;
  }
}

function sanitizeDiagReason(err) {
  const msg = String(err?.message || err || '').trim();
  if (!msg) return 'unknown_exception';
  if (/cannot access contents|permission/i.test(msg)) return 'permission_transient';
  if (/no tab with id|tab was closed|frame .* removed/i.test(msg)) return 'tab_closed';
  if (/no current window/i.test(msg)) return 'no_browser_window';
  if (/showing error page|net::/i.test(msg)) return 'network_error';
  return 'script_exec_error';
}

function translateHostError(raw) {
  const s = String(raw || '');
  if (!s) return '';
  if (/not found/i.test(s)) return '未找到本地宿主清单，请重新执行注册脚本';
  if (/forbidden/i.test(s)) return '当前扩展标识未加入本地宿主白名单';
  if (/exited/i.test(s)) return '本地桥接进程启动后退出，请查看 host-boot.log';
  if (/communicating/i.test(s)) return '本地桥接通信协议异常';
  return '本地桥接暂未就绪，请点击「检测连接」';
}

function rememberRedirect(targetPathname, actualPathname) {
  if (
    targetPathname &&
    actualPathname &&
    VALID_USAGE_PATH_RE.test(targetPathname) &&
    VALID_USAGE_PATH_RE.test(actualPathname)
  ) {
    resolvedAccountMap.set(targetPathname, {
      actualPathname,
      verifiedAtMs: Date.now(),
    });
  }
}

function getAcceptedPathnames(targetPathname) {
  const accepted = new Set([targetPathname]);
  if (targetPathname === '/usage') accepted.add('/u/0/usage');

  const cached = resolvedAccountMap.get(targetPathname);
  if (cached && Date.now() - cached.verifiedAtMs <= REDIRECT_CACHE_TTL_MS) {
    accepted.add(cached.actualPathname);
  }
  return accepted;
}

function buildPopupPayload(connected, error = '') {
  return {
    connected,
    error,
    hostPid,
    fetchInProgress,
    snapshot: lastHostSnapshot,
    config: lastHostConfig,
  };
}

function flushPingResolvers(payload) {
  const list = pendingPingResolvers;
  pendingPingResolvers = [];
  for (const fn of list) fn(payload);
}

/**
 * Single-instance native port manager:
 * Never tears down a freshly created port during MV3 top-level + onInstalled + onStartup bursts,
 * eliminating the 1ms dual-PID spawn storm in host-boot.log.
 */
function connectNativeHost(options = {}) {
  const manualForce = Boolean(options.manualForce);
  if (nativePort) {
    const portAge = Date.now() - portOpenedAt;
    if (!manualForce || portAge < PORT_MIN_RECONNECT_AGE_MS) {
      return nativePort;
    }
    try { nativePort.disconnect(); } catch {}
    nativePort = null;
    lastPongAt = 0;
    hostPid = null;
  }

  try {
    const port = chrome.runtime.connectNative(HOST_NAME);
    nativePort = port;
    portOpenedAt = Date.now();
    lastErrorMessage = '';

    port.onMessage.addListener((msg) => {
      if (!msg || typeof msg !== 'object') return;
      if (msg.type === 'pong' || msg.type === 'state_sync') {
        lastPongAt = Date.now();
        lastErrorMessage = '';
        if (typeof msg.pid === 'number') hostPid = msg.pid;
        if (msg.snapshot && typeof msg.snapshot === 'object') lastHostSnapshot = msg.snapshot;
        if (msg.config && typeof msg.config === 'object') lastHostConfig = msg.config;
        if (typeof msg.inFlight === 'boolean' && !msg.inFlight) {
          // Keep extension fetchInProgress authoritative while tab work runs
        }
        flushPingResolvers(buildPopupPayload(true, ''));
        return;
      }
      if (msg.type === 'fetch_usage') {
        const fallbackUrl = lastHostConfig?.targetURL || 'https://gemini.google.com/usage';
        handleFetchUsage(msg.url || fallbackUrl);
      }
    });

    port.onDisconnect.addListener(() => {
      const errMsg = chrome.runtime.lastError?.message || '本地桥接连接已断开';
      if (nativePort === port) {
        nativePort = null;
        lastPongAt = 0;
        hostPid = null;
      }
      lastErrorMessage = errMsg;
      flushPingResolvers(buildPopupPayload(false, translateHostError(errMsg)));
    });

    port.postMessage({ type: 'hello', ts: Date.now() });
    return port;
  } catch (e) {
    nativePort = null;
    lastPongAt = 0;
    hostPid = null;
    lastErrorMessage = String(e?.message || e);
    return null;
  }
}

function probeConnection(manualForce = false) {
  return new Promise((resolve) => {
    const port = connectNativeHost({ manualForce });
    if (!port) {
      resolve(buildPopupPayload(false, translateHostError(lastErrorMessage) || '无法拉起本地桥接进程'));
      return;
    }

    let settled = false;
    const finish = (res) => {
      if (settled) return;
      settled = true;
      const idx = pendingPingResolvers.indexOf(finish);
      if (idx >= 0) pendingPingResolvers.splice(idx, 1);
      resolve(res);
    };

    pendingPingResolvers.push(finish);
    try {
      port.postMessage({ type: 'ping', ts: Date.now() });
    } catch (e) {
      finish(buildPopupPayload(false, translateHostError(e?.message || lastErrorMessage)));
      return;
    }

    setTimeout(() => {
      finish(
        buildPopupPayload(
          Boolean(nativePort && lastPongAt > 0),
          translateHostError(lastErrorMessage) || (nativePort ? '' : '本地桥接响应超时')
        )
      );
    }, 900);
  });
}

function sendResultToHost(result) {
  const port = connectNativeHost();
  if (!port) return;
  try {
    port.postMessage({
      type: 'usage_result',
      ...result,
    });
  } catch {
    nativePort = null;
  }
}

function sleep(ms) {
  return new Promise((r) => setTimeout(r, ms));
}

/**
 * Single-roundtrip parser execution when content_scripts or prior poll already loaded parser.js;
 * injects parser.js file only once per document lifecycle if missing.
 */
async function runParserInTab(tabId, staleNonce = '') {
  const [probe] = await chrome.scripting.executeScript({
    target: { tabId },
    args: [staleNonce],
    func: (nonce) => {
      if (nonce && globalThis.__geminiUsageStaleNonce === nonce) {
        return { ready: false, reason: 'waiting_reload' };
      }
      if (!globalThis.__geminiUsageParser) return { __missingParser: true };
      return globalThis.__geminiUsageParser.extractUsageFromDOM(document, location, Date.now());
    },
  });
  if (probe?.result && !probe.result.__missingParser) {
    return probe.result;
  }

  await chrome.scripting.executeScript({ target: { tabId }, files: ['parser.js'] });
  const [second] = await chrome.scripting.executeScript({
    target: { tabId },
    args: [staleNonce],
    func: (nonce) => {
      if (nonce && globalThis.__geminiUsageStaleNonce === nonce) {
        return { ready: false, reason: 'waiting_reload' };
      }
      return globalThis.__geminiUsageParser
        ? globalThis.__geminiUsageParser.extractUsageFromDOM(document, location, Date.now())
        : { ready: false, reason: 'parser_init_failed' };
    },
  });
  return second?.result || { ready: false, reason: 'empty_exec_result' };
}

async function pollTabForUsage(tabId, maxWaitMs = 13_000, staleNonce = '') {
  const startMs = Date.now();
  const deadline = startMs + maxWaitMs;
  let lastSingleSig = '';
  let stableSingleCount = 0;
  let partialResult = null;
  let lastNotReadyReason = '';
  let lastDomDiag = null;
  let lastExecDiag = '';
  let successfulDomReads = 0;
  let nonUsageCompletePolls = 0;
  let lastTabStatus = 'loading';

  while (Date.now() < deadline) {
    try {
      const tab = await chrome.tabs.get(tabId);
      lastTabStatus = tab.status || 'loading';

      if (tab.url) {
        const parsed = new URL(tab.url);
        if (parsed.hostname === 'accounts.google.com') {
          return { ok: false, errorCode: 'auth_required', errorText: '请在当前浏览器登录 Google 账号' };
        }
        if (parsed.hostname !== 'gemini.google.com') {
          await sleep(250);
          continue;
        }
        if (!VALID_USAGE_PATH_RE.test(parsed.pathname)) {
          if (tab.status === 'complete') {
            nonUsageCompletePolls++;
            if (nonUsageCompletePolls >= 4) {
              return {
                ok: false,
                errorCode: 'redirected_away',
                errorText: '目标账号被重定向至非用量页，请确认该账号可用',
              };
            }
          }
          await sleep(260);
          continue;
        }
        nonUsageCompletePolls = 0;

        // Do NOT block exclusively on tab.status === "complete":
        // background tabs stream beacons slowly, while quota DOM cards hydrate much earlier.
        const result = await runParserInTab(tabId, staleNonce);
        if (result?.reason !== 'waiting_reload') {
          successfulDomReads++;
        }

        if (result && result.ready) {
          if (!result.ok) return result;
          const count = Array.isArray(result.items) ? result.items.length : 0;
          if (count >= 2) return result;

          const sig = JSON.stringify(result.items);
          stableSingleCount = sig === lastSingleSig ? stableSingleCount + 1 : 1;
          lastSingleSig = sig;
          partialResult = result;
          if (Date.now() - startMs >= 3200 && stableSingleCount >= 3) {
            return result;
          }
        } else {
          if (result?.reason) {
            lastNotReadyReason = result.reason;
          }
          if (result?.diag && typeof result.diag === 'object') {
            lastDomDiag = result.diag;
          }
        }
      }
    } catch (err) {
      const diag = sanitizeDiagReason(err);
      if (diag === 'tab_closed') {
        return { ok: false, errorCode: 'tab_closed', errorText: '同步标签页被意外关闭，请重试' };
      }
      lastExecDiag = diag;
    }
    await sleep(260);
  }

  if (partialResult) return partialResult;

  if (lastExecDiag === 'network_error') {
    return { ok: false, errorCode: 'network_error', errorText: '网络连接异常，无法打开 Gemini 用量页' };
  }
  if (successfulDomReads === 0 && lastExecDiag) {
    return { ok: false, errorCode: 'script_inject_failed', errorText: '未能读取页面结构，请检查扩展站点权限后重试' };
  }
  if (lastNotReadyReason === 'loading_spinner' || lastTabStatus !== 'complete') {
    return {
      ok: false,
      errorCode: 'spa_loading_timeout',
      errorText: '用量页数据加载超时，请稍后重试',
      ...(lastDomDiag ? { diag: lastDomDiag } : {}),
    };
  }
  return {
    ok: false,
    errorCode: 'parse_timeout',
    errorText: '未检测到额度数字，请确认当前浏览器已登录目标账号',
    ...(lastDomDiag ? { diag: lastDomDiag } : {}),
  };
}

async function findReusableUsageTab(targetPathname) {
  try {
    const tabs = await chrome.tabs.query({
      url: ['https://gemini.google.com/usage*', 'https://gemini.google.com/u/*/usage*'],
    });
    if (!Array.isArray(tabs) || tabs.length === 0) return null;

    const accepted = getAcceptedPathnames(targetPathname);
    let exactMatch = null;
    let redirectMatch = null;

    for (const t of tabs) {
      if (!t?.id || !t.url) continue;
      try {
        const p = new URL(t.url).pathname;
        if (p === targetPathname) {
          exactMatch = t;
          break;
        }
        if (accepted.has(p) && !redirectMatch) {
          redirectMatch = t;
        }
      } catch {}
    }
    return exactMatch || redirectMatch;
  } catch {
    return null;
  }
}

async function pickLeastIntrusiveWindowId() {
  const wins = await chrome.windows.getAll({ windowTypes: ['normal'] });
  if (!Array.isArray(wins) || wins.length === 0) return null;
  const backgroundWin = wins.find((w) => !w.focused && w.id !== undefined);
  return (backgroundWin || wins[0]).id ?? null;
}

async function handleFetchUsage(rawTargetUrl) {
  const safeUrl = validateUsageUrl(rawTargetUrl);
  if (!safeUrl) {
    sendResultToHost({ ok: false, errorCode: 'invalid_url', errorText: '目标网址不合法', source: 'silent_tab' });
    return;
  }
  if (fetchInProgress) {
    sendResultToHost({ ok: false, errorCode: 'busy', errorText: '正在同步中，请稍候', source: 'silent_tab' });
    return;
  }

  fetchInProgress = true;
  const targetPathname = new URL(safeUrl).pathname;
  let createdTabId = null;

  try {
    // 1. Zero-flicker path: reuse an already-open Gemini usage tab in place (zero new tabs created)
    const existingTab = await findReusableUsageTab(targetPathname);
    if (existingTab?.id) {
      const reloadNonce = `r_${Date.now()}_${Math.random().toString(36).slice(2, 8)}`;
      let nonceStamped = false;
      try {
        await chrome.scripting.executeScript({
          target: { tabId: existingTab.id },
          args: [reloadNonce],
          func: (n) => { globalThis.__geminiUsageStaleNonce = n; },
        });
        nonceStamped = true;
      } catch {}

      // Only reuse the open tab when staleNonce stamped cleanly; otherwise fall back to a fresh background tab
      if (nonceStamped) {
        activeSilentTabId = existingTab.id;
        await chrome.tabs.reload(existingTab.id);
        await sleep(180);
        const res = await pollTabForUsage(existingTab.id, 12_500, reloadNonce);
        if (res?.ok && res.accountPath) {
          rememberRedirect(targetPathname, res.accountPath);
        }
        sendResultToHost({ ...res, source: 'silent_tab' });
        return;
      }
    }

    // 2. Clean background tab path: prefer unfocused window, close immediately once 2 cards hydrate
    const windowId = await pickLeastIntrusiveWindowId();
    if (windowId === null) {
      sendResultToHost({
        ok: false,
        errorCode: 'no_browser_window',
        errorText: '请先打开一个 Chrome 浏览器窗口后再刷新',
        source: 'silent_tab',
      });
      return;
    }

    const tab = await chrome.tabs.create({ windowId, url: safeUrl, active: false, index: 9999 });
    createdTabId = tab.id ?? null;
    activeSilentTabId = createdTabId;

    const res = await pollTabForUsage(createdTabId, 13_500);
    if (res?.ok && res.accountPath) {
      rememberRedirect(targetPathname, res.accountPath);
    }
    sendResultToHost({ ...res, source: 'silent_tab' });
  } catch (err) {
    const diag = sanitizeDiagReason(err);
    const errorText =
      diag === 'no_browser_window'
        ? '请先打开一个 Chrome 浏览器窗口后再刷新'
        : '后台同步遇到异常，请确认浏览器窗口已打开后重试';
    sendResultToHost({
      ok: false,
      errorCode: diag === 'no_browser_window' ? 'no_browser_window' : 'extension_error',
      errorText,
      source: 'silent_tab',
    });
  } finally {
    activeSilentTabId = null;
    if (createdTabId !== null) {
      try { await chrome.tabs.remove(createdTabId); } catch {}
    }
    fetchInProgress = false;
  }
}

function ensureKeepaliveAlarm() {
  chrome.alarms.get(RECONNECT_ALARM, (existing) => {
    if (!existing) {
      chrome.alarms.create(RECONNECT_ALARM, { periodInMinutes: 1 });
    }
  });
}

chrome.runtime.onMessage.addListener((msg, sender, sendResponse) => {
  if (msg?.type === 'passive_usage') {
    const tabId = sender?.tab?.id;
    const tabUrl = sender?.tab?.url || '';
    // Ignore passive content.js echo from the tab currently driven by active fetch
    if (
      (tabId && tabId === activeSilentTabId) ||
      sender?.id !== chrome.runtime.id ||
      !validateUsageUrl(tabUrl) ||
      !msg.payload?.ready
    ) {
      sendResponse({ ok: false });
      return;
    }
    sendResultToHost({ ...msg.payload, source: 'passive_tab' });
    sendResponse({ ok: true });
    return;
  }

  if (msg?.type === 'popup_status' || msg?.type === 'popup_reconnect') {
    probeConnection(msg.type === 'popup_reconnect').then((res) => {
      sendResponse(res);
    });
    return true;
  }

  if (msg?.type === 'popup_sync') {
    // Route through native host so 60s cooldown, 180s upstream backoff, and config.targetURL stay 100% unified
    const port = connectNativeHost();
    if (!port) {
      sendResponse({
        ok: false,
        error: translateHostError(lastErrorMessage) || '尚未连通本地桥接进程',
      });
      return;
    }
    try {
      port.postMessage({ type: 'request_refresh', ts: Date.now() });
      sendResponse({ ok: true, started: true });
    } catch (e) {
      sendResponse({ ok: false, error: translateHostError(e?.message) });
    }
    return;
  }
});

chrome.runtime.onStartup.addListener(() => {
  ensureKeepaliveAlarm();
  connectNativeHost();
});

chrome.runtime.onInstalled.addListener(() => {
  ensureKeepaliveAlarm();
  connectNativeHost();
});

chrome.alarms.onAlarm.addListener((alarm) => {
  if (alarm.name === RECONNECT_ALARM) {
    connectNativeHost();
  }
});

ensureKeepaliveAlarm();
connectNativeHost();
