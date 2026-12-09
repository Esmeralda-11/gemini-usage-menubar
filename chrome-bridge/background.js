const HOST_NAME = 'com.esmeralda.gemini_usage_bridge';
const RECONNECT_ALARM = 'gemini_usage_keepalive';
const CANONICAL_USAGE_URL = 'https://gemini.google.com/usage';
const CANONICAL_TAB_PATH_RE = /^(?:\/u\/0)?\/usage$/;
const VALID_USAGE_PATH_RE = /^(?:\/u\/\d+)?\/usage$/;
const HEX_NONCE_RE = /^[0-9a-f]{16,64}$/i;
const PORT_MIN_RECONNECT_AGE_MS = 3_000;
const STORAGE_PROFILE_KEY = 'boundProfileDir';

let nativePort = null;
let portOpenedAt = 0;
let hostPid = null;
let lastPongAt = 0;
let lastErrorMessage = '';
let lastHostSnapshot = null;
let lastHostConfig = null;
let lastBoundProfileDir = null;
let lastAvailableProfiles = [];
let cachedBoundProfileDir = null;
let fetchInProgress = false;
let activeSilentTabId = null;
let pendingReqResolvers = new Map();
let nextReqId = 1;
let pendingPingResolvers = [];

const storageReadyPromise = (async () => {
  try {
    const stored = await chrome.storage.local.get([STORAGE_PROFILE_KEY]);
    const val = stored && typeof stored[STORAGE_PROFILE_KEY] === 'string'
      ? stored[STORAGE_PROFILE_KEY].trim()
      : '';
    if (val) {
      cachedBoundProfileDir = val;
      if (!lastBoundProfileDir) lastBoundProfileDir = val;
    }
  } catch {}
  return cachedBoundProfileDir;
})();

function persistBoundProfileDir(profileDir) {
  const clean = typeof profileDir === 'string' ? profileDir.trim() : '';
  if (clean) {
    cachedBoundProfileDir = clean;
    lastBoundProfileDir = clean;
    try {
      chrome.storage.local.set({ [STORAGE_PROFILE_KEY]: clean });
    } catch {}
  } else if (profileDir === null) {
    cachedBoundProfileDir = null;
    lastBoundProfileDir = null;
    try {
      chrome.storage.local.remove([STORAGE_PROFILE_KEY]);
    } catch {}
  }
}

function validateCanonicalPassiveUrl(rawUrl) {
  try {
    const u = new URL(String(rawUrl || ''));
    if (u.protocol !== 'https:' || u.hostname !== 'gemini.google.com') return null;
    if (u.port !== '' || u.username !== '' || u.password !== '') return null;
    if (!CANONICAL_TAB_PATH_RE.test(u.pathname)) return null;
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

function buildPopupPayload(connected, error = '') {
  return {
    connected,
    error,
    hostPid,
    fetchInProgress,
    boundProfileDir: lastBoundProfileDir || cachedBoundProfileDir || null,
    availableProfiles: lastAvailableProfiles,
    snapshot: lastHostSnapshot,
    config: lastHostConfig,
  };
}

function flushPingResolvers(payload, reqId = null) {
  if (typeof reqId === 'number' && pendingReqResolvers.has(reqId)) {
    const fn = pendingReqResolvers.get(reqId);
    pendingReqResolvers.delete(reqId);
    fn(payload);
    return;
  }
  const list = pendingPingResolvers;
  pendingPingResolvers = [];
  for (const fn of list) fn(payload);
  if (!payload?.connected && pendingReqResolvers.size > 0) {
    const reqList = Array.from(pendingReqResolvers.values());
    pendingReqResolvers.clear();
    for (const fn of reqList) fn(payload);
  }
}

/**
 * Single-instance native port manager:
 * Sends isolated chrome.storage.local boundProfileDir in hello, handles single-profile
 * auto-bind & hash-nonce claim_bind replies, and NEVER runs periodic background usage fetches.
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

      if (msg.type === 'profile_resolved') {
        if (typeof msg.profileDir === 'string' && msg.profileDir) {
          persistBoundProfileDir(msg.profileDir);
        } else if (msg.profileDir === null) {
          persistBoundProfileDir(null);
        }
        return;
      }

      if (msg.type === 'pong' || msg.type === 'state_sync') {
        lastPongAt = Date.now();
        lastErrorMessage = '';
        if (typeof msg.pid === 'number') hostPid = msg.pid;
        if ('boundProfileDir' in msg) {
          if (typeof msg.boundProfileDir === 'string' && msg.boundProfileDir) {
            if (msg.boundProfileDir !== cachedBoundProfileDir) {
              persistBoundProfileDir(msg.boundProfileDir);
            } else {
              lastBoundProfileDir = msg.boundProfileDir;
            }
          } else {
            lastBoundProfileDir = null;
          }
        }
        if (Array.isArray(msg.availableProfiles)) {
          lastAvailableProfiles = msg.availableProfiles;
        }
        if (msg.snapshot && typeof msg.snapshot === 'object') {
          lastHostSnapshot = msg.snapshot;
        }
        if (msg.config && typeof msg.config === 'object') {
          lastHostConfig = msg.config;
        }
        const replyErr = msg.conflictError ? String(msg.conflictError) : '';
        flushPingResolvers(buildPopupPayload(true, replyErr), typeof msg.reqId === 'number' ? msg.reqId : null);
        return;
      }

      if (msg.type === 'fetch_usage') {
        handleFetchUsage();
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

    storageReadyPromise.then((storedDir) => {
      if (nativePort === port) {
        try {
          port.postMessage({
            type: 'hello',
            profileDir: cachedBoundProfileDir || storedDir || null,
            ts: Date.now(),
          });
        } catch {}
      }
    });

    return port;
  } catch (e) {
    nativePort = null;
    lastPongAt = 0;
    hostPid = null;
    lastErrorMessage = String(e?.message || e);
    return null;
  }
}

async function sendHostMessageWithReply(messageObj, manualForce = false) {
  if (manualForce && nativePort) {
    const portAge = Date.now() - portOpenedAt;
    if (portAge >= PORT_MIN_RECONNECT_AGE_MS) {
      try { nativePort.disconnect(); } catch {}
      nativePort = null;
      lastPongAt = 0;
      hostPid = null;
      await sleep(150);
    }
  }

  return new Promise((resolve) => {
    const port = connectNativeHost({ manualForce: false });
    if (!port) {
      resolve(buildPopupPayload(false, translateHostError(lastErrorMessage) || '无法拉起本地桥接进程'));
      return;
    }

    const reqId = nextReqId++;
    let settled = false;
    const finish = (res) => {
      if (settled) return;
      settled = true;
      pendingReqResolvers.delete(reqId);
      resolve(res);
    };

    pendingReqResolvers.set(reqId, finish);
    storageReadyPromise.then(() => {
      if (nativePort !== port) {
        finish(buildPopupPayload(false, translateHostError(lastErrorMessage) || '本地桥接已断开'));
        return;
      }
      try {
        port.postMessage({ ...messageObj, reqId });
      } catch (e) {
        finish(buildPopupPayload(false, translateHostError(e?.message || lastErrorMessage)));
      }
    });

    setTimeout(() => {
      finish(
        buildPopupPayload(
          Boolean(nativePort && lastPongAt > 0),
          translateHostError(lastErrorMessage) || (nativePort ? '' : '本地桥接响应超时')
        )
      );
    }, 1050);
  });
}

function probeConnection(manualForce = false) {
  return sendHostMessageWithReply(
    {
      type: 'ping',
      profileDir: cachedBoundProfileDir || null,
      ts: Date.now(),
    },
    manualForce
  );
}

function sendResultToHost(result) {
  const port = connectNativeHost();
  if (!port) return;
  storageReadyPromise.then(() => {
    if (nativePort !== port) return;
    try {
      port.postMessage({
        type: 'usage_result',
        ...result,
      });
    } catch {
      nativePort = null;
    }
  });
}

function sleep(ms) {
  return new Promise((r) => setTimeout(r, ms));
}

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
          return { ok: false, errorCode: 'auth_required', errorText: '请在当前 Chrome 配置登录 Google 账号' };
        }
        if (parsed.hostname !== 'gemini.google.com') {
          await sleep(250);
          continue;
        }
        if (!CANONICAL_TAB_PATH_RE.test(parsed.pathname)) {
          if (tab.status === 'complete') {
            nonUsageCompletePolls++;
            if (nonUsageCompletePolls >= 4) {
              return {
                ok: false,
                errorCode: VALID_USAGE_PATH_RE.test(parsed.pathname) ? 'non_canonical_account_path' : 'redirected_away',
                errorText: '当前账号被重定向至非默认用量页，请确认当前 Chrome 配置主账号已开通额度页',
              };
            }
          }
          await sleep(260);
          continue;
        }
        nonUsageCompletePolls = 0;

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
    errorText: '未检测到额度数字，请确认当前 Chrome 配置已登录账号',
    ...(lastDomDiag ? { diag: lastDomDiag } : {}),
  };
}

/**
 * Every Chrome Profile is an isolated cookie jar reading canonical https://gemini.google.com/usage
 * (which Google internally redirects to /u/0/usage for the logged-in profile).
 * Strictly reuses ONLY tabs whose pathname is /usage or /u/0/usage.
 */
async function findReusableUsageTab() {
  try {
    const tabs = await chrome.tabs.query({
      url: ['https://gemini.google.com/usage*', 'https://gemini.google.com/u/*/usage*'],
    });
    if (!Array.isArray(tabs) || tabs.length === 0) return null;

    let focusedWinId = null;
    try {
      const wins = await chrome.windows.getAll({ windowTypes: ['normal'] });
      focusedWinId = wins.find((w) => w.focused)?.id ?? null;
    } catch {}

    let backgroundCandidate = null;
    for (const t of tabs) {
      if (!t?.id || !t.url) continue;
      try {
        const p = new URL(t.url).pathname;
        if (p !== '/usage' && p !== '/u/0/usage') continue;
        // Avoid reloading the tab the user is actively viewing in the focused window
        if (t.active && (focusedWinId === null || t.windowId === focusedWinId)) {
          continue;
        }
        backgroundCandidate = t;
        break;
      } catch {}
    }
    return backgroundCandidate;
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

async function handleFetchUsage() {
  if (fetchInProgress) {
    sendResultToHost({ ok: false, errorCode: 'busy', errorText: '正在同步中，请稍候', source: 'silent_tab' });
    return;
  }

  fetchInProgress = true;
  let createdTabId = null;

  try {
    const existingTab = await findReusableUsageTab();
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

      if (nonceStamped) {
        activeSilentTabId = existingTab.id;
        await chrome.tabs.reload(existingTab.id);
        await sleep(180);
        const res = await pollTabForUsage(existingTab.id, 12_500, reloadNonce);
        sendResultToHost({ ...res, source: 'silent_tab' });
        return;
      }
    }

    const windowId = await pickLeastIntrusiveWindowId();
    if (windowId === null) {
      sendResultToHost({
        ok: false,
        errorCode: 'no_browser_window',
        errorText: '请先打开当前 Chrome 配置窗口后再刷新',
        source: 'silent_tab',
      });
      return;
    }

    const tab = await chrome.tabs.create({ windowId, url: CANONICAL_USAGE_URL, active: false, index: 9999 });
    createdTabId = tab.id ?? null;
    activeSilentTabId = createdTabId;

    const res = await pollTabForUsage(createdTabId, 13_500);
    sendResultToHost({ ...res, source: 'silent_tab' });
  } catch (err) {
    const diag = sanitizeDiagReason(err);
    const errorText =
      diag === 'no_browser_window'
        ? '请先打开当前 Chrome 配置窗口后再刷新'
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

/**
 * Keepalive alarm ONLY maintains the Native Messaging pipe; it NEVER fetches usage in the background.
 */
function ensureKeepaliveAlarm() {
  chrome.alarms.get(RECONNECT_ALARM, (existing) => {
    if (!existing) {
      chrome.alarms.create(RECONNECT_ALARM, { periodInMinutes: 1 });
    }
  });
}

let lastClaimedBindNonce = '';

function dispatchClaimBindNonce(rawNonce) {
  if (typeof rawNonce !== 'string' || !HEX_NONCE_RE.test(rawNonce)) return false;
  const nonce = rawNonce.toLowerCase();
  if (nonce === lastClaimedBindNonce) return true;
  const port = connectNativeHost();
  if (!port) return false;
  storageReadyPromise.then(() => {
    const activePort = nativePort || connectNativeHost();
    if (!activePort) return;
    try {
      activePort.postMessage({ type: 'claim_bind', nonce, ts: Date.now() });
      lastClaimedBindNonce = nonce;
    } catch {}
  });
  return true;
}

function tryCaptureBindNonceFromUrl(rawUrl) {
  if (typeof rawUrl !== 'string' || !rawUrl.includes('#gum_bind=')) return;
  try {
    const u = new URL(rawUrl);
    if (u.protocol !== 'https:' || u.hostname !== 'gemini.google.com') return;
    const m = /^#gum_bind=([0-9a-f]{16,64})$/i.exec(u.hash || '');
    if (m) {
      dispatchClaimBindNonce(m[1]);
    }
  } catch {}
}

chrome.tabs.onUpdated.addListener((_tabId, changeInfo, tab) => {
  if (changeInfo?.url) {
    tryCaptureBindNonceFromUrl(changeInfo.url);
  } else if (tab?.url) {
    tryCaptureBindNonceFromUrl(tab.url);
  }
});

chrome.runtime.onMessage.addListener((msg, sender, sendResponse) => {
  if (msg?.type === 'claim_bind') {
    if (sender?.id !== chrome.runtime.id || typeof msg.nonce !== 'string' || !HEX_NONCE_RE.test(msg.nonce)) {
      sendResponse({ ok: false });
      return;
    }
    const ok = dispatchClaimBindNonce(msg.nonce);
    sendResponse({ ok });
    return;
  }

  if (msg?.type === 'passive_usage') {
    const tabId = sender?.tab?.id;
    const tabUrl = sender?.tab?.url || '';
    if (
      (tabId && tabId === activeSilentTabId) ||
      sender?.id !== chrome.runtime.id ||
      !validateCanonicalPassiveUrl(tabUrl) ||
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

  if (msg?.type === 'popup_set_profile') {
    const profileDir = typeof msg.profileDir === 'string' ? msg.profileDir.trim() : '';
    if (!profileDir) {
      sendResponse(buildPopupPayload(Boolean(nativePort), '无效的 Chrome 配置名称'));
      return;
    }
    sendHostMessageWithReply({
      type: 'set_profile_binding',
      profileDir,
      ts: Date.now(),
    }).then((res) => {
      sendResponse(res);
    });
    return true;
  }

  if (msg?.type === 'popup_sync') {
    const port = connectNativeHost();
    if (!port) {
      sendResponse({
        ok: false,
        error: translateHostError(lastErrorMessage) || '尚未连通本地桥接进程',
      });
      return;
    }
    try {
      port.postMessage({ type: 'request_refresh', url: CANONICAL_USAGE_URL, ts: Date.now() });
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
