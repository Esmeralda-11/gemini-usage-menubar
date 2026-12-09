const HOST_NAME = 'com.esmeralda.gemini_usage_bridge';
const KEEPALIVE_ALARM = 'gemini_usage_keepalive';
const CANONICAL_USAGE_URL = 'https://gemini.google.com/usage';
const STORAGE_KEY = 'boundProfileDir';
const REUSE_TAB_TIMEOUT_MS = 15000;
const COLD_TAB_TIMEOUT_MS = 17000;

const CANONICAL_TAB_PATH_RE = /^(?:\/u\/0)?\/usage$/;
const VALID_USAGE_PATH_RE = /^(?:\/u\/\d+)?\/usage$/;
const HEX_NONCE_RE = /^[0-9a-f]{16,64}$/i;

let nativePort = null;
let portOpenedAt = 0;
let hostPid = null;
let lastPongAt = 0;
let lastErr = '';
let boundProfileDir = null;
let boundDisplayName = null;
let hostInFlight = false;
let fetchInProgress = false;
let activeSilentTabId = null;
let lastClaimedBindNonce = '';
let nextReqId = 1;

const pendingReqs = new Map();
const fallbackResolvers = new Set();

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

function getExtVersion() {
  try {
    return chrome.runtime.getManifest().version || '';
  } catch {
    return '';
  }
}

const storageReady = chrome.storage.local
  .get([STORAGE_KEY])
  .then((stored) => {
    const val = typeof stored?.[STORAGE_KEY] === 'string' ? stored[STORAGE_KEY].trim() : '';
    if (val) {
      boundProfileDir = val;
      return val;
    }
    return null;
  })
  .catch(() => null);

function persistProfile(dir) {
  const clean = typeof dir === 'string' ? dir.trim() : '';
  if (clean) {
    boundProfileDir = clean;
    try {
      chrome.storage.local.set({ [STORAGE_KEY]: clean });
    } catch {}
    return;
  }
  if (dir === null) {
    boundProfileDir = null;
    boundDisplayName = null;
    try {
      chrome.storage.local.clear();
    } catch {}
  }
}

function validatePassiveUrl(rawUrl) {
  try {
    const u = new URL(String(rawUrl || ''));
    const ok =
      u.protocol === 'https:' &&
      u.hostname === 'gemini.google.com' &&
      !u.port &&
      !u.username &&
      !u.password &&
      CANONICAL_TAB_PATH_RE.test(u.pathname);
    return ok ? u.toString() : null;
  } catch {
    return null;
  }
}

function diagReason(err) {
  const msg = String(err?.message || err || '');
  if (/no tab with id|tab was closed|frame .* removed/i.test(msg)) return 'tab_closed';
  if (/no current window/i.test(msg)) return 'no_browser_window';
  if (/showing error page|net::/i.test(msg)) return 'network_error';
  return msg ? 'script_exec_error' : '';
}

function hostErrText(raw) {
  const text = String(raw || '');
  if (!text) return '';
  if (/not found/i.test(text)) return '未找到本地宿主清单';
  if (/forbidden/i.test(text)) return '扩展标识未加入宿主白名单';
  if (/exited/i.test(text)) return '本地宿主进程已退出';
  return '本地宿主暂未就绪';
}

function popupPayload(connected, error = '') {
  return {
    connected,
    error,
    pid: hostPid,
    boundProfileDir,
    boundDisplayName,
    inFlight: Boolean(hostInFlight || fetchInProgress),
    fetchInProgress,
  };
}

function resolveReply(payload, reqId = null) {
  if (typeof reqId === 'number' && pendingReqs.has(reqId)) {
    const fn = pendingReqs.get(reqId);
    pendingReqs.delete(reqId);
    fn(payload);
    return;
  }

  for (const fn of Array.from(fallbackResolvers)) {
    fallbackResolvers.delete(fn);
    fn(payload);
  }

  if (!payload.connected && pendingReqs.size > 0) {
    for (const fn of pendingReqs.values()) {
      fn(payload);
    }
    pendingReqs.clear();
  }
}

function connectNativeHost() {
  if (nativePort) return nativePort;

  try {
    const port = chrome.runtime.connectNative(HOST_NAME);
    nativePort = port;
    portOpenedAt = Date.now();
    lastErr = '';

    port.onMessage.addListener((msg) => {
      if (!msg || typeof msg !== 'object') return;

      if (msg.type === 'profile_resolved') {
        persistProfile(msg.profileDir ?? null);
        return;
      }

      if (msg.type === 'pong' || msg.type === 'state_sync') {
        lastPongAt = Date.now();
        lastErr = '';
        if (typeof msg.pid === 'number') hostPid = msg.pid;
        if ('inFlight' in msg) hostInFlight = Boolean(msg.inFlight);

        if ('boundProfileDir' in msg) {
          if (typeof msg.boundProfileDir === 'string' && msg.boundProfileDir) {
            persistProfile(msg.boundProfileDir);
          } else if (msg.boundProfileDir === null) {
            boundProfileDir = null;
          }
        }

        boundDisplayName =
          typeof msg.boundDisplayName === 'string' && msg.boundDisplayName.trim()
            ? msg.boundDisplayName.trim()
            : null;

        resolveReply(popupPayload(true), typeof msg.reqId === 'number' ? msg.reqId : null);
        return;
      }

      if (msg.type === 'fetch_usage') {
        handleFetchUsage();
      }
    });

    port.onDisconnect.addListener(() => {
      const msg = chrome.runtime.lastError?.message || '连接已断开';
      if (nativePort === port) {
        nativePort = null;
        lastPongAt = 0;
        hostPid = null;
        hostInFlight = false;
      }
      lastErr = msg;
      resolveReply(popupPayload(false, hostErrText(msg)));
    });

    storageReady.then((storedDir) => {
      if (nativePort !== port) return;
      try {
        port.postMessage({
          type: 'hello',
          profileDir: boundProfileDir || storedDir || null,
          extVersion: getExtVersion(),
          ts: Date.now(),
        });
      } catch {}
    });

    return port;
  } catch (err) {
    nativePort = null;
    lastPongAt = 0;
    hostPid = null;
    lastErr = String(err?.message || err);
    return null;
  }
}

async function probeHost(manualForce = false) {
  if (manualForce && nativePort && Date.now() - portOpenedAt >= 3000) {
    try {
      nativePort.disconnect();
    } catch {}
    nativePort = null;
    lastPongAt = 0;
    hostPid = null;
    await sleep(150);
  }

  return new Promise((resolve) => {
    const port = connectNativeHost();
    if (!port) {
      resolve(popupPayload(false, hostErrText(lastErr) || '无法拉起本地宿主'));
      return;
    }

    const reqId = nextReqId++;
    let done = false;
    const finish = (res) => {
      if (done) return;
      done = true;
      pendingReqs.delete(reqId);
      fallbackResolvers.delete(finish);
      resolve(res);
    };

    pendingReqs.set(reqId, finish);
    fallbackResolvers.add(finish);

    storageReady.then(() => {
      if (nativePort !== port) {
        finish(popupPayload(false, hostErrText(lastErr) || '连接已断开'));
        return;
      }
      try {
        port.postMessage({
          type: 'ping',
          profileDir: boundProfileDir,
          extVersion: getExtVersion(),
          reqId,
          ts: Date.now(),
        });
      } catch (err) {
        finish(popupPayload(false, hostErrText(err?.message || lastErr)));
      }
    });

    setTimeout(() => {
      const connected = Boolean(nativePort && lastPongAt > 0);
      const fallbackError = hostErrText(lastErr) || (nativePort ? '' : '响应超时');
      finish(popupPayload(connected, fallbackError));
    }, 1050);
  });
}

function sendUsageResult(res) {
  const port = connectNativeHost();
  if (!port) return;

  storageReady.then(() => {
    if (nativePort !== port) return;
    try {
      port.postMessage({
        type: 'usage_result',
        ok: Boolean(res.ok),
        source: res.source || 'silent_tab',
        accountPath: res.accountPath || '/usage',
        planTier: res.planTier ?? null,
        items: Array.isArray(res.items) ? res.items : [],
        summaryLines: Array.isArray(res.summaryLines) ? res.summaryLines : [],
        errorCode: res.errorCode ?? null,
        errorText: res.errorText ?? null,
        ...(res.diag ? { diag: res.diag } : {}),
      });
    } catch {
      nativePort = null;
    }
  });
}

async function pollTab(tabId, maxMs = REUSE_TAB_TIMEOUT_MS, staleNonce = '') {
  const runExtractor = (nonce) => {
    if (nonce && globalThis.__geminiUsageStaleNonce === nonce) {
      return { ready: false, reason: 'waiting_reload' };
    }
    if (!globalThis.__geminiUsageParser) {
      return { __missing: true };
    }
    return globalThis.__geminiUsageParser.extractUsageFromDOM(document, location, Date.now());
  };

  const start = Date.now();
  const deadline = start + maxMs;

  let partial = null;
  let lastSig = '';
  let stable = 0;
  let domReads = 0;
  let nonUsagePolls = 0;
  let lastReason = '';
  let lastDiag = null;
  let execDiag = '';
  let tabStatus = 'loading';

  while (Date.now() < deadline) {
    try {
      const tab = await chrome.tabs.get(tabId);
      tabStatus = tab.status || 'loading';

      if (tab.url) {
        const u = new URL(tab.url);
        if (u.hostname === 'accounts.google.com') {
          return {
            ok: false,
            errorCode: 'auth_required',
            errorText: '请在当前 Chrome 配置登录 Google 账号',
          };
        }

        if (u.hostname === 'gemini.google.com') {
          if (!CANONICAL_TAB_PATH_RE.test(u.pathname)) {
            if (tabStatus === 'complete' && ++nonUsagePolls >= 4) {
              return {
                ok: false,
                errorCode: VALID_USAGE_PATH_RE.test(u.pathname)
                  ? 'non_canonical_account_path'
                  : 'redirected_away',
                errorText: '当前配置未进入标准用量页',
              };
            }
          } else {
            nonUsagePolls = 0;
            let [probe] = await chrome.scripting.executeScript({
              target: { tabId },
              args: [staleNonce],
              func: runExtractor,
            });

            if (!probe?.result || probe.result.__missing) {
              await chrome.scripting.executeScript({ target: { tabId }, files: ['parser.js'] });
              [probe] = await chrome.scripting.executeScript({
                target: { tabId },
                args: [staleNonce],
                func: runExtractor,
              });
            }

            const res =
              probe?.result && !probe.result.__missing
                ? probe.result
                : { ready: false, reason: 'parser_init_failed' };

            if (res.reason !== 'waiting_reload') domReads += 1;

            if (res.ready) {
              if (!res.ok || (res.items?.length ?? 0) >= 2) return res;
              const sig = JSON.stringify(res.items);
              stable = sig === lastSig ? stable + 1 : 1;
              lastSig = sig;
              partial = res;
              if (Date.now() - start >= 3200 && stable >= 3) return res;
            } else {
              if (res.reason) lastReason = res.reason;
              if (res.diag) lastDiag = res.diag;
            }
          }
        }
      }
    } catch (err) {
      const reason = diagReason(err);
      if (reason === 'tab_closed') {
        return { ok: false, errorCode: 'tab_closed', errorText: '同步标签页已关闭' };
      }
      execDiag = reason;
    }

    await sleep(260);
  }

  if (partial) return partial;
  if (execDiag === 'network_error') {
    return { ok: false, errorCode: 'network_error', errorText: '网络异常，无法打开用量页' };
  }
  if (domReads === 0 && execDiag) {
    return { ok: false, errorCode: 'script_inject_failed', errorText: '无法读取页面，请检查站点权限' };
  }

  const isLoading = lastReason === 'loading_spinner' || tabStatus !== 'complete';
  return {
    ok: false,
    errorCode: isLoading ? 'spa_loading_timeout' : 'parse_timeout',
    errorText: isLoading ? '后台页面加载较慢，稍后重试或点原页查看' : '未检测到额度数字，请确认已登录',
    ...(lastDiag ? { diag: lastDiag } : {}),
  };
}

async function handleFetchUsage() {
  if (fetchInProgress) {
    sendUsageResult({ ok: false, errorCode: 'busy', errorText: '正在同步中', source: 'silent_tab' });
    return;
  }

  fetchInProgress = true;
  let createdTabId = null;

  try {
    const wins = await chrome.windows.getAll({ windowTypes: ['normal'] }).catch(() => []);
    const focusedWinId = wins.find((w) => w.focused)?.id ?? null;
    const tabs = await chrome.tabs
      .query({ url: ['https://gemini.google.com/usage*', 'https://gemini.google.com/u/*/usage*'] })
      .catch(() => []);

    const reusableTab = tabs.find((tab) => {
      if (!tab?.id || !tab.url) return false;
      try {
        const path = new URL(tab.url).pathname;
        const isCanonical = path === '/usage' || path === '/u/0/usage';
        const isForeground = tab.active && (focusedWinId === null || tab.windowId === focusedWinId);
        return isCanonical && !isForeground;
      } catch {
        return false;
      }
    });

    if (reusableTab?.id) {
      const nonce = `r_${Date.now()}`;
      const marked = await chrome.scripting
        .executeScript({
          target: { tabId: reusableTab.id },
          args: [nonce],
          func: (n) => {
            globalThis.__geminiUsageStaleNonce = n;
          },
        })
        .then(() => true)
        .catch(() => false);

      if (marked) {
        activeSilentTabId = reusableTab.id;
        await chrome.tabs.reload(reusableTab.id);
        await sleep(180);
        const result = await pollTab(reusableTab.id, REUSE_TAB_TIMEOUT_MS, nonce);
        sendUsageResult({ ...result, source: 'silent_tab' });
        return;
      }
    }

    const targetWinId = (wins.find((w) => !w.focused && w.id !== undefined) || wins[0])?.id ?? null;
    if (targetWinId === null) {
      sendUsageResult({
        ok: false,
        errorCode: 'no_browser_window',
        errorText: '请先打开 Chrome 窗口后再同步',
        source: 'silent_tab',
      });
      return;
    }

    const tab = await chrome.tabs.create({
      windowId: targetWinId,
      url: CANONICAL_USAGE_URL,
      active: false,
      index: 9999,
    });
    createdTabId = tab.id ?? null;
    activeSilentTabId = createdTabId;

    const result = await pollTab(createdTabId, COLD_TAB_TIMEOUT_MS);
    sendUsageResult({ ...result, source: 'silent_tab' });
  } catch (err) {
    const noWin = diagReason(err) === 'no_browser_window';
    sendUsageResult({
      ok: false,
      errorCode: noWin ? 'no_browser_window' : 'extension_error',
      errorText: noWin ? '请先打开 Chrome 窗口' : '后台同步异常',
      source: 'silent_tab',
    });
  } finally {
    activeSilentTabId = null;
    if (createdTabId !== null) {
      try {
        await chrome.tabs.remove(createdTabId);
      } catch {}
    }
    fetchInProgress = false;
  }
}

function claimBindNonce(raw) {
  if (typeof raw !== 'string' || !HEX_NONCE_RE.test(raw)) return false;
  const nonce = raw.toLowerCase();
  if (nonce === lastClaimedBindNonce) return true;
  if (!connectNativeHost()) return false;

  storageReady.then(() => {
    const port = nativePort || connectNativeHost();
    if (!port) return;
    try {
      port.postMessage({ type: 'claim_bind', nonce, ts: Date.now() });
      lastClaimedBindNonce = nonce;
    } catch {}
  });
  return true;
}

chrome.tabs.onUpdated.addListener((tabId, info, tab) => {
  const rawUrl = info?.url || tab?.url;
  if (typeof rawUrl !== 'string' || !rawUrl.includes('#gum_bind=')) return;
  try {
    const u = new URL(rawUrl);
    if (
      u.protocol !== 'https:' ||
      u.hostname !== 'gemini.google.com' ||
      u.port ||
      u.username ||
      u.password ||
      !CANONICAL_TAB_PATH_RE.test(u.pathname)
    ) {
      return;
    }
    const match = /^#gum_bind=([0-9a-f]{16,64})$/i.exec(u.hash || '');
    if (match) {
      claimBindNonce(match[1]);
      if (typeof tabId === 'number') {
        chrome.scripting
          .executeScript({
            target: { tabId },
            func: () => {
              if (/^#gum_bind=/i.test(location.hash || '')) {
                try {
                  history.replaceState(null, '', location.pathname + location.search);
                } catch {}
              }
            },
          })
          .catch(() => {});
      }
    }
  } catch {}
});

chrome.runtime.onMessage.addListener((msg, sender, sendResponse) => {
  if (msg?.type === 'claim_bind') {
    const ok = sender?.id === chrome.runtime.id && claimBindNonce(msg.nonce);
    sendResponse({ ok });
    return;
  }

  if (msg?.type === 'passive_usage') {
    const ok =
      sender?.id === chrome.runtime.id &&
      sender?.tab?.id !== activeSilentTabId &&
      Boolean(validatePassiveUrl(sender?.tab?.url)) &&
      Boolean(msg.payload?.ready);
    if (ok) {
      sendUsageResult({ ...msg.payload, source: 'passive_tab' });
    }
    sendResponse({ ok });
    return;
  }

  if (msg?.type === 'popup_status' || msg?.type === 'popup_reconnect') {
    probeHost(msg.type === 'popup_reconnect').then(sendResponse);
    return true;
  }

  if (msg?.type === 'popup_sync') {
    const port = connectNativeHost();
    if (!port) {
      sendResponse({ ok: false, error: hostErrText(lastErr) || '未连通本地宿主' });
      return;
    }
    try {
      port.postMessage({ type: 'request_refresh', ts: Date.now() });
      sendResponse({ ok: true });
    } catch (err) {
      sendResponse({ ok: false, error: hostErrText(err?.message) });
    }
  }
});

function ensureKeepalive() {
  chrome.alarms.get(KEEPALIVE_ALARM, (alarm) => {
    if (!alarm) {
      chrome.alarms.create(KEEPALIVE_ALARM, { periodInMinutes: 1 });
    }
  });
}

chrome.runtime.onStartup.addListener(() => {
  ensureKeepalive();
  connectNativeHost();
});

chrome.runtime.onInstalled.addListener(() => {
  ensureKeepalive();
  connectNativeHost();
});

chrome.alarms.onAlarm.addListener((alarm) => {
  if (alarm.name === KEEPALIVE_ALARM) {
    connectNativeHost();
  }
});

ensureKeepalive();
connectNativeHost();
