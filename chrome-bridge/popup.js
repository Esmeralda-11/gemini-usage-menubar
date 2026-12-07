const dot = document.getElementById('dot');
const pillText = document.getElementById('pillText');
const tierBadge = document.getElementById('tierBadge');
const quotaList = document.getElementById('quotaList');
const emptyMsg = document.getElementById('emptyMsg');
const callout = document.getElementById('callout');
const accountMeta = document.getElementById('accountMeta');
const timeMeta = document.getElementById('timeMeta');
const recheckBtn = document.getElementById('recheckBtn');
const syncBtn = document.getElementById('syncBtn');

let cooldownTimer = null;
let pollSyncTimer = null;

// Errors that require explicit user intervention (always surface a concise hint in callout)
const USER_INTERVENTION_ERRORS = new Set([
  'auth_required',
  'no_browser_window',
  'redirected_away',
  'script_inject_failed',
  'invalid_url',
]);

// Transient failures that stay silent when valid historical quota items exist (items.length > 0)
const TRANSIENT_SILENT_ERRORS = new Set([
  'parse_timeout',
  'spa_loading_timeout',
  'timeout',
  'upstream_error',
  'rate_limited',
  'network_error',
  'extension_error',
  'tab_closed',
  'fetch_failed',
]);

const MINIMAL_INTERVENTION_HINTS = {
  auth_required: '请先在当前浏览器登录 Google 账号',
  no_browser_window: '请先打开一个 Chrome 窗口后再同步',
  redirected_away: '目标账号未进入用量页，请确认账号可用',
  script_inject_failed: '请检查扩展对 gemini.google.com 的站点权限',
  invalid_url: '目标用量页地址无效，请检查本地配置',
};

function formatAccountLabel(accountPath, config) {
  if (!accountPath) {
    return config?.autoRefreshMinutes === 0 ? '仅手动触发 · 只读同步' : '静默只读同步 · 零凭证导出';
  }
  const m = String(accountPath).match(/^\/u\/(\d+)\/usage$/);
  if (m) {
    return m[1] === '0' ? '当前浏览器默认账号' : `当前浏览器账号 ${m[1]}`;
  }
  if (accountPath === '/usage') return '当前浏览器默认账号';
  return '已同步浏览器账号';
}

function formatRelativeAge(updatedAtMs, avoidJustUpdated = false) {
  if (!updatedAtMs || updatedAtMs <= 0) return '';
  const diffSec = Math.max(0, Math.floor((Date.now() - updatedAtMs) / 1000));
  if (diffSec < 10) return avoidJustUpdated ? `${Math.max(1, diffSec)} 秒前` : '刚刚更新';
  if (diffSec < 60) return `${diffSec} 秒前`;
  const diffMin = Math.floor(diffSec / 60);
  if (diffMin < 60) return `${diffMin} 分钟前`;
  const diffHr = Math.floor(diffMin / 60);
  if (diffHr < 24) return `${diffHr} 小时前`;
  return `${Math.floor(diffHr / 24)} 天前`;
}

function formatExactSyncTime(updatedAtMs) {
  if (!updatedAtMs || updatedAtMs <= 0) return '';
  try {
    return new Date(updatedAtMs).toLocaleTimeString('zh-CN', {
      hour: '2-digit',
      minute: '2-digit',
      second: '2-digit',
      hour12: false,
    });
  } catch {
    return '';
  }
}

function computeDisplayPercent(item, metricMode) {
  const raw = Math.min(100, Math.max(0, Math.round(Number(item.percent) || 0)));
  if (metricMode === 'used') {
    const used = item.valueKind === 'remaining' ? 100 - raw : raw;
    return { pct: used, text: `已用 ${used}%` };
  }
  const rem = item.valueKind === 'remaining' ? raw : 100 - raw;
  return { pct: rem, text: `剩余 ${rem}%` };
}

function renderQuotaRows(items, metricMode) {
  quotaList.textContent = '';
  for (const item of items) {
    const { pct, text } = computeDisplayPercent(item, metricMode);

    const row = document.createElement('div');
    row.className = 'quota-item';

    const top = document.createElement('div');
    top.className = 'quota-top';

    const label = document.createElement('span');
    label.className = 'quota-label';
    label.textContent = item.label || (item.windowKind === 'weekly' ? '每周用量' : '当前用量');

    const val = document.createElement('span');
    val.className = 'quota-val';
    val.textContent = text;

    top.append(label, val);

    const track = document.createElement('div');
    track.className = 'bar-track';
    const fill = document.createElement('div');
    fill.className = 'bar-fill';
    fill.style.width = `${pct}%`;
    track.appendChild(fill);

    row.append(top, track);

    if (item.resetText) {
      const rst = document.createElement('div');
      rst.className = 'quota-reset';
      rst.textContent = item.resetText;
      row.appendChild(rst);
    }

    quotaList.appendChild(row);
  }
}

function stopTimers() {
  if (cooldownTimer) {
    clearInterval(cooldownTimer);
    cooldownTimer = null;
  }
}

function bindSyncButtonLock(lockUntilMs, connected, busy) {
  stopTimers();
  if (!connected) {
    syncBtn.disabled = true;
    syncBtn.textContent = '立即同步';
    return;
  }
  if (busy) {
    syncBtn.disabled = true;
    syncBtn.textContent = '同步中…';
    return;
  }

  const tick = () => {
    const remainSec = Math.ceil((lockUntilMs - Date.now()) / 1000);
    if (remainSec > 0) {
      syncBtn.disabled = true;
      syncBtn.textContent = `冷却 ${remainSec}s`;
    } else {
      syncBtn.disabled = false;
      syncBtn.textContent = '立即同步';
      stopTimers();
    }
  };

  tick();
  if (lockUntilMs > Date.now()) {
    cooldownTimer = setInterval(tick, 1000);
  }
}

function renderState(res) {
  dot.classList.remove('ok', 'err', 'busy');
  const connected = Boolean(res?.connected);
  const busy = Boolean(res?.fetchInProgress);
  const snap = res?.snapshot || null;
  const cfg = res?.config || null;
  const metricMode = cfg?.metricMode === 'used' ? 'used' : 'remaining';

  if (!connected) {
    dot.classList.add('err');
    pillText.textContent = '未连通';
    tierBadge.hidden = true;
    quotaList.hidden = true;
    emptyMsg.hidden = false;
    emptyMsg.textContent = res?.error || '尚未连通本地菜单栏桥接，请点击「检测连接」。';
    callout.hidden = true;
    callout.textContent = '';
    accountMeta.textContent = '静默只读同步 · 零凭证导出';
    accountMeta.title = '';
    timeMeta.textContent = '';
    timeMeta.title = '';
    bindSyncButtonLock(0, false, false);
    return;
  }

  if (busy) {
    dot.classList.add('busy');
    pillText.textContent = '同步中';
  } else {
    dot.classList.add('ok');
    pillText.textContent = '已连通';
  }

  if (snap?.planTier) {
    tierBadge.textContent = snap.planTier;
    tierBadge.hidden = false;
  } else {
    tierBadge.hidden = true;
  }

  const items = Array.isArray(snap?.items) ? snap.items : [];
  const hasHistoricalQuota = items.length > 0;
  if (hasHistoricalQuota) {
    renderQuotaRows(items, metricMode);
    quotaList.hidden = false;
    emptyMsg.hidden = true;
  } else {
    quotaList.hidden = true;
    emptyMsg.hidden = false;
    emptyMsg.textContent = busy
      ? '正在静默读取当前浏览器额度…'
      : '本地菜单栏桥接已就绪，点击「立即同步」获取最新额度。';
  }

  const hasErrorState = Boolean(
    (snap?.status === 'error' || snap?.status === 'stale_error') && (snap?.errorCode || snap?.errorText)
  );
  const errCode = String(snap?.errorCode || '');
  const needsUserIntervention = USER_INTERVENTION_ERRORS.has(errCode);
  const isSilentTransient =
    hasHistoricalQuota && hasErrorState && (!needsUserIntervention || TRANSIENT_SILENT_ERRORS.has(errCode));

  if (hasErrorState && !isSilentTransient) {
    callout.textContent = MINIMAL_INTERVENTION_HINTS[errCode] || snap.errorText || '请检查浏览器登录状态后重试';
    callout.hidden = false;
  } else {
    callout.hidden = true;
    callout.textContent = '';
  }

  accountMeta.textContent = formatAccountLabel(snap?.accountPath, cfg);
  accountMeta.title = snap?.accountPath ? `页面路径：${snap.accountPath}` : '';

  const relativeAge = formatRelativeAge(snap?.updatedAtMs, isSilentTransient);
  timeMeta.textContent = isSilentTransient
    ? (relativeAge ? `${relativeAge} · 本次未更新` : '本次未更新')
    : relativeAge;
  const exactSyncClock = formatExactSyncTime(snap?.updatedAtMs);
  if (isSilentTransient) {
    const syncPart = exactSyncClock ? `上次成功同步：${exactSyncClock}` : '已保留上次同步额度';
    const detailPart = snap?.errorText ? `最近一次静默刷新未更新（${snap.errorText}）` : '最近一次静默刷新未更新，稍后可重试';
    timeMeta.title = `${syncPart} · ${detailPart}`;
  } else {
    timeMeta.title = exactSyncClock ? `上次同步时间：${exactSyncClock}` : '';
  }

  const lockUntilMs = Math.max(snap?.cooldownUntilMs || 0, snap?.backoffUntilMs || 0);
  bindSyncButtonLock(lockUntilMs, true, busy);
}

function queryHost(type) {
  chrome.runtime.sendMessage({ type }, (res) => {
    if (chrome.runtime.lastError) {
      renderState({ connected: false, error: '扩展后台正在唤醒，请重试' });
      return;
    }
    renderState(res);
  });
}

function watchActiveSync() {
  if (pollSyncTimer) clearInterval(pollSyncTimer);
  let ticks = 0;
  pollSyncTimer = setInterval(() => {
    ticks++;
    chrome.runtime.sendMessage({ type: 'popup_status' }, (res) => {
      if (!chrome.runtime.lastError && res) {
        renderState(res);
        if (!res.fetchInProgress || ticks >= 28) {
          clearInterval(pollSyncTimer);
          pollSyncTimer = null;
        }
      }
    });
  }, 600);
}

recheckBtn.addEventListener('click', () => {
  pillText.textContent = '检测中';
  queryHost('popup_reconnect');
});

syncBtn.addEventListener('click', () => {
  syncBtn.disabled = true;
  syncBtn.textContent = '同步中…';
  dot.classList.remove('ok', 'err');
  dot.classList.add('busy');
  pillText.textContent = '同步中';

  chrome.runtime.sendMessage({ type: 'popup_sync' }, (res) => {
    if (chrome.runtime.lastError || !res?.ok) {
      renderState({ connected: false, error: res?.error || '同步请求发送失败' });
      return;
    }
    watchActiveSync();
  });
});

queryHost('popup_status');
