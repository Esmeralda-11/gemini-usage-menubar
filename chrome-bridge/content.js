(function () {
  'use strict';

  const bindMatch = String(location.hash || '').match(/^#gum_bind=([0-9a-f]{16,64})$/i);
  if (bindMatch) {
    try {
      chrome.runtime.sendMessage({ type: 'claim_bind', nonce: bindMatch[1].toLowerCase() })?.catch?.(() => {});
    } catch {}
    try {
      history.replaceState(null, '', location.pathname + location.search);
    } catch {}
  }

  let attempts = 0;
  let lastSig = '';
  let stable = 0;

  function sendPassiveUsage(payload) {
    clearInterval(timer);
    try {
      chrome.runtime.sendMessage({ type: 'passive_usage', payload })?.catch?.(() => {});
    } catch {}
  }

  const timer = setInterval(() => {
    attempts += 1;
    const parser = globalThis.__geminiUsageParser;
    if (!parser) {
      if (attempts >= 16) clearInterval(timer);
      return;
    }

    const result = parser.extractUsageFromDOM(document, location, Date.now());
    if (result?.ready) {
      if (!result.ok) {
        sendPassiveUsage(result);
        return;
      }

      const count = Array.isArray(result.items) ? result.items.length : 0;
      const sig = JSON.stringify(result.items);
      stable = sig === lastSig ? stable + 1 : 1;
      lastSig = sig;

      if (count >= 2 || (attempts >= 8 && stable >= 2)) {
        sendPassiveUsage(result);
        return;
      }
    }

    if (attempts >= 18) {
      clearInterval(timer);
    }
  }, 450);
})();
