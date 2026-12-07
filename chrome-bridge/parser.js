/**
 * Shared Gemini Usage DOM Parser & Mathematical Invariant Normalizer (v4.3.1).
 * Single source of truth used by:
 *   - chrome-bridge/background.js (active reuse / silent fetch)
 *   - chrome-bridge/content.js (passive sync)
 *   - bridge/bridge-host.mjs (host-side contract enforcement)
 *   - tests/run-tests.mjs (real-DOM fixture test suite)
 *
 * Hard invariants:
 *   1. Zero dependency on <main>, layout geometry (getBoundingClientRect), or obfuscated CSS class names.
 *   2. Safe in unactivated/throttled background tabs (visibilityState === "hidden", 0x0 rects, paused rAF opacity:0).
 *   3. Mathematically guarantees items.length <= 2 with strictly unique windowKind in {"current", "weekly"}.
 *   4. Never leaks sidebar chat titles or email addresses into snapshot.json or diag.
 *   5. Never excludes Angular Material full-page layout wrappers (*-container, *-content, *-wrapper, *-shell, *-layout, *-viewport, *-main, *-body).
 *   6. Pierces open shadowRoots for both progressbars and clean text lines, allows aria-hidden="true" on visible progressbars themselves,
 *      falls back to sidebar-immune structured text extraction (Strategy 2), and returns zero-privacy numeric diag on { ready: false }.
 */
(function (rootScope) {
  'use strict';

  const EXCLUDED_NO_ARIA_HIDDEN_SELECTOR = [
    'nav',
    'aside',
    'header',
    'footer',
    'script',
    'style',
    'noscript',
    'svg',
    'canvas',
    'iframe',
    'template',
    'mat-icon',
    '.material-icons',
    '.material-symbols-outlined',
    '.material-symbols-rounded',
    '.material-symbols-sharp',
    '.google-symbols',
    '.google-material-icons',
    '.cdk-overlay-container',
    '[hidden]',
    '[inert]',
    '[role="navigation"]',
    '[role="banner"]',
    '[role="complementary"]',
    '[role="contentinfo"]',
    '[role="dialog"]',
    '[role="alertdialog"]',
    '[role="menu"]',
    '[role="listbox"]',
    '[role="tooltip"]',
    '[aria-modal="true"]',
  ].join(',');

  // Matches genuine sidebar/drawer/chat-history panels (e.g. mat-sidenav, bard-sidenav, mat-drawer, side-nav, sidebar, chat-history, conversation-list)
  // while NEVER matching outer/content layout containers (*-container, *-content, *-wrapper, *-shell, *-layout, *-viewport, *-main, *-body).
  const SIDEBAR_TAG_RE =
    /(?:^|-)(sidenav|sidebar|side-nav|side-navigation|drawer|chat-history|conversations?-list)(?!-(?:[a-z0-9]+-)*(?:container|content|wrapper|shell|layout|viewport|main|body)(?:$|-))(?:$|-)/i;
  const PROGRESS_HOST_TAG_RE = /^(?:mat-progress-bar|md-linear-progress|mwc-linear-progress)$/i;

  const SPINNER_RE = /(spinner|loader|skeleton|shimmer|indeterminate)/i;
  const JUNK_LINE_RE =
    /^(info|info_outline|help|help_outline|open_in_new|refresh|error|warning|check|close|more_vert|expand_more|expand_less|menu|Gemini|设置|Settings|帮助|Help|了解详情|Learn more)$/i;

  const USAGE_ANCHOR_HINT_RE = /(当前用量|每周限额|每周用量|current\s+usage|weekly\s+limit|weekly\s+usage)/i;
  const EXACT_WEEKLY_TITLE_RE = /^(每周用量|本周用量|每周上限|每周限额|每周额度|周用量|weekly\s+usage|weekly\s+limit|7[\s-]*day\s+usage)$/i;
  const EXACT_CURRENT_TITLE_RE = /^(当前用量|当前上限|当前额度|当前使用量|本次用量|current\s+usage|current\s+limit|session\s+usage|5[\s-]*hour\s+usage)$/i;
  const WEEKLY_HEADING_RE = /(?:^|[\s·：:])(每周用量|每周限额|每周上限|每周额度|每周|本周|周用量|周限额|7\s*天|weekly(?:\s+usage|\s+limit)?|7[\s-]*day)/i;
  const CURRENT_HEADING_RE = /(?:^|[\s·：:])(当前用量|当前上限|当前额度|当前|本次|5\s*小时|current(?:\s+usage|\s+limit)?|5[\s-]*hour|session(?:\s+usage|\s+limit)?)/i;
  const PROSE_SUBTITLE_RE = /(计入|同时|受.*约束|消耗|模型|提示|注意|说明|includes?|counts?\s+toward|subject\s+to)/i;
  const RESET_LINE_RE = /(重置|刷新|恢复|reset|refresh|renew)/i;
  const BARE_RESET_PREFIX_RE = /^(重置时间|重置于|将于|恢复时间|resets?(?:\s+(?:at|on|in))?)$/i;
  const EXPLICIT_QUOTA_PCT_LINE_RE =
    /^(?:(?:已使用|已用|剩余)\s*\d{1,3}(?:\.\d+)?\s*%|\d{1,3}(?:\.\d+)?\s*%\s*(?:used|remaining|left|available|已使用|已用|剩余))$/i;
  const QUOTA_ALLOWLIST_RE = /(当前用量|每周用量|每周限额|额度|用量|上限|限额|剩余|已使用|已用|重置|usage|limit|quota|remaining|reset)/i;
  const QUOTA_SUBSTANCE_RE = /(\d|已达|上限已满|重置于|后重置|remaining|used|resets?\s+(?:in|at|on)|limit\s+reached)/i;
  const BARE_HEADER_RE = /^(用量限额|用量与限额|用量|额度|usage|usage\s+and\s+limits|usage\s+limits?)$/i;
  const UPSTREAM_ERROR_RE = /(出了点问题|something went wrong|try again later|请稍后重试|请重试)/i;
  const VALID_USAGE_PATH_RE = /^(?:\/u\/\d+)?\/usage$/;
  const PCT_EXTRACT_RE = /(?:^|[^\d.])(\d{1,3})(?:\.\d+)?\s*%/;

  function redactEmail(s) {
    return String(s || '')
      .replace(/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/g, '')
      .replace(/\s+/g, ' ')
      .trim();
  }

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

  function safeDiagPath(pathname) {
    const p = String(pathname || '');
    if (!p) return '';
    if (VALID_USAGE_PATH_RE.test(p)) return p;
    return '/non_usage';
  }

  /**
   * Steps one level up in the composed DOM + open ShadowRoot tree.
   */
  function getParentInComposedTree(node) {
    if (!node) return null;
    if (node.parentNode) return node.parentNode;
    if (node.host) return node.host;
    if (node.parentElement) return node.parentElement;
    const root = typeof node.getRootNode === 'function' ? node.getRootNode() : null;
    return root && root !== node && root.host ? root.host : null;
  }

  function getParentElementOrHost(node) {
    let cur = getParentInComposedTree(node);
    while (cur && cur.nodeType !== 1) {
      cur = getParentInComposedTree(cur);
    }
    return cur || null;
  }

  function shadowContains(container, descendant) {
    if (!container || !descendant) return false;
    let cur = descendant;
    while (cur) {
      if (cur === container) return true;
      cur = getParentInComposedTree(cur);
    }
    return false;
  }

  function getComposedPath(node) {
    const path = [];
    let cur = node;
    while (cur) {
      path.push(cur);
      cur = getParentInComposedTree(cur);
    }
    path.reverse();
    return path;
  }

  /**
   * Shadow-piercing pre-order document position check: returns true iff nodeA precedes nodeB.
   * Consistent across native browser ShadowRoot boundaries and synthetic test DOM trees.
   */
  function isNodePreceding(nodeA, nodeB) {
    if (!nodeA || !nodeB || nodeA === nodeB) return false;
    const pathA = getComposedPath(nodeA);
    const pathB = getComposedPath(nodeB);
    const minLen = Math.min(pathA.length, pathB.length);
    let divergeIdx = -1;
    for (let i = 0; i < minLen; i++) {
      if (pathA[i] !== pathB[i]) {
        divergeIdx = i;
        break;
      }
    }
    if (divergeIdx === -1) {
      return pathA.length < pathB.length;
    }
    const common = divergeIdx > 0 ? pathA[divergeIdx - 1] : null;
    const branchA = pathA[divergeIdx];
    const branchB = pathB[divergeIdx];
    if (common) {
      if (common.shadowRoot === branchA && common.shadowRoot !== branchB) return true;
      if (common.shadowRoot === branchB && common.shadowRoot !== branchA) return false;
      const kids = common.childNodes;
      if (kids) {
        let idxA = -1;
        let idxB = -1;
        for (let i = 0; i < kids.length; i++) {
          if (kids[i] === branchA) idxA = i;
          if (kids[i] === branchB) idxB = i;
        }
        if (idxA !== -1 && idxB !== -1) return idxA < idxB;
      }
    }
    if (typeof branchB.compareDocumentPosition === 'function') {
      return Boolean(branchB.compareDocumentPosition(branchA) & 2);
    }
    return false;
  }

  function isProgressBarElement(el) {
    if (!el || el.nodeType !== 1) return false;
    const role = (el.getAttribute && el.getAttribute('role')) || '';
    const tag = (el.tagName || '').toLowerCase();
    return role.toLowerCase() === 'progressbar' || tag === 'progress';
  }

  function isProgressBarOrHostElement(el) {
    if (isProgressBarElement(el)) return true;
    if (!el || el.nodeType !== 1) return false;
    return PROGRESS_HOST_TAG_RE.test(String(el.tagName || ''));
  }

  function isClosedDialog(el) {
    if ((el.tagName || '').toUpperCase() !== 'DIALOG') return false;
    if (el.open === true) return false;
    return !el.getAttribute || el.getAttribute('open') === null;
  }

  const LAYOUT_SHELL_SUFFIX_RE =
    /-(?:container|content|wrapper|shell|layout|viewport|main|body)$/i;

  function isSidebarPanelElement(el) {
    if (!el || el.nodeType !== 1) return false;
    const tag = String(el.tagName || '').toLowerCase();
    if (!tag || LAYOUT_SHELL_SUFFIX_RE.test(tag)) return false;
    if (!SIDEBAR_TAG_RE.test(tag)) return false;
    // Never mistake an outer layout shell (e.g. <side-navigation-v2>) for a leaf sidebar panel
    // if it wraps <main>, [role="main"], or a nested sidebar panel child!
    if (
      typeof el.querySelector === 'function' &&
      el.querySelector('main, [role="main"], mat-sidenav, bard-sidenav, mat-drawer, chat-history, conversation-list')
    ) {
      return false;
    }
    return true;
  }

  function isExcludedElement(el, allowSelfAriaHidden = false) {
    if (!el || el.nodeType !== 1) return false;
    if (isSidebarPanelElement(el)) return true;
    if (isClosedDialog(el)) return true;
    if (!allowSelfAriaHidden && el.getAttribute && el.getAttribute('aria-hidden') === 'true') {
      return true;
    }
    const role = (el.getAttribute && el.getAttribute('role')) || '';
    if (/^(navigation|banner|complementary|contentinfo|dialog|alertdialog|menu|listbox|tooltip)$/i.test(role)) {
      return true;
    }
    if (el.matches && el.matches(EXCLUDED_NO_ARIA_HIDDEN_SELECTOR)) return true;
    return false;
  }

  function hasExcludedAncestor(el, stopAt) {
    let cur = getParentElementOrHost(el);
    while (cur && cur !== stopAt) {
      if (isExcludedElement(cur, isProgressBarOrHostElement(cur))) return true;
      cur = getParentElementOrHost(cur);
    }
    return false;
  }

  function isElementStyleHidden(el, win) {
    if (
      el.style &&
      (el.style.display === 'none' ||
        el.style.visibility === 'hidden' ||
        el.style.visibility === 'collapse')
    ) {
      return true;
    }
    if (win && typeof win.getComputedStyle === 'function') {
      const st = win.getComputedStyle(el);
      if (st && (st.display === 'none' || st.visibility === 'hidden' || st.visibility === 'collapse')) {
        return true;
      }
    }
    return false;
  }

  /**
   * Background-tab-safe semantic & CSS visibility check.
   * When allowSelfAriaHidden is true (strictly for [role="progressbar"] / <progress> elements and their progress host tag),
   * allows aria-hidden="true" on the progress bar / host itself while enforcing strict visibility & aria-hidden checks on all ancestors.
   */
  function isElementVisible(el, doc, allowSelfAriaHidden = false) {
    if (!el || el.nodeType !== 1) return false;
    const win = doc && doc.defaultView;
    let cur = el;
    while (cur) {
      if (cur.nodeType === 1) {
        if (cur.hidden === true || (cur.getAttribute && cur.getAttribute('hidden') !== null)) return false;
        if (cur.inert === true || (cur.getAttribute && cur.getAttribute('inert') !== null)) return false;
        const skipAriaHidden = allowSelfAriaHidden && (cur === el || isProgressBarOrHostElement(cur));
        if (!skipAriaHidden && cur.getAttribute && cur.getAttribute('aria-hidden') === 'true') return false;
        if (isClosedDialog(cur)) return false;
        if (isElementStyleHidden(cur, win)) return false;
      }
      cur = getParentElementOrHost(cur);
    }
    return true;
  }

  function parsePercentFromText(str) {
    const m = String(str || '').match(PCT_EXTRACT_RE);
    if (!m) return null;
    const val = parseInt(m[1], 10);
    if (!Number.isFinite(val) || val < 0 || val > 100) return null;
    return val;
  }

  /**
   * Pierces light DOM and open shadowRoots recursively while skipping excluded subtrees,
   * hidden nodes, <button> controls, icon ligatures, and redacting emails.
   */
  function collectCleanTextEntries(container, doc) {
    if (!container) return [];
    const entries = [];
    const win = doc && doc.defaultView;

    const visitChildren = (parent) => {
      if (!parent) return;
      if (parent.shadowRoot) {
        visitChildren(parent.shadowRoot);
      }
      const children = parent.childNodes;
      if (!children) return;
      for (let i = 0; i < children.length; i++) {
        const node = children[i];
        if (!node) continue;
        if (node.nodeType === 1) {
          if (
            isExcludedElement(node, false) ||
            (node.tagName || '').toUpperCase() === 'BUTTON' ||
            isElementStyleHidden(node, win)
          ) {
            continue;
          }
          visitChildren(node);
        } else if (node.nodeType === 3) {
          const text = redactEmail(node.nodeValue || '');
          if (text && !JUNK_LINE_RE.test(text)) {
            entries.push({ text, node });
          }
        }
      }
    };

    if (container.nodeType === 1) {
      if (
        isExcludedElement(container, false) ||
        (container.tagName || '').toUpperCase() === 'BUTTON' ||
        isElementStyleHidden(container, win)
      ) {
        return entries;
      }
    }
    visitChildren(container);
    return entries;
  }

  function getImmediateShadowHost(node) {
    const root = typeof node?.getRootNode === 'function' ? node.getRootNode() : null;
    if (root && root.host) return root.host;
    let cur = node;
    while (cur) {
      if (cur.host) return cur.host;
      cur = cur.parentNode;
    }
    return null;
  }

  function getSingleBarShadowHost(bar, allBars) {
    const host = getImmediateShadowHost(bar);
    if (!host) return null;
    const count = allBars.filter((b) => shadowContains(host, b)).length;
    return count <= 1 ? host : null;
  }

  function isIndeterminateBar(bar, barHost, doc) {
    const tag = (bar.tagName || '').toLowerCase();
    const cls = typeof bar.className === 'string' ? bar.className : '';
    const hostTag = barHost ? (barHost.tagName || '').toLowerCase() : '';
    const hostCls = barHost && typeof barHost.className === 'string' ? barHost.className : '';

    const mode = (
      (bar.getAttribute && (bar.getAttribute('mode') || bar.getAttribute('data-mode'))) ||
      (barHost && barHost.getAttribute && (barHost.getAttribute('mode') || barHost.getAttribute('data-mode'))) ||
      ''
    ).toLowerCase();

    if (mode === 'indeterminate' || mode === 'query' || mode === 'buffer') return true;
    if (bar.getAttribute && bar.getAttribute('aria-busy') === 'true') return true;
    if (SPINNER_RE.test(tag) || SPINNER_RE.test(cls) || SPINNER_RE.test(hostTag) || SPINNER_RE.test(hostCls)) {
      return true;
    }

    const ariaNow =
      (bar.getAttribute && bar.getAttribute('aria-valuenow')) ??
      (barHost && barHost.getAttribute ? barHost.getAttribute('aria-valuenow') : null);
    const ariaText =
      (bar.getAttribute && bar.getAttribute('aria-valuetext')) ??
      (barHost && barHost.getAttribute ? barHost.getAttribute('aria-valuetext') : null);
    const nativeVal = tag === 'progress' && bar.getAttribute ? bar.getAttribute('value') : null;

    if (ariaNow === null && ariaText === null && nativeVal === null) {
      let probe = getParentElementOrHost(bar);
      let foundPct = false;
      for (let depth = 0; depth < 5 && probe && probe !== (doc && doc.body); depth++) {
        const localEntries = collectCleanTextEntries(probe, doc);
        if (localEntries.some((e) => parsePercentFromText(e.text) !== null)) {
          foundPct = true;
          break;
        }
        probe = getParentElementOrHost(probe);
      }
      if (!foundPct) return true;
    }
    return false;
  }

  /**
   * Discovers progress bars across light DOM and open shadowRoots while skipping excluded/hidden subtrees.
   * Allows aria-hidden="true" on [role="progressbar"] / <progress> themselves when all ancestors are visible and non-excluded.
   * Returns { rawCount: number, validEntries: Array<{ bar, anchor }>, hasLoadingSpinner: boolean }.
   */
  function discoverProgressBars(doc) {
    const rawEntries = [];
    const walk = (root, lightAnchor) => {
      if (!root) return;
      const children = root.childNodes;
      if (!children) return;
      for (let i = 0; i < children.length; i++) {
        const node = children[i];
        if (!node || node.nodeType !== 1) continue;

        const allowSelfAriaHidden = isProgressBarOrHostElement(node);
        if (isExcludedElement(node, allowSelfAriaHidden) || !isElementVisible(node, doc, allowSelfAriaHidden)) {
          continue;
        }

        const curLightAnchor = lightAnchor || node;
        const isBar = isProgressBarElement(node);
        if (isBar) {
          rawEntries.push({ bar: node, anchor: curLightAnchor });
        }

        const selfHasAriaHidden = Boolean(node.getAttribute && node.getAttribute('aria-hidden') === 'true');
        if (node.shadowRoot && (!selfHasAriaHidden || allowSelfAriaHidden)) {
          walk(node.shadowRoot, curLightAnchor);
        }
        if (!selfHasAriaHidden || isBar) {
          walk(node, lightAnchor);
        }
      }
    };

    if (doc && doc.body) {
      if (doc.body.shadowRoot) {
        walk(doc.body.shadowRoot, doc.body);
      }
      walk(doc.body, null);
    }

    const allRawBars = rawEntries.map((e) => e.bar);
    let hasLoadingSpinner = false;
    const candidates = [];
    for (const entry of rawEntries) {
      if (isExcludedElement(entry.bar, true) || hasExcludedAncestor(entry.bar, doc.body)) continue;
      const barHost = getSingleBarShadowHost(entry.bar, allRawBars);
      if (isIndeterminateBar(entry.bar, barHost, doc)) {
        hasLoadingSpinner = true;
        continue;
      }
      candidates.push(entry);
    }

    const validEntries = candidates.filter(
      (item) =>
        !candidates.some(
          (other) => other !== item && shadowContains(other.bar, item.bar)
        )
    );

    return { rawCount: rawEntries.length, validEntries, hasLoadingSpinner };
  }

  function findLCA(nodes) {
    if (!nodes || nodes.length === 0) return null;
    if (nodes.length === 1) return getParentElementOrHost(nodes[0]) || nodes[0];
    const chains = nodes.map((n) => {
      const chain = [];
      let cur = n;
      while (cur) {
        if (cur.nodeType === 1) chain.push(cur);
        cur = getParentElementOrHost(cur);
      }
      return chain.reverse();
    });
    let lca = null;
    const minLen = Math.min(...chains.map((c) => c.length));
    for (let i = 0; i < minLen; i++) {
      const candidate = chains[0][i];
      if (chains.every((c) => c[i] === candidate)) {
        lca = candidate;
      } else {
        break;
      }
    }
    return lca;
  }

  function parseResetAtMs(resetText, nowMs) {
    if (!resetText) return null;
    const now = new Date(nowMs);
    const text = String(resetText).trim();

    // 1. Relative Chinese: "3 小时 27 分后" / "1 天 2 小时后"
    const relZh = text.match(/(?:(\d+)\s*天)?\s*(?:(\d+)\s*小时)?\s*(?:(\d+)\s*分(?:钟)?)?后/);
    if (relZh && (relZh[1] || relZh[2] || relZh[3])) {
      const addMs =
        (parseInt(relZh[1] || '0', 10) * 86400 +
          parseInt(relZh[2] || '0', 10) * 3600 +
          parseInt(relZh[3] || '0', 10) * 60) * 1000;
      if (addMs > 0 && addMs <= 31 * 86400_000) return nowMs + addMs;
    }

    // 2. Relative English: "in 1 hr, 30 mins" / "in 2 hours and 15 minutes"
    const relEn = text.match(
      /in\s+(?:(\d+)\s*d(?:ays?)?)?(?:[\s,]+(?:and\s+)?)?(?:(\d+)\s*h(?:ours?|rs?)?)?(?:[\s,]+(?:and\s+)?)?(?:(\d+)\s*m(?:ins?|inutes?)?)?/i
    );
    if (relEn && (relEn[1] || relEn[2] || relEn[3])) {
      const addMs =
        (parseInt(relEn[1] || '0', 10) * 86400 +
          parseInt(relEn[2] || '0', 10) * 3600 +
          parseInt(relEn[3] || '0', 10) * 60) * 1000;
      if (addMs > 0 && addMs <= 31 * 86400_000) return nowMs + addMs;
    }

    // Parse clock time HH:mm with strict validation
    let hour = null;
    let minute = 0;
    const clockMatch = text.match(/(上午|下午|凌晨|晚上|午夜)?\s*(\d{1,2})\s*[:：]\s*(\d{2})\s*(AM|PM)?/i);
    if (clockMatch) {
      let h = parseInt(clockMatch[2], 10);
      const m = parseInt(clockMatch[3], 10);
      const zhPeriod = clockMatch[1] || '';
      const enPeriod = (clockMatch[4] || '').toUpperCase();
      if (m <= 59 && h <= 23) {
        if ((enPeriod === 'PM' || zhPeriod === '下午' || zhPeriod === '晚上') && h < 12) {
          h += 12;
        } else if ((enPeriod === 'AM' || zhPeriod === '凌晨' || zhPeriod === '午夜' || zhPeriod === '晚上') && h === 12) {
          h = 0;
        }
        hour = h;
        minute = m;
      }
    }

    // 3. Explicit Chinese date: "12月8日 06:00" / "12月9日2:42"
    const zhDate = text.match(/(\d{1,2})\s*月\s*(\d{1,2})\s*[日号]/);
    if (zhDate) {
      const m = parseInt(zhDate[1], 10) - 1;
      const d = parseInt(zhDate[2], 10);
      if (m >= 0 && m <= 11 && d >= 1 && d <= 31) {
        const target = new Date(now.getFullYear(), m, d, hour ?? 0, minute, 0, 0);
        if (nowMs - target.getTime() > 180 * 86400_000) target.setFullYear(target.getFullYear() + 1);
        return target.getTime();
      }
    }

    // 4. Explicit English month date: "Dec 8, 6:00 AM"
    const monthNames = {
      jan: 0, feb: 1, mar: 2, apr: 3, may: 4, jun: 5,
      jul: 6, aug: 7, sep: 8, oct: 9, nov: 10, dec: 11,
    };
    const enDate = text.match(/\b(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)[a-z]*\.?\s+(\d{1,2})\b/i);
    if (enDate) {
      const m = monthNames[enDate[1].slice(0, 3).toLowerCase()];
      const d = parseInt(enDate[2], 10);
      if (d >= 1 && d <= 31) {
        const target = new Date(now.getFullYear(), m, d, hour ?? 0, minute, 0, 0);
        if (nowMs - target.getTime() > 180 * 86400_000) target.setFullYear(target.getFullYear() + 1);
        return target.getTime();
      }
    }

    // 5. Weekday: "周一 06:00" / "Mon, 6:00 AM"
    const zhWeekMap = { 日: 0, 天: 0, 一: 1, 二: 2, 三: 3, 四: 4, 五: 5, 六: 6 };
    const enWeekMap = { sun: 0, mon: 1, tue: 2, wed: 3, thu: 4, fri: 5, sat: 6 };
    let targetDow = null;
    const zhDow = text.match(/(?:周|星期)([日天一二三四五六])/);
    if (zhDow) targetDow = zhWeekMap[zhDow[1]];
    if (targetDow === null) {
      const enDow = text.match(/\b(Sun|Mon|Tue|Wed|Thu|Fri|Sat)[a-z]*\b/i);
      if (enDow) targetDow = enWeekMap[enDow[1].slice(0, 3).toLowerCase()];
    }
    if (targetDow !== null) {
      const deltaDays = (targetDow - now.getDay() + 7) % 7;
      const target = new Date(now.getFullYear(), now.getMonth(), now.getDate() + deltaDays, hour ?? 0, minute, 0, 0);
      if (target.getTime() <= nowMs - 15 * 60_000) target.setDate(target.getDate() + 7);
      return target.getTime();
    }

    // 6. Clock-only (today / tomorrow): keep recent <=15m past times as expired instead of wrapping +24h
    if (hour !== null) {
      const isTomorrow = /明天|明日|tomorrow/i.test(text);
      const target = new Date(
        now.getFullYear(),
        now.getMonth(),
        now.getDate() + (isTomorrow ? 1 : 0),
        hour,
        minute,
        0,
        0
      );
      if (!isTomorrow && target.getTime() < nowMs - 15 * 60_000) {
        target.setDate(target.getDate() + 1);
      }
      return target.getTime();
    }

    return null;
  }

  function hasMultiDayResetMarker(resetText) {
    return /(\d{1,2}\s*月\s*\d{1,2}|\b(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)\b|(?:周|星期)[日天一二三四五六]|\b(Sun|Mon|Tue|Wed|Thu|Fri|Sat)[a-z]*\b|\d+\s*(?:天|d(?:ays?)?))/i.test(
      String(resetText || '')
    );
  }

  /**
   * Mathematical invariant normalizer:
   * - Collapses exact duplicates
   * - Guarantees unique windowKind in {"current", "weekly"} and items.length <= 2
   * - Resolves same-kind collisions via resetAtMs & multi-day markers
   * - Sorts canonically: ["current", "weekly"]
   */
  function normalizeUsageItems(rawItems, nowMs = Date.now()) {
    if (!Array.isArray(rawItems) || rawItems.length === 0) return [];

    const cleaned = [];
    const seenExact = new Set();
    for (const raw of rawItems) {
      if (!raw || typeof raw !== 'object') continue;
      const pctNum = Number(raw.percent);
      if (!Number.isFinite(pctNum)) continue;
      const percent = Math.min(100, Math.max(0, Math.round(pctNum)));
      const valueKind = raw.valueKind === 'remaining' ? 'remaining' : 'used';
      const resetText = redactEmail(raw.resetText || '').slice(0, 80);
      const resetAtMs =
        typeof raw.resetAtMs === 'number' && Number.isFinite(raw.resetAtMs) && raw.resetAtMs > 0
          ? raw.resetAtMs
          : parseResetAtMs(resetText, nowMs);

      let windowKind = raw.windowKind === 'weekly' || raw.windowKind === 'current' ? raw.windowKind : null;
      const headingExplicit = Boolean(raw._headingExplicit);

      const exactKey = `${percent}|${valueKind}|${resetText}|${resetAtMs ? Math.round(resetAtMs / 60_000) : 'none'}`;
      if (seenExact.has(exactKey)) continue;
      seenExact.add(exactKey);

      cleaned.push({ windowKind, percent, valueKind, resetText, resetAtMs, _headingExplicit: headingExplicit });
    }

    if (cleaned.length === 0) return [];

    if (cleaned.length === 1) {
      const it = cleaned[0];
      const deltaMs = it.resetAtMs ? it.resetAtMs - nowMs : null;
      const looksShortCycle = deltaMs !== null && deltaMs <= 6 * 3600_000 && !hasMultiDayResetMarker(it.resetText);
      if (!it.windowKind || (!it._headingExplicit && it.windowKind === 'weekly' && looksShortCycle)) {
        it.windowKind = looksShortCycle ? 'current' : (it.windowKind || 'current');
      }
      return [{
        windowKind: it.windowKind,
        label: it.windowKind === 'weekly' ? '每周用量' : '当前用量',
        percent: it.percent,
        valueKind: it.valueKind,
        resetText: it.resetText,
        resetAtMs: it.resetAtMs,
      }];
    }

    const pair = cleaned.slice(0, 2);
    const [a, b] = pair;

    const scoreAsWeekly = (it) => {
      let score = 0;
      if (it.windowKind === 'weekly' && it._headingExplicit) score += 100;
      if (it.windowKind === 'current' && it._headingExplicit) score -= 100;
      if (hasMultiDayResetMarker(it.resetText)) score += 40;
      if (it.resetAtMs) {
        const deltaH = (it.resetAtMs - nowMs) / 3600_000;
        if (deltaH > 12) score += 30;
        else if (deltaH <= 6) score -= 30;
      }
      return score;
    };

    if (!a.windowKind || !b.windowKind || a.windowKind === b.windowKind) {
      if (a.resetAtMs && b.resetAtMs && Math.abs(a.resetAtMs - b.resetAtMs) > 30 * 60_000) {
        if (a.resetAtMs < b.resetAtMs) {
          a.windowKind = 'current';
          b.windowKind = 'weekly';
        } else {
          a.windowKind = 'weekly';
          b.windowKind = 'current';
        }
      } else if (scoreAsWeekly(a) > scoreAsWeekly(b)) {
        a.windowKind = 'weekly';
        b.windowKind = 'current';
      } else {
        a.windowKind = 'current';
        b.windowKind = 'weekly';
      }
    }

    const byKind = new Map();
    for (const it of pair) {
      if (!byKind.has(it.windowKind)) {
        byKind.set(it.windowKind, {
          windowKind: it.windowKind,
          label: it.windowKind === 'weekly' ? '每周用量' : '当前用量',
          percent: it.percent,
          valueKind: it.valueKind,
          resetText: it.resetText,
          resetAtMs: it.resetAtMs,
        });
      }
    }

    const result = [];
    if (byKind.has('current')) result.push(byKind.get('current'));
    if (byKind.has('weekly')) result.push(byKind.get('weekly'));
    return result;
  }

  function classifyHeadingLine(rawLine) {
    const t = String(rawLine || '').trim();
    if (!t || t.length > 36 || BARE_HEADER_RE.test(t) || RESET_LINE_RE.test(t)) return null;
    if (EXACT_CURRENT_TITLE_RE.test(t)) return { kind: 'current', explicit: true, exact: true };
    if (EXACT_WEEKLY_TITLE_RE.test(t)) return { kind: 'weekly', explicit: true, exact: true };
    if (/[，。,.！!？?；;]/.test(t) || PROSE_SUBTITLE_RE.test(t)) return null;
    if (/^\d{1,3}(?:\.\d+)?\s*%$/.test(t)) return null;
    if (t.length > 28 && parsePercentFromText(t) === null) return null;

    const isCur = CURRENT_HEADING_RE.test(t);
    const isWk = WEEKLY_HEADING_RE.test(t);
    if (isCur && !isWk) return { kind: 'current', explicit: true, exact: false };
    if (isWk && !isCur) return { kind: 'weekly', explicit: true, exact: false };
    return null;
  }

  function extractResetFromSlice(lines, startIdx, endIdx, blockedSet, nowMs) {
    for (let i = startIdx; i <= endIdx; i++) {
      if (blockedSet && blockedSet.has(i)) continue;
      const l = lines[i];
      if (!l || l.length > 80 || !RESET_LINE_RE.test(l)) continue;

      const canUseNext = (idx) =>
        idx <= endIdx &&
        (!blockedSet || !blockedSet.has(idx)) &&
        lines[idx] &&
        lines[idx].length <= 40 &&
        classifyHeadingLine(lines[idx]) === null &&
        parsePercentFromText(lines[idx]) === null;

      if (/[：:]\s*$/.test(l) && canUseNext(i + 1)) {
        return { resetText: `${l}${lines[i + 1]}`, consumed: [i, i + 1] };
      }
      if (BARE_RESET_PREFIX_RE.test(l.trim())) {
        if (i + 2 <= endIdx && /^[:：]$/.test((lines[i + 1] || '').trim()) && canUseNext(i + 2)) {
          return { resetText: `${l}：${lines[i + 2]}`, consumed: [i, i + 1, i + 2] };
        }
        if (canUseNext(i + 1)) {
          const candidate = /[a-z]/i.test(l) ? `${l} ${lines[i + 1]}` : `${l}：${lines[i + 1]}`;
          if (parseResetAtMs(candidate, nowMs) !== null) {
            return { resetText: candidate, consumed: [i, i + 1] };
          }
        }
      }
      return { resetText: l, consumed: [i] };
    }
    return { resetText: '', consumed: [] };
  }

  const RESCUE_HARD_SKIP_SELECTOR = [
    'script',
    'style',
    'noscript',
    'svg',
    'canvas',
    'template',
    'mat-icon',
    '.material-icons',
    '.material-symbols-outlined',
    '.material-symbols-rounded',
    '.material-symbols-sharp',
    '.google-symbols',
    '.google-material-icons',
    'nav',
    'aside',
    'header',
    'footer',
    '[inert]',
    '[role="navigation"]',
    '[role="banner"]',
    '[role="complementary"]',
    '[role="contentinfo"]',
    '[role="menu"]',
    '[role="listbox"]',
    '[role="tooltip"]',
  ].join(',');

  function isElementDisplayNone(el, win) {
    if (el.style && el.style.display === 'none') return true;
    if (win && typeof win.getComputedStyle === 'function') {
      const st = win.getComputedStyle(el);
      if (st && st.display === 'none') return true;
    }
    return false;
  }

  /**
   * Layer 2 rescue text collector (used ONLY when Layer 1 yields 0 items, e.g. overlay/dialog shell;
   * NEVER reads raw doc.body.innerText and NEVER populates summaryLines).
   */
  function collectRescueTextLines(doc) {
    if (!doc || !doc.body) return [];
    const lines = [];

    const walkRoot = (root, curDoc) => {
      if (!root) return;
      const win = curDoc && curDoc.defaultView;
      const visit = (parent) => {
        if (!parent) return;
        if (parent.shadowRoot) visit(parent.shadowRoot);
        const children = parent.childNodes;
        if (!children) return;
        for (let i = 0; i < children.length; i++) {
          const node = children[i];
          if (!node) continue;
          if (node.nodeType === 1) {
            const tag = (node.tagName || '').toLowerCase();
            if (tag === 'iframe') {
              try {
                if (node.contentDocument && node.contentDocument.body) {
                  walkRoot(node.contentDocument.body, node.contentDocument);
                }
              } catch {}
              continue;
            }
            if (isSidebarPanelElement(node) || isClosedDialog(node)) continue;
            if (node.hidden === true || (node.getAttribute && node.getAttribute('hidden') !== null)) continue;
            if (node.inert === true || (node.getAttribute && node.getAttribute('inert') !== null)) continue;
            if (isElementDisplayNone(node, win)) continue;
            if (node.matches && node.matches(RESCUE_HARD_SKIP_SELECTOR)) continue;
            visit(node);
          } else if (node.nodeType === 3) {
            const text = redactEmail(node.nodeValue || '');
            if (text && !JUNK_LINE_RE.test(text)) {
              lines.push(text);
            }
          }
        }
      };
      visit(root);
    };

    walkRoot(doc.body, doc);
    return lines;
  }

  function inferValueKindFromWindow(lines, pctIdx, low, high) {
    const pctLine = lines[pctIdx] || '';
    if (/剩余|remaining|left|available/i.test(pctLine)) return 'remaining';
    if (/已使用|已用|used|consumed/i.test(pctLine)) return 'used';

    for (const adj of [pctIdx + 1, pctIdx - 1]) {
      if (adj >= low && adj <= high) {
        const adjLine = (lines[adj] || '').trim();
        if (/^(剩余|remaining|left|available)$/i.test(adjLine)) return 'remaining';
        if (/^(已使用|已用|used|consumed)$/i.test(adjLine)) return 'used';
      }
    }

    const joined = lines.slice(low, high + 1).join(' ');
    return /剩余|remaining|left|available/i.test(joined) ? 'remaining' : 'used';
  }

  /**
   * Strategy 2: Sidebar-immune, bounded (±3 lines, never crossing another window heading)
   * structured text fallback for pure-CSS progress bars (zero [role="progressbar"]).
   */
  function extractItemsFromCleanLines(lines, nowMs) {
    if (!Array.isArray(lines) || lines.length === 0) return [];

    const headings = lines.map((l) => classifyHeadingLine(l));
    const percents = lines.map((l) => (l && l.length <= 64 ? parsePercentFromText(l) : null));
    const usedIndices = new Set();
    const rawItems = [];

    // Pass A: Scan quota window heading anchors ("当前用量" / "每周用量" / "Current usage" / "Weekly usage")
    for (let hIdx = 0; hIdx < lines.length; hIdx++) {
      const hInfo = headings[hIdx];
      if (!hInfo || usedIndices.has(hIdx)) continue;

      let low = hIdx;
      for (let j = hIdx - 1; j >= Math.max(0, hIdx - 3); j--) {
        if (usedIndices.has(j) || headings[j] !== null) break;
        low = j;
      }

      let nextHeadingIdx = lines.length;
      for (let j = hIdx + 1; j < lines.length; j++) {
        if (headings[j] !== null) {
          nextHeadingIdx = j;
          break;
        }
      }
      let high = hIdx;
      for (let j = hIdx + 1; j <= Math.min(nextHeadingIdx - 1, hIdx + 5); j++) {
        if (usedIndices.has(j)) break;
        high = j;
      }

      // Pair percentage within the card slice (never crossing another window heading).
      // Note: real Gemini Card 2 ("每周限额") places "重置时间：12月9日2:42" BEFORE "已使用 3%" in DOM order!
      let pctIdx = -1;
      const offsets = [0, 1, 2, 3, -1, 4, 5, -2, -3];
      for (const d of offsets) {
        const idx = hIdx + d;
        if (idx < low || idx > high || usedIndices.has(idx)) continue;
        if (percents[idx] !== null) {
          pctIdx = idx;
          break;
        }
      }
      if (pctIdx === -1) continue;

      const resetHigh = Math.min(nextHeadingIdx - 1, Math.max(hIdx, pctIdx) + 3);
      let resetMatch = extractResetFromSlice(lines, Math.min(hIdx, pctIdx), resetHigh, usedIndices, nowMs);
      if (!resetMatch.resetText && low < Math.min(hIdx, pctIdx)) {
        resetMatch = extractResetFromSlice(lines, low, Math.min(hIdx, pctIdx) - 1, usedIndices, nowMs);
      }

      const valueKind = inferValueKindFromWindow(lines, pctIdx, low, Math.max(high, pctIdx + 1 < nextHeadingIdx ? pctIdx + 1 : high));

      usedIndices.add(hIdx);
      usedIndices.add(pctIdx);
      for (const c of resetMatch.consumed) usedIndices.add(c);

      rawItems.push({
        windowKind: hInfo.kind,
        _headingExplicit: true,
        percent: percents[pctIdx],
        valueKind,
        resetText: resetMatch.resetText,
        resetAtMs: parseResetAtMs(resetMatch.resetText, nowMs),
      });
    }

    // Pass B: Percentage-anchored fallback within ±3 lines if < 2 cards found by headings
    if (rawItems.length < 2) {
      for (let pIdx = 0; pIdx < lines.length && rawItems.length < 2; pIdx++) {
        if (percents[pIdx] === null || usedIndices.has(pIdx)) continue;
        if (RESET_LINE_RE.test(lines[pIdx]) && !EXPLICIT_QUOTA_PCT_LINE_RE.test(lines[pIdx])) continue;

        let low = pIdx;
        for (let j = pIdx - 1; j >= Math.max(0, pIdx - 3); j--) {
          if (usedIndices.has(j) || headings[j] !== null || percents[j] !== null) break;
          low = j;
        }
        let high = pIdx;
        for (let j = pIdx + 1; j <= Math.min(lines.length - 1, pIdx + 3); j++) {
          if (usedIndices.has(j) || headings[j] !== null || percents[j] !== null) break;
          high = j;
        }

        let resetMatch = extractResetFromSlice(lines, pIdx, high, usedIndices, nowMs);
        if (!resetMatch.resetText && low < pIdx) {
          resetMatch = extractResetFromSlice(lines, low, pIdx - 1, usedIndices, nowMs);
        }

        // Without a window heading, require a real parseable reset timestamp OR an explicit short quota status line
        const parsedResetMs = resetMatch.resetText ? parseResetAtMs(resetMatch.resetText, nowMs) : null;
        const safeResetText = parsedResetMs !== null ? resetMatch.resetText : '';
        if (parsedResetMs === null && !EXPLICIT_QUOTA_PCT_LINE_RE.test(lines[pIdx].trim())) {
          continue;
        }

        const valueKind = inferValueKindFromWindow(lines, pIdx, low, high);
        usedIndices.add(pIdx);
        if (parsedResetMs !== null) {
          for (const c of resetMatch.consumed) usedIndices.add(c);
        }

        rawItems.push({
          windowKind: null,
          _headingExplicit: false,
          percent: percents[pIdx],
          valueKind,
          resetText: safeResetText,
          resetAtMs: parsedResetMs,
        });
      }
    }

    return normalizeUsageItems(rawItems, nowMs);
  }

  function findCardContainer(bar, allValidBars, usageRegionRoot, doc) {
    let card = getParentElementOrHost(bar) || bar;
    let bestCard = card;

    for (let depth = 0; depth < 8 && card && card !== doc.body && card !== doc.documentElement; depth++) {
      if (isExcludedElement(card, isProgressBarOrHostElement(card))) break;
      if (allValidBars.length >= 2 && card === usageRegionRoot) break;

      const containedBars = allValidBars.filter((b) => shadowContains(card, b));
      if (containedBars.length > 1) break;

      const entries = collectCleanTextEntries(card, doc);
      const texts = entries.map((e) => e.text);
      const totalChars = texts.reduce((acc, t) => acc + t.length, 0);
      if (totalChars > 320 && depth > 0) break;

      const hasCurrentTitle = texts.some((t) => classifyHeadingLine(t)?.kind === 'current');
      const hasWeeklyTitle = texts.some((t) => classifyHeadingLine(t)?.kind === 'weekly');
      if (hasCurrentTitle && hasWeeklyTitle) break;

      bestCard = card;

      const hasAnyHeading = hasCurrentTitle || hasWeeklyTitle;
      const hasReset = texts.some((t) => RESET_LINE_RE.test(t));
      if (hasAnyHeading && hasReset) break;

      card = getParentElementOrHost(card);
    }

    return bestCard;
  }

  function extractBarPercent(bar, barHost, lines) {
    // 1. aria-valuenow on bar or single-bar shadow host
    const ariaNow =
      (bar.getAttribute && bar.getAttribute('aria-valuenow')) ??
      (barHost && barHost.getAttribute ? barHost.getAttribute('aria-valuenow') : null);
    const ariaMax =
      (bar.getAttribute && bar.getAttribute('aria-valuemax')) ??
      (barHost && barHost.getAttribute ? barHost.getAttribute('aria-valuemax') : null);
    if (ariaNow !== null && /^\s*\d+(\.\d+)?\s*$/.test(ariaNow)) {
      const rawVal = parseFloat(ariaNow);
      const maxVal = ariaMax && /^\s*\d+(\.\d+)?\s*$/.test(ariaMax) ? parseFloat(ariaMax) : 100;
      if (maxVal > 0) {
        return Math.min(100, Math.max(0, Math.round((rawVal / maxVal) * 100)));
      }
    }

    // 2. Native <progress value max>
    if ((bar.tagName || '').toLowerCase() === 'progress' && bar.getAttribute) {
      const vAttr = bar.getAttribute('value');
      const mAttr = bar.getAttribute('max');
      if (vAttr !== null && /^\s*\d+(\.\d+)?\s*$/.test(vAttr)) {
        const rawVal = parseFloat(vAttr);
        const maxVal = mAttr && /^\s*\d+(\.\d+)?\s*$/.test(mAttr) ? parseFloat(mAttr) : 1;
        if (maxVal > 0) {
          const scaled = maxVal <= 1 && rawVal <= 1 && !String(mAttr || '').trim() ? rawVal * 100 : (rawVal / maxVal) * 100;
          return Math.min(100, Math.max(0, Math.round(scaled)));
        }
      }
    }

    // 3. aria-valuetext (e.g. "已用3%" or "82% remaining")
    const ariaText =
      (bar.getAttribute && bar.getAttribute('aria-valuetext')) ??
      (barHost && barHost.getAttribute ? barHost.getAttribute('aria-valuetext') : null);
    if (ariaText) {
      const pctFromAriaText = parsePercentFromText(ariaText);
      if (pctFromAriaText !== null) return pctFromAriaText;
    }

    // 4. Card-local percentage text (supports both "已用 3%" and no-space "已用3%")
    for (const l of lines) {
      const pct = parsePercentFromText(l);
      if (pct !== null) return pct;
    }
    return null;
  }

  function extractCardData(bar, barHost, card, doc, nowMs) {
    const entries = collectCleanTextEntries(card, doc);
    const lines = entries.map((e) => e.text);
    const ariaText =
      (bar.getAttribute && bar.getAttribute('aria-valuetext')) ??
      (barHost && barHost.getAttribute ? barHost.getAttribute('aria-valuetext') : '') ??
      '';
    const joined = [ariaText, ...lines].filter(Boolean).join(' ');

    const percent = extractBarPercent(bar, barHost, lines);
    if (percent === null) return null;

    // Partition text nodes into BEFORE vs AFTER the progressbar in shadow-piercing document order
    const beforeLines = [];
    const afterLines = [];
    for (const entry of entries) {
      if (isNodePreceding(entry.node, bar)) {
        beforeLines.push(entry.text);
      } else {
        afterLines.push(entry.text);
      }
    }

    // Classify strictly from exact short heading BEFORE the bar first (immune to subtitles/footnotes)
    let windowKind = null;
    let headingExplicit = false;
    const headingCandidates = [...beforeLines]
      .reverse()
      .filter((t) => t.length <= 40 && !/^\d{1,3}(?:\.\d+)?\s*%$/.test(t));

    // Pass 1: Exact canonical title match ("当前用量" / "Weekly usage") beats any prose subtitle
    for (const h of headingCandidates) {
      if (EXACT_CURRENT_TITLE_RE.test(h)) {
        windowKind = 'current';
        headingExplicit = true;
        break;
      }
      if (EXACT_WEEKLY_TITLE_RE.test(h)) {
        windowKind = 'weekly';
        headingExplicit = true;
        break;
      }
    }

    // Pass 2: Closest short non-sentence heading before the bar
    if (!windowKind) {
      for (const h of headingCandidates) {
        const cls = classifyHeadingLine(h);
        if (cls) {
          windowKind = cls.kind;
          headingExplicit = true;
          break;
        }
      }
    }

    // Pass 3: Fallback short non-sentence line anywhere in card
    if (!windowKind) {
      for (const l of lines) {
        const cls = classifyHeadingLine(l);
        if (cls) {
          windowKind = cls.kind;
          headingExplicit = true;
          break;
        }
      }
    }

    // Value kind (remaining vs used): check percentage line or aria-valuetext first
    const pctLineIdx = lines.findIndex((l) => parsePercentFromText(l) !== null);
    const pctLine = (pctLineIdx >= 0 ? lines[pctLineIdx] : '') || ariaText || joined;
    let valueKind;
    if (/剩余|remaining|left|available/i.test(pctLine)) {
      valueKind = 'remaining';
    } else if (/已使用|已用|used|consumed/i.test(pctLine)) {
      valueKind = 'used';
    } else if (pctLineIdx >= 0) {
      valueKind = inferValueKindFromWindow(lines, pctLineIdx, 0, lines.length - 1);
    } else {
      valueKind = /剩余|remaining|left|available/i.test(joined) ? 'remaining' : 'used';
    }

    // Reset text: prefer lines AFTER the bar, then full card lines
    let resetText = '';
    for (const arr of [afterLines, lines]) {
      if (arr.length === 0) continue;
      const match = extractResetFromSlice(arr, 0, arr.length - 1, null, nowMs);
      if (match.resetText) {
        resetText = match.resetText;
        break;
      }
    }

    const resetAtMs = parseResetAtMs(resetText, nowMs);
    return {
      windowKind,
      _headingExplicit: headingExplicit,
      percent,
      valueKind,
      resetText,
      resetAtMs,
    };
  }

  function extractUsageFromDOM(doc = document, loc = location, nowMs = Date.now()) {
    const href = (loc && loc.href) || '';
    if (href.includes('accounts.google.com')) {
      return { ready: true, ok: false, errorCode: 'auth_required', errorText: '请在当前浏览器登录 Google 账号' };
    }

    const pathname = (loc && loc.pathname) || '';
    if (pathname && !VALID_USAGE_PATH_RE.test(pathname)) {
      return {
        ready: false,
        reason: 'wrong_path',
        diag: {
          path: safeDiagPath(pathname),
          rawBars: 0,
          validBars: 0,
          textLines: 0,
          rescueLines: 0,
          bodyTextLen: 0,
          bodyTags: '',
          iframeCount: 0,
          pctLines: 0,
          hasCurHeading: false,
          hasWkHeading: false,
          hasSpinner: false,
        },
      };
    }

    // 1. Discover valid, visible, determinate, non-nested progressbars (piercing open shadowRoots & self aria-hidden)
    const { rawCount, validEntries, hasLoadingSpinner } = discoverProgressBars(doc);
    const validBars = validEntries.map((e) => e.bar);

    // 2. Strict usage main region (NEVER slurp sidebar into error detection, text fallback, or summaryLines)
    const semanticMain = doc && typeof doc.querySelector === 'function' ? doc.querySelector('main, [role="main"]') : null;
    const lcaRoot = validBars.length >= 2 ? findLCA(validBars) : null;
    const usageRegionRoot =
      lcaRoot && lcaRoot !== doc.body && lcaRoot !== doc.documentElement
        ? lcaRoot
        : (semanticMain && !isExcludedElement(semanticMain, false) ? semanticMain : null);

    let regionLines = usageRegionRoot ? collectCleanTextEntries(usageRegionRoot, doc).map((e) => e.text) : [];
    const bodyCleanLines = doc && doc.body ? collectCleanTextEntries(doc.body, doc).map((e) => e.text) : [];
    // Never stay trapped in an empty or partial <main> when body has clean content
    if (regionLines.length === 0 && bodyCleanLines.length > 0) {
      regionLines = bodyCleanLines;
    }
    const regionText = regionLines.join(' ');

    let rescueLinesCache = null;
    const getRescueLines = () => {
      if (rescueLinesCache === null) rescueLinesCache = collectRescueTextLines(doc);
      return rescueLinesCache;
    };

    const collectSafeBodyTags = () => {
      try {
        const kids = doc && doc.body && doc.body.children ? Array.from(doc.body.children) : [];
        return kids
          .slice(0, 6)
          .map((c) => String(c.tagName || '').toLowerCase().replace(/[^a-z0-9-]/g, ''))
          .filter(Boolean)
          .join(',');
      } catch {
        return '';
      }
    };

    const buildDiag = () => {
      const rLines = rescueLinesCache || [];
      return {
        path: safeDiagPath(pathname),
        rawBars: rawCount,
        validBars: validEntries.length,
        textLines: regionLines.length,
        rescueLines: rLines.length,
        bodyTextLen: doc && doc.body ? String(doc.body.textContent || '').length : 0,
        bodyTags: collectSafeBodyTags(),
        iframeCount: doc && typeof doc.querySelectorAll === 'function' ? doc.querySelectorAll('iframe').length : 0,
        pctLines: regionLines.filter((l) => parsePercentFromText(l) !== null).length,
        hasCurHeading: regionLines.some((l) => classifyHeadingLine(l)?.kind === 'current'),
        hasWkHeading: regionLines.some((l) => classifyHeadingLine(l)?.kind === 'weekly'),
        hasSpinner: Boolean(hasLoadingSpinner),
      };
    };

    // 3. Extract planTier safely from short top badges outside sidebar (piercing open shadowRoots)
    let planTier = null;
    const extractPlanTierFrom = (linesArr) => {
      for (const line of linesArr.slice(0, 20)) {
        const tm = line.match(/^(?:GOOGLE\s+AI\s+|AI\s+)?(ULTRA|PRO|PLUS|ADVANCED)$/i);
        if (tm) return tm[1].toUpperCase();
      }
      return null;
    };
    planTier = extractPlanTierFrom(bodyCleanLines);

    // 4. Strategy 1: Extract each progressbar card strictly within its isolated boundary
    const rawBarItems = [];
    for (const entry of validEntries) {
      const card = findCardContainer(entry.bar, validBars, usageRegionRoot, doc);
      const barHost = getSingleBarShadowHost(entry.bar, validBars);
      const data = extractCardData(entry.bar, barHost, card, doc, nowMs);
      if (data) rawBarItems.push(data);
    }

    let items = normalizeUsageItems(rawBarItems, nowMs);

    // 5. Strategy 2: Complement or recover via structured text extraction whenever < 2 items found!
    // (Real Gemini Ultra Card 2 "每周限额" has NO progressbar, only Card 1 "当前用量" has a bar!)
    if (items.length < 2) {
      const candidateLinePools = [regionLines];
      if (bodyCleanLines !== regionLines && bodyCleanLines.length > 0) {
        candidateLinePools.push(bodyCleanLines);
      }
      for (const pool of candidateLinePools) {
        if (items.length >= 2) break;
        const textItems = extractItemsFromCleanLines(pool, nowMs);
        if (textItems.length > 0) {
          const existingKinds = new Set(items.map((x) => x.windowKind));
          const merged = [...items, ...textItems.filter((t) => !existingKinds.has(t.windowKind))];
          items = normalizeUsageItems(merged, nowMs);
        }
      }
    }

    // 6. Layer 2 Rescue Pass: Run ONLY when Layer 1 found 0 items (e.g. overlay/dialog shell with empty <main>);
    // never runs on valid single-card accounts and never populates summaryLines.
    if (items.length === 0) {
      const rLines = getRescueLines();
      if (!planTier && rLines.length > 0) {
        planTier = extractPlanTierFrom(rLines);
      }
      if (rLines.length > 0) {
        const rescueItems = extractItemsFromCleanLines(rLines, nowMs);
        if (rescueItems.length > 0) {
          items = normalizeUsageItems(rescueItems, nowMs);
        }
      }
    }

    if (items.length === 0 && !regionText && validEntries.length === 0) {
      const rLines = getRescueLines();
      if (rLines.length === 0) {
        return {
          ready: false,
          reason: hasLoadingSpinner ? 'loading_spinner' : 'empty_shell',
          diag: buildDiag(),
        };
      }
    }

    if (items.length === 0 && hasLoadingSpinner && validEntries.length === 0) {
      return { ready: false, reason: 'loading_spinner', diag: buildDiag() };
    }

    if (items.length === 0 && validEntries.length === 0 && regionLines.some((l) => l.length <= 80 && UPSTREAM_ERROR_RE.test(l))) {
      return { ready: true, ok: false, errorCode: 'upstream_error', errorText: '页面暂时返回「出了点问题」' };
    }

    // 6. Privacy-safe summaryLines: ALWAYS [] when structured items succeed; require actual quota substance otherwise
    const summaryLines =
      items.length > 0
        ? []
        : regionLines
            .filter(
              (l) =>
                l.length <= 80 &&
                !BARE_HEADER_RE.test(l) &&
                QUOTA_ALLOWLIST_RE.test(l) &&
                QUOTA_SUBSTANCE_RE.test(l)
            )
            .slice(0, 4);

    if (items.length > 0 || summaryLines.length > 0) {
      return {
        ready: true,
        ok: true,
        accountPath: pathname || '/usage',
        planTier,
        items,
        summaryLines,
      };
    }

    return { ready: false, reason: 'no_quota_cards', diag: buildDiag() };
  }

  const api = {
    extractUsageFromDOM,
    normalizeUsageItems,
    parseResetAtMs,
    validateUsageUrl,
    redactEmail,
    isExcludedElement,
  };
  if (typeof module !== 'undefined' && module.exports) {
    module.exports = api;
  } else {
    rootScope.__geminiUsageParser = api;
  }
})(typeof globalThis !== 'undefined' ? globalThis : window);
