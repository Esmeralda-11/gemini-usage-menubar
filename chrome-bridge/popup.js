const dot = document.getElementById('dot');
const profileLabel = document.getElementById('profileLabel');
const stateLabel = document.getElementById('stateLabel');
const checkBtn = document.getElementById('checkBtn');
const syncBtn = document.getElementById('syncBtn');

let pollTimer = null;

function render(res) {
  dot.className = 'dot';
  if (!res?.connected) {
    dot.classList.add('err');
    profileLabel.textContent = res?.error || '未连通本地宿主';
    profileLabel.title = '';
    stateLabel.textContent = '离线';
    syncBtn.disabled = true;
    syncBtn.textContent = '立即同步';
    return;
  }

  const busy = Boolean(res.inFlight || res.fetchInProgress);
  dot.classList.add(busy ? 'busy' : res.boundProfileDir ? 'ok' : 'err');
  profileLabel.textContent = res.boundDisplayName || res.boundProfileDir || '待菜单栏关联';
  profileLabel.title = res.boundProfileDir ? `配置目录：${res.boundProfileDir}` : '';
  stateLabel.textContent = busy ? '同步中' : res.boundProfileDir ? '已连通' : '未关联';
  syncBtn.disabled = busy || !res.boundProfileDir;
  syncBtn.textContent = busy ? '同步中…' : '立即同步';
}

function query(type) {
  chrome.runtime.sendMessage({ type }, (res) => {
    render(chrome.runtime.lastError ? { connected: false, error: '后台唤醒中' } : res);
  });
}

checkBtn.addEventListener('click', () => {
  stateLabel.textContent = '检测中';
  query('popup_reconnect');
});

syncBtn.addEventListener('click', () => {
  render({
    connected: true,
    boundProfileDir: '-',
    boundDisplayName: profileLabel.textContent,
    inFlight: true,
  });

  chrome.runtime.sendMessage({ type: 'popup_sync' }, (res) => {
    if (chrome.runtime.lastError || !res?.ok) {
      render({ connected: false, error: res?.error || '同步失败' });
      return;
    }

    clearInterval(pollTimer);
    let ticks = 0;
    pollTimer = setInterval(() => {
      chrome.runtime.sendMessage({ type: 'popup_status' }, (status) => {
        if (status) render(status);
        ticks += 1;
        if (ticks >= 40 || (status && !status.inFlight && !status.fetchInProgress)) {
          clearInterval(pollTimer);
        }
      });
    }, 600);
  });
});

query('popup_status');
