// Passive sync + local 1-time hash-nonce profile binding (v4.4.0, zero server transmission)

(function () {
  const rawHash = String(location.hash || '');
  const bindMatch = rawHash.match(/^#gum_bind=([0-9a-f]{16,64})$/i);
  if (bindMatch) {
    const nonce = bindMatch[1].toLowerCase();
    try {
      const p = chrome.runtime.sendMessage({ type: 'claim_bind', nonce });
      if (p && typeof p.catch === 'function') p.catch(() => {});
    } catch {}
    try {
      history.replaceState(null, '', location.pathname + location.search);
    } catch {}
  }

  let attempts = 0;
  let lastSig = '';
  let stableCount = 0;

  const timer = setInterval(() => {
    attempts++;
    const parser = globalThis.__geminiUsageParser;
    if (!parser) {
      if (attempts >= 16) clearInterval(timer);
      return;
    }

    const res = parser.extractUsageFromDOM(document, location, Date.now());
    if (res && res.ready) {
      if (!res.ok) {
        clearInterval(timer);
        const p = chrome.runtime.sendMessage({ type: 'passive_usage', payload: res });
        if (p && typeof p.catch === 'function') p.catch(() => {});
        return;
      }
      const count = Array.isArray(res.items) ? res.items.length : 0;
      const sig = JSON.stringify(res.items);
      stableCount = sig === lastSig ? stableCount + 1 : 1;
      lastSig = sig;
      if (count >= 2 || (attempts >= 8 && stableCount >= 2)) {
        clearInterval(timer);
        const p = chrome.runtime.sendMessage({ type: 'passive_usage', payload: res });
        if (p && typeof p.catch === 'function') p.catch(() => {});
        return;
      }
    }
    if (attempts >= 18) clearInterval(timer);
  }, 450);
})();
