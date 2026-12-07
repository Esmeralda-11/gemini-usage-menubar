// Passive sync v4: delegates directly to shared parser.js (zero code drift)

(function () {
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
        chrome.runtime.sendMessage({ type: 'passive_usage', payload: res }).catch(() => {});
        return;
      }
      const count = Array.isArray(res.items) ? res.items.length : 0;
      const sig = JSON.stringify(res.items);
      stableCount = sig === lastSig ? stableCount + 1 : 1;
      lastSig = sig;
      if (count >= 2 || (attempts >= 8 && stableCount >= 2)) {
        clearInterval(timer);
        chrome.runtime.sendMessage({ type: 'passive_usage', payload: res }).catch(() => {});
        return;
      }
    }
    if (attempts >= 18) clearInterval(timer);
  }, 450);
})();
