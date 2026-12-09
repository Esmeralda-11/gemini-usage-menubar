(function (rootScope) {
  'use strict';

  const EXCLUDED_SEL = [
    'nav', 'aside', 'header', 'footer', 'script', 'style', 'noscript', 'svg', 'canvas', 'iframe', 'template',
    'mat-icon', '.material-icons', '.material-symbols-outlined', '.material-symbols-rounded',
    '.material-symbols-sharp', '.google-symbols', '.google-material-icons', '.cdk-overlay-container',
    '[hidden]', '[inert]', '[role="navigation"]', '[role="banner"]', '[role="complementary"]',
    '[role="contentinfo"]', '[role="dialog"]', '[role="alertdialog"]', '[role="menu"]',
    '[role="listbox"]', '[role="tooltip"]', '[aria-modal="true"]',
  ].join(',');

  const RESCUE_SKIP_SEL = [
    'script', 'style', 'noscript', 'svg', 'canvas', 'template',
    'mat-icon', '.material-icons', '.material-symbols-outlined', '.material-symbols-rounded',
    '.material-symbols-sharp', '.google-symbols', '.google-material-icons',
    'nav', 'aside', 'header', 'footer', '[inert]',
    '[role="navigation"]', '[role="banner"]', '[role="complementary"]',
    '[role="contentinfo"]', '[role="menu"]', '[role="listbox"]', '[role="tooltip"]',
  ].join(',');

  const SIDEBAR_TAG_RE = /(?:^|-)(sidenav|sidebar|side-nav|side-navigation|drawer|chat-history|conversations?-list)(?!-(?:[a-z0-9]+-)*(?:container|content|wrapper|shell|layout|viewport|main|body)(?:$|-))(?:$|-)/i;
  const LAYOUT_SUFFIX_RE = /-(?:container|content|wrapper|shell|layout|viewport|main|body)$/i;
  const PROGRESS_HOST_RE = /^(?:mat-progress-bar|md-linear-progress|mwc-linear-progress)$/i;
  const SPINNER_RE = /(spinner|loader|skeleton|shimmer|indeterminate)/i;
  const VALID_PATH_RE = /^(?:\/u\/\d+)?\/usage$/;
  const PCT_RE = /(?:^|[^\d.])(\d{1,3})(?:\.\d+)?\s*%/;
  const RESET_RE = /(重置|刷新|恢复|reset|refresh|renew)/i;
  const BARE_RESET_RE = /^(重置时间|重置于|将于|恢复时间|resets?(?:\s+(?:at|on|in))?)$/i;
  const JUNK_LINE_RE = /^(info|info_outline|help|help_outline|open_in_new|refresh|error|warning|check|close|more_vert|expand_more|expand_less|menu|Gemini|设置|Settings|帮助|Help|了解详情|Learn more)$/i;
  const EXACT_WEEKLY_RE = /^(每周用量|本周用量|每周上限|每周限额|每周额度|周用量|weekly\s+usage|weekly\s+limit|7[\s-]*day\s+usage)$/i;
  const EXACT_CURRENT_RE = /^(当前用量|当前上限|当前额度|当前使用量|本次用量|current\s+usage|current\s+limit|session\s+usage|5[\s-]*hour\s+usage)$/i;
  const WEEKLY_HEAD_RE = /(?:^|[\s·：:])(每周用量|每周限额|每周上限|每周额度|每周|本周|周用量|周限额|7\s*天|weekly(?:\s+usage|\s+limit)?|7[\s-]*day)/i;
  const CURRENT_HEAD_RE = /(?:^|[\s·：:])(当前用量|当前上限|当前额度|当前|本次|5\s*小时|current(?:\s+usage|\s+limit)?|5[\s-]*hour|session(?:\s+usage|\s+limit)?)/i;
  const PROSE_RE = /(计入|同时|受.*约束|消耗|模型|提示|注意|说明|includes?|counts?\s+toward|subject\s+to)/i;
  const BARE_HDR_RE = /^(用量限额|用量与限额|用量|额度|usage|usage\s+and\s+limits|usage\s+limits?)$/i;
  const EXPLICIT_PCT_RE = /^(?:(?:已使用|已用|剩余)\s*\d{1,3}(?:\.\d+)?\s*%|\d{1,3}(?:\.\d+)?\s*%\s*(?:used|remaining|left|available|已使用|已用|剩余))$/i;
  const ALLOW_SUM_RE = /(当前用量|每周用量|每周限额|额度|用量|上限|限额|剩余|已使用|已用|重置|usage|limit|quota|remaining|reset)/i;
  const SUBST_SUM_RE = /(\d|已达|上限已满|重置于|后重置|remaining|used|resets?\s+(?:in|at|on)|limit\s+reached)/i;
  const UPSTREAM_ERR_RE = /(出了点问题|something went wrong|try again later|请稍后重试|请重试)/i;
  const MULTIDAY_RE = /(\d{1,2}\s*月\s*\d{1,2}|\b(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)\b|(?:周|星期)[日天一二三四五六]|\b(Sun|Mon|Tue|Wed|Thu|Fri|Sat)[a-z]*\b|\d+\s*(?:天|d(?:ays?)?))/i;

  function redactEmail(str) {
    return String(str || '')
      .replace(/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/g, '')
      .replace(/\s+/g, ' ')
      .trim();
  }

  function validateUsageUrl(rawUrl) {
    try {
      const u = new URL(String(rawUrl || ''));
      const ok =
        u.protocol === 'https:' &&
        u.hostname === 'gemini.google.com' &&
        !u.port &&
        !u.username &&
        !u.password &&
        VALID_PATH_RE.test(u.pathname);
      return ok ? u.toString() : null;
    } catch {
      return null;
    }
  }

  function composedParent(node) {
    if (!node) return null;
    if (node.parentNode) return node.parentNode;
    if (node.host) return node.host;
    if (node.parentElement) return node.parentElement;
    if (typeof node.getRootNode === 'function') {
      const root = node.getRootNode();
      if (root && root !== node && root.host) return root.host;
    }
    return null;
  }

  function parentEl(node) {
    let cur = composedParent(node);
    while (cur && cur.nodeType !== 1) {
      cur = composedParent(cur);
    }
    return cur || null;
  }

  function shadowContains(ancestor, descendant) {
    for (let cur = descendant; cur; cur = composedParent(cur)) {
      if (cur === ancestor) return true;
    }
    return false;
  }

  function isNodePreceding(a, b) {
    if (!a || !b || a === b) return false;
    const pathA = [];
    const pathB = [];
    for (let cur = a; cur; cur = composedParent(cur)) pathA.push(cur);
    for (let cur = b; cur; cur = composedParent(cur)) pathB.push(cur);
    pathA.reverse();
    pathB.reverse();

    let idx = 0;
    while (idx < pathA.length && idx < pathB.length && pathA[idx] === pathB[idx]) {
      idx += 1;
    }
    if (idx === pathA.length || idx === pathB.length) {
      return pathA.length < pathB.length;
    }

    const common = idx > 0 ? pathA[idx - 1] : null;
    const branchA = pathA[idx];
    const branchB = pathB[idx];
    if (common) {
      if (common.shadowRoot === branchA && common.shadowRoot !== branchB) return true;
      if (common.shadowRoot === branchB && common.shadowRoot !== branchA) return false;
      if (common.childNodes) {
        let indexA = -1;
        let indexB = -1;
        for (let k = 0; k < common.childNodes.length; k += 1) {
          if (common.childNodes[k] === branchA) indexA = k;
          if (common.childNodes[k] === branchB) indexB = k;
        }
        if (indexA !== -1 && indexB !== -1) return indexA < indexB;
      }
    }

    return typeof branchB.compareDocumentPosition === 'function'
      ? Boolean(branchB.compareDocumentPosition(branchA) & 2)
      : false;
  }

  function isBar(el) {
    if (!el || el.nodeType !== 1) return false;
    const role = (el.getAttribute?.('role') || '').toLowerCase();
    const tag = (el.tagName || '').toLowerCase();
    return role === 'progressbar' || tag === 'progress';
  }

  function isBarOrHost(el) {
    return isBar(el) || Boolean(el && el.nodeType === 1 && PROGRESS_HOST_RE.test(String(el.tagName || '')));
  }

  function isClosedDialog(el) {
    return (
      (el.tagName || '').toUpperCase() === 'DIALOG' &&
      el.open !== true &&
      (!el.getAttribute || el.getAttribute('open') === null)
    );
  }

  function isSidebarPanel(el) {
    const tag = el?.nodeType === 1 ? String(el.tagName || '').toLowerCase() : '';
    if (!tag || LAYOUT_SUFFIX_RE.test(tag) || !SIDEBAR_TAG_RE.test(tag)) return false;
    if (
      typeof el.querySelector === 'function' &&
      el.querySelector('main, [role="main"], mat-sidenav, bard-sidenav, mat-drawer, chat-history, conversation-list')
    ) {
      return false;
    }
    return true;
  }

  function isExcludedElement(el, allowSelfAria = false) {
    if (!el || el.nodeType !== 1) return false;
    if (isSidebarPanel(el) || isClosedDialog(el)) return true;
    if (!allowSelfAria && el.getAttribute?.('aria-hidden') === 'true') return true;
    if (/^(navigation|banner|complementary|contentinfo|dialog|alertdialog|menu|listbox|tooltip)$/i.test(el.getAttribute?.('role') || '')) {
      return true;
    }
    return Boolean(el.matches?.(EXCLUDED_SEL));
  }

  function isStyleHidden(el, win, displayOnly = false) {
    const check = (st) =>
      st &&
      (st.display === 'none' || (!displayOnly && (st.visibility === 'hidden' || st.visibility === 'collapse')));
    if (check(el.style)) return true;
    if (win && typeof win.getComputedStyle === 'function' && check(win.getComputedStyle(el))) return true;
    return false;
  }

  function isVisible(el, doc, allowSelfAria = false) {
    const win = doc?.defaultView;
    for (let cur = el; cur; cur = parentEl(cur)) {
      if (cur.hidden === true || cur.getAttribute?.('hidden') !== null) return false;
      if (cur.inert === true || cur.getAttribute?.('inert') !== null) return false;
      const keepAria = allowSelfAria && (cur === el || isBarOrHost(cur));
      if (!keepAria && cur.getAttribute?.('aria-hidden') === 'true') return false;
      if (isClosedDialog(cur) || isStyleHidden(cur, win)) return false;
    }
    return true;
  }

  function parsePct(str) {
    const match = String(str || '').match(PCT_RE);
    if (!match) return null;
    const val = parseInt(match[1], 10);
    return val >= 0 && val <= 100 ? val : null;
  }

  function collectText(container, doc) {
    const out = [];
    const win = doc?.defaultView;
    if (
      !container ||
      (container.nodeType === 1 &&
        (isExcludedElement(container, false) ||
          (container.tagName || '').toUpperCase() === 'BUTTON' ||
          isStyleHidden(container, win)))
    ) {
      return out;
    }

    function walk(parent) {
      if (!parent) return;
      if (parent.shadowRoot) walk(parent.shadowRoot);
      for (const node of parent.childNodes || []) {
        if (!node) continue;
        if (node.nodeType === 1) {
          if (
            !isExcludedElement(node, false) &&
            (node.tagName || '').toUpperCase() !== 'BUTTON' &&
            !isStyleHidden(node, win)
          ) {
            walk(node);
          }
        } else if (node.nodeType === 3) {
          const text = redactEmail(node.nodeValue || '');
          if (text && !JUNK_LINE_RE.test(text)) {
            out.push({ text, node });
          }
        }
      }
    }

    walk(container);
    return out;
  }

  function singleBarHost(bar, allBars) {
    let host = (typeof bar?.getRootNode === 'function' ? bar.getRootNode() : null)?.host || null;
    if (!host) {
      for (let cur = bar; cur; cur = cur.parentNode) {
        if (cur.host) {
          host = cur.host;
          break;
        }
      }
    }
    if (!host) return null;
    return allBars.filter((b) => shadowContains(host, b)).length <= 1 ? host : null;
  }

  function discoverBars(doc) {
    const raw = [];

    function walk(root) {
      for (const node of root?.childNodes || []) {
        if (!node || node.nodeType !== 1) continue;
        const allow = isBarOrHost(node);
        if (isExcludedElement(node, allow) || !isVisible(node, doc, allow)) continue;

        const bar = isBar(node);
        const ariaHidden = node.getAttribute?.('aria-hidden') === 'true';
        if (bar) raw.push(node);
        if (node.shadowRoot && (!ariaHidden || allow)) walk(node.shadowRoot);
        if (!ariaHidden || bar) walk(node);
      }
    }

    if (doc?.body) {
      if (doc.body.shadowRoot) walk(doc.body.shadowRoot);
      walk(doc.body);
    }

    let hasSpinner = false;
    const candidates = [];

    for (const bar of raw) {
      let excluded = isExcludedElement(bar, true);
      for (let p = parentEl(bar); !excluded && p && p !== doc.body; p = parentEl(p)) {
        if (isExcludedElement(p, isBarOrHost(p))) excluded = true;
      }
      if (excluded) continue;

      const host = singleBarHost(bar, raw);
      const mode = (
        bar.getAttribute?.('mode') ||
        bar.getAttribute?.('data-mode') ||
        host?.getAttribute?.('mode') ||
        host?.getAttribute?.('data-mode') ||
        ''
      ).toLowerCase();

      let indeterminate =
        mode === 'indeterminate' ||
        mode === 'query' ||
        mode === 'buffer' ||
        bar.getAttribute?.('aria-busy') === 'true' ||
        SPINNER_RE.test(`${bar.tagName || ''} ${bar.className || ''} ${host?.tagName || ''} ${host?.className || ''}`);

      const hasAriaNow = (bar.getAttribute?.('aria-valuenow') ?? host?.getAttribute?.('aria-valuenow')) !== null;
      const hasAriaText = (bar.getAttribute?.('aria-valuetext') ?? host?.getAttribute?.('aria-valuetext')) !== null;
      const hasProgressVal = (bar.tagName || '').toLowerCase() === 'progress' && bar.getAttribute?.('value') !== null;

      if (!indeterminate && !hasAriaNow && !hasAriaText && !hasProgressVal) {
        let probe = parentEl(bar);
        let foundPct = false;
        for (let depth = 0; depth < 5 && probe && probe !== doc?.body; depth += 1, probe = parentEl(probe)) {
          if (collectText(probe, doc).some((entry) => parsePct(entry.text) !== null)) {
            foundPct = true;
            break;
          }
        }
        if (!foundPct) indeterminate = true;
      }

      if (indeterminate) {
        hasSpinner = true;
      } else {
        candidates.push(bar);
      }
    }

    const validBars = candidates.filter((b) => !candidates.some((other) => other !== b && shadowContains(other, b)));
    return { rawCount: raw.length, validBars, hasSpinner };
  }

  function parseResetAtMs(resetText, nowMs) {
    if (!resetText) return null;
    const now = new Date(nowMs);
    const text = String(resetText).trim();

    const relZh = text.match(/(?:(\d+)\s*天)?\s*(?:(\d+)\s*小时)?\s*(?:(\d+)\s*分(?:钟)?)?后/);
    const relEn =
      !relZh &&
      text.match(
        /in\s+(?:(\d+)\s*d(?:ays?)?)?(?:[\s,]+(?:and\s+)?)?(?:(\d+)\s*h(?:ours?|rs?)?)?(?:[\s,]+(?:and\s+)?)?(?:(\d+)\s*m(?:ins?|inutes?)?)?/i,
      );

    for (const rel of [relZh, relEn]) {
      if (rel && (rel[1] || rel[2] || rel[3])) {
        const ms = ((+rel[1] || 0) * 86400 + (+rel[2] || 0) * 3600 + (+rel[3] || 0) * 60) * 1000;
        if (ms > 0 && ms <= 31 * 86400_000) return nowMs + ms;
      }
    }

    let hour = null;
    let minute = 0;
    const clockMatch = text.match(/(上午|下午|凌晨|晚上|午夜)?\s*(\d{1,2})\s*[:：]\s*(\d{2})\s*(AM|PM)?/i);
    if (clockMatch && +clockMatch[3] <= 59 && +clockMatch[2] <= 23) {
      let h = +clockMatch[2];
      const zhPeriod = clockMatch[1] || '';
      const enPeriod = (clockMatch[4] || '').toUpperCase();
      if ((enPeriod === 'PM' || zhPeriod === '下午' || zhPeriod === '晚上') && h < 12) {
        h += 12;
      } else if ((enPeriod === 'AM' || zhPeriod === '凌晨' || zhPeriod === '午夜' || zhPeriod === '晚上') && h === 12) {
        h = 0;
      }
      hour = h;
      minute = +clockMatch[3];
    }

    const zhDate = text.match(/(\d{1,2})\s*月\s*(\d{1,2})\s*[日号]/);
    const enDate = !zhDate && text.match(/\b(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)[a-z]*\.?\s+(\d{1,2})\b/i);

    if (zhDate && +zhDate[1] >= 1 && +zhDate[1] <= 12 && +zhDate[2] >= 1 && +zhDate[2] <= 31) {
      const target = new Date(now.getFullYear(), +zhDate[1] - 1, +zhDate[2], hour ?? 0, minute, 0, 0);
      if (nowMs - target.getTime() > 180 * 86400_000) target.setFullYear(target.getFullYear() + 1);
      return target.getTime();
    }

    if (enDate && +enDate[2] >= 1 && +enDate[2] <= 31) {
      const monthIdx = 'janfebmaraprmayjunjulaugsepoctnovdec'.indexOf(enDate[1].slice(0, 3).toLowerCase()) / 3;
      const target = new Date(now.getFullYear(), monthIdx, +enDate[2], hour ?? 0, minute, 0, 0);
      if (nowMs - target.getTime() > 180 * 86400_000) target.setFullYear(target.getFullYear() + 1);
      return target.getTime();
    }

    const zhWeekday = text.match(/(?:周|星期)([日天一二三四五六])/);
    const enWeekday = !zhWeekday && text.match(/\b(Sun|Mon|Tue|Wed|Thu|Fri|Sat)[a-z]*\b/i);
    const dowMap = { 日: 0, 天: 0, 一: 1, 二: 2, 三: 3, 四: 4, 五: 5, 六: 6 };
    const dow = zhWeekday
      ? dowMap[zhWeekday[1]]
      : enWeekday
        ? 'sunmontuewedthufrisat'.indexOf(enWeekday[1].slice(0, 3).toLowerCase()) / 3
        : null;

    if (dow !== null && dow >= 0) {
      const target = new Date(
        now.getFullYear(),
        now.getMonth(),
        now.getDate() + ((dow - now.getDay() + 7) % 7),
        hour ?? 0,
        minute,
        0,
        0,
      );
      if (target.getTime() <= nowMs - 15 * 60_000) target.setDate(target.getDate() + 7);
      return target.getTime();
    }

    if (hour !== null) {
      const isTomorrow = /明天|明日|tomorrow/i.test(text);
      const target = new Date(now.getFullYear(), now.getMonth(), now.getDate() + (isTomorrow ? 1 : 0), hour, minute, 0, 0);
      if (!isTomorrow && target.getTime() < nowMs - 15 * 60_000) target.setDate(target.getDate() + 1);
      return target.getTime();
    }

    return null;
  }

  function normalizeUsageItems(rawItems, nowMs = Date.now()) {
    if (!Array.isArray(rawItems) || rawItems.length === 0) return [];
    const cleaned = [];
    const seen = new Set();

    for (const raw of rawItems) {
      if (!raw || typeof raw !== 'object' || !Number.isFinite(Number(raw.percent))) continue;
      const percent = Math.min(100, Math.max(0, Math.round(Number(raw.percent))));
      const valueKind = raw.valueKind === 'remaining' ? 'remaining' : 'used';
      const resetText = redactEmail(raw.resetText || '').slice(0, 80);
      const resetAtMs =
        typeof raw.resetAtMs === 'number' && Number.isFinite(raw.resetAtMs) && raw.resetAtMs > 0
          ? raw.resetAtMs
          : parseResetAtMs(resetText, nowMs);

      const dedupKey = `${percent}|${valueKind}|${resetText}|${resetAtMs ? Math.round(resetAtMs / 60_000) : 'none'}`;
      if (seen.has(dedupKey)) continue;
      seen.add(dedupKey);

      cleaned.push({
        windowKind: raw.windowKind === 'weekly' || raw.windowKind === 'current' ? raw.windowKind : null,
        percent,
        valueKind,
        resetText,
        resetAtMs,
        _exp: Boolean(raw._headingExplicit),
      });
    }

    if (cleaned.length === 0) return [];

    const formatItem = (it) => ({
      windowKind: it.windowKind,
      label: it.windowKind === 'weekly' ? '每周用量' : '当前用量',
      percent: it.percent,
      valueKind: it.valueKind,
      resetText: it.resetText,
      resetAtMs: it.resetAtMs,
    });

    if (cleaned.length === 1) {
      const only = cleaned[0];
      const isShort = only.resetAtMs !== null && only.resetAtMs - nowMs <= 6 * 3600_000 && !MULTIDAY_RE.test(only.resetText);
      if (!only.windowKind || (!only._exp && only.windowKind === 'weekly' && isShort)) {
        only.windowKind = isShort ? 'current' : only.windowKind || 'current';
      }
      return [formatItem(only)];
    }

    const [a, b] = cleaned;
    const weeklyScore = (it) => {
      let score = it._exp ? (it.windowKind === 'weekly' ? 100 : -100) : 0;
      if (MULTIDAY_RE.test(it.resetText)) score += 40;
      if (it.resetAtMs) {
        const hours = (it.resetAtMs - nowMs) / 3600_000;
        if (hours > 12) score += 30;
        else if (hours <= 6) score -= 30;
      }
      return score;
    };

    if (!a.windowKind || !b.windowKind || a.windowKind === b.windowKind) {
      const aIsCurrent =
        a.resetAtMs && b.resetAtMs && Math.abs(a.resetAtMs - b.resetAtMs) > 30 * 60_000
          ? a.resetAtMs < b.resetAtMs
          : weeklyScore(a) <= weeklyScore(b);
      a.windowKind = aIsCurrent ? 'current' : 'weekly';
      b.windowKind = aIsCurrent ? 'weekly' : 'current';
    }

    return a.windowKind === 'current' ? [formatItem(a), formatItem(b)] : [formatItem(b), formatItem(a)];
  }

  function classifyHeading(line) {
    const text = String(line || '').trim();
    if (!text || text.length > 36 || BARE_HDR_RE.test(text) || RESET_RE.test(text)) return null;
    if (EXACT_CURRENT_RE.test(text)) return { kind: 'current' };
    if (EXACT_WEEKLY_RE.test(text)) return { kind: 'weekly' };
    if (/[，。,.！!？?；;]/.test(text) || PROSE_RE.test(text) || /^\d{1,3}(?:\.\d+)?\s*%$/.test(text)) return null;
    if (text.length > 28 && parsePct(text) === null) return null;

    const isCurrent = CURRENT_HEAD_RE.test(text);
    const isWeekly = WEEKLY_HEAD_RE.test(text);
    if (isCurrent && !isWeekly) return { kind: 'current' };
    if (isWeekly && !isCurrent) return { kind: 'weekly' };
    return null;
  }

  function extractReset(lines, start, end, blocked, nowMs) {
    const okNext = (idx) =>
      idx <= end &&
      (!blocked || !blocked.has(idx)) &&
      Boolean(lines[idx]) &&
      lines[idx].length <= 40 &&
      !classifyHeading(lines[idx]) &&
      parsePct(lines[idx]) === null;

    for (let i = start; i <= end; i += 1) {
      if (blocked?.has(i)) continue;
      const line = lines[i];
      if (!line || line.length > 80 || !RESET_RE.test(line)) continue;

      if (/[：:]\s*$/.test(line) && okNext(i + 1)) {
        return { resetText: `${line}${lines[i + 1]}`, used: [i, i + 1] };
      }

      if (BARE_RESET_RE.test(line.trim())) {
        if (i + 2 <= end && /^[:：]$/.test((lines[i + 1] || '').trim()) && okNext(i + 2)) {
          return { resetText: `${line}：${lines[i + 2]}`, used: [i, i + 1, i + 2] };
        }
        if (okNext(i + 1)) {
          const candidate = /[a-z]/i.test(line) ? `${line} ${lines[i + 1]}` : `${line}：${lines[i + 1]}`;
          if (parseResetAtMs(candidate, nowMs) !== null) {
            return { resetText: candidate, used: [i, i + 1] };
          }
        }
      }

      return { resetText: line, used: [i] };
    }

    return { resetText: '', used: [] };
  }

  function inferKind(lines, pctIdx, low, high) {
    const pctLine = lines[pctIdx] || '';
    if (/剩余|remaining|left|available/i.test(pctLine)) return 'remaining';
    if (/已使用|已用|used|consumed/i.test(pctLine)) return 'used';

    for (const adj of [pctIdx + 1, pctIdx - 1]) {
      if (adj < low || adj > high) continue;
      const trimmed = (lines[adj] || '').trim();
      if (/^(剩余|remaining|left|available)$/i.test(trimmed)) return 'remaining';
      if (/^(已使用|已用|used|consumed)$/i.test(trimmed)) return 'used';
    }

    return /剩余|remaining|left|available/i.test(lines.slice(low, high + 1).join(' ')) ? 'remaining' : 'used';
  }

  function extractFromLines(lines, nowMs) {
    if (!lines?.length) return [];
    const headings = lines.map(classifyHeading);
    const percents = lines.map((line) => (line && line.length <= 64 ? parsePct(line) : null));
    const used = new Set();
    const raw = [];

    for (let h = 0; h < lines.length; h += 1) {
      if (!headings[h] || used.has(h)) continue;
      let low = h;
      let nextH = lines.length;
      let high = h;

      for (let j = h - 1; j >= Math.max(0, h - 3) && !used.has(j) && !headings[j]; j -= 1) low = j;
      for (let j = h + 1; j < lines.length; j += 1) {
        if (headings[j]) {
          nextH = j;
          break;
        }
      }
      for (let j = h + 1; j <= Math.min(nextH - 1, h + 5) && !used.has(j); j += 1) high = j;

      const offset = [0, 1, 2, 3, -1, 4, 5, -2, -3].find(
        (d) => h + d >= low && h + d <= high && !used.has(h + d) && percents[h + d] !== null,
      );
      if (offset === undefined) continue;

      const p = h + offset;
      const resetHigh = Math.min(nextH - 1, Math.max(h, p) + 3);
      let resetMatch = extractReset(lines, Math.min(h, p), resetHigh, used, nowMs);
      if (!resetMatch.resetText && low < Math.min(h, p)) {
        resetMatch = extractReset(lines, low, Math.min(h, p) - 1, used, nowMs);
      }

      used.add(h);
      used.add(p);
      resetMatch.used.forEach((idx) => used.add(idx));

      raw.push({
        windowKind: headings[h].kind,
        _headingExplicit: true,
        percent: percents[p],
        valueKind: inferKind(lines, p, low, Math.max(high, p + 1 < nextH ? p + 1 : high)),
        resetText: resetMatch.resetText,
        resetAtMs: parseResetAtMs(resetMatch.resetText, nowMs),
      });
    }

    for (let p = 0; p < lines.length && raw.length < 2; p += 1) {
      if (percents[p] === null || used.has(p)) continue;
      if (RESET_RE.test(lines[p]) && !EXPLICIT_PCT_RE.test(lines[p])) continue;

      let low = p;
      let high = p;
      for (let j = p - 1; j >= Math.max(0, p - 3) && !used.has(j) && !headings[j] && percents[j] === null; j -= 1) {
        low = j;
      }
      for (
        let j = p + 1;
        j <= Math.min(lines.length - 1, p + 3) && !used.has(j) && !headings[j] && percents[j] === null;
        j += 1
      ) {
        high = j;
      }

      let resetMatch = extractReset(lines, p, high, used, nowMs);
      if (!resetMatch.resetText && low < p) {
        resetMatch = extractReset(lines, low, p - 1, used, nowMs);
      }

      const resetAtMs = resetMatch.resetText ? parseResetAtMs(resetMatch.resetText, nowMs) : null;
      if (resetAtMs === null && !EXPLICIT_PCT_RE.test(lines[p].trim())) continue;

      used.add(p);
      if (resetAtMs !== null) resetMatch.used.forEach((idx) => used.add(idx));

      raw.push({
        windowKind: null,
        _headingExplicit: false,
        percent: percents[p],
        valueKind: inferKind(lines, p, low, high),
        resetText: resetAtMs !== null ? resetMatch.resetText : '',
        resetAtMs,
      });
    }

    return normalizeUsageItems(raw, nowMs);
  }

  function extractCard(bar, host, card, doc, nowMs) {
    const entries = collectText(card, doc);
    const lines = entries.map((e) => e.text);
    const ariaNow = bar.getAttribute?.('aria-valuenow') ?? host?.getAttribute?.('aria-valuenow') ?? null;
    const ariaMax = bar.getAttribute?.('aria-valuemax') ?? host?.getAttribute?.('aria-valuemax') ?? null;
    const ariaText = bar.getAttribute?.('aria-valuetext') ?? host?.getAttribute?.('aria-valuetext') ?? '';

    let pct = null;
    if (ariaNow !== null && /^\s*\d+(\.\d+)?\s*$/.test(ariaNow)) {
      const maxVal = ariaMax && /^\s*\d+(\.\d+)?\s*$/.test(ariaMax) ? parseFloat(ariaMax) : 100;
      if (maxVal > 0) pct = Math.min(100, Math.max(0, Math.round((parseFloat(ariaNow) / maxVal) * 100)));
    } else if ((bar.tagName || '').toLowerCase() === 'progress') {
      const valAttr = bar.getAttribute?.('value');
      const maxAttr = bar.getAttribute?.('max');
      if (valAttr !== null && /^\s*\d+(\.\d+)?\s*$/.test(valAttr)) {
        const rv = parseFloat(valAttr);
        const mx = maxAttr && /^\s*\d+(\.\d+)?\s*$/.test(maxAttr) ? parseFloat(maxAttr) : 1;
        if (mx > 0) {
          const ratio = mx <= 1 && rv <= 1 && !String(maxAttr || '').trim() ? rv * 100 : (rv / mx) * 100;
          pct = Math.min(100, Math.max(0, Math.round(ratio)));
        }
      }
    }

    if (pct === null && ariaText) pct = parsePct(ariaText);
    if (pct === null) {
      for (const line of lines) {
        pct = parsePct(line);
        if (pct !== null) break;
      }
    }
    if (pct === null) return null;

    const before = [];
    const after = [];
    for (const entry of entries) {
      (isNodePreceding(entry.node, bar) ? before : after).push(entry.text);
    }

    const headingCandidates = [...before]
      .reverse()
      .filter((t) => t.length <= 40 && !/^\d{1,3}(?:\.\d+)?\s*%$/.test(t));

    let kind = null;
    for (const heading of headingCandidates) {
      if (EXACT_CURRENT_RE.test(heading)) {
        kind = 'current';
        break;
      }
      if (EXACT_WEEKLY_RE.test(heading)) {
        kind = 'weekly';
        break;
      }
    }
    if (!kind) {
      for (const heading of headingCandidates) {
        const cls = classifyHeading(heading);
        if (cls) {
          kind = cls.kind;
          break;
        }
      }
    }
    if (!kind) {
      for (const line of lines) {
        const cls = classifyHeading(line);
        if (cls) {
          kind = cls.kind;
          break;
        }
      }
    }

    const pctIdx = lines.findIndex((l) => parsePct(l) !== null);
    const joined = [ariaText, ...lines].filter(Boolean).join(' ');
    const pctLine = (pctIdx >= 0 ? lines[pctIdx] : '') || ariaText || joined;

    let valueKind = 'used';
    if (/剩余|remaining|left|available/i.test(pctLine)) {
      valueKind = 'remaining';
    } else if (/已使用|已用|used|consumed/i.test(pctLine)) {
      valueKind = 'used';
    } else if (pctIdx >= 0) {
      valueKind = inferKind(lines, pctIdx, 0, lines.length - 1);
    }

    const resetText =
      extractReset(after, 0, after.length - 1, null, nowMs).resetText ||
      extractReset(lines, 0, lines.length - 1, null, nowMs).resetText;

    return {
      windowKind: kind,
      _headingExplicit: Boolean(kind),
      percent: pct,
      valueKind,
      resetText,
      resetAtMs: parseResetAtMs(resetText, nowMs),
    };
  }

  function collectRescue(doc) {
    const out = [];

    function walkDoc(root, d) {
      const win = d?.defaultView;

      function visit(parent) {
        if (!parent) return;
        if (parent.shadowRoot) visit(parent.shadowRoot);
        for (const node of parent.childNodes || []) {
          if (!node) continue;
          if (node.nodeType === 1) {
            if ((node.tagName || '').toLowerCase() === 'iframe') {
              try {
                if (node.contentDocument?.body) walkDoc(node.contentDocument.body, node.contentDocument);
              } catch {}
              continue;
            }
            const hidden =
              isSidebarPanel(node) ||
              isClosedDialog(node) ||
              node.hidden === true ||
              node.getAttribute?.('hidden') !== null ||
              node.inert === true ||
              node.getAttribute?.('inert') !== null ||
              isStyleHidden(node, win, true) ||
              node.matches?.(RESCUE_SKIP_SEL);
            if (!hidden) visit(node);
          } else if (node.nodeType === 3) {
            const text = redactEmail(node.nodeValue || '');
            if (text && !JUNK_LINE_RE.test(text)) out.push(text);
          }
        }
      }

      visit(root);
    }

    if (doc?.body) walkDoc(doc.body, doc);
    return out;
  }

  function extractUsageFromDOM(doc = document, loc = location, nowMs = Date.now()) {
    if (((loc && loc.href) || '').includes('accounts.google.com')) {
      return {
        ready: true,
        ok: false,
        errorCode: 'auth_required',
        errorText: '请在当前浏览器登录 Google 账号',
      };
    }

    const pathname = (loc && loc.pathname) || '';
    const safePath = !pathname ? '' : VALID_PATH_RE.test(pathname) ? pathname : '/non_usage';
    if (pathname && !VALID_PATH_RE.test(pathname)) {
      return {
        ready: false,
        reason: 'wrong_path',
        diag: {
          path: safePath,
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

    const { rawCount, validBars, hasSpinner } = discoverBars(doc);
    const semMain = doc?.querySelector?.('main, [role="main"]') || null;

    let lca = null;
    if (validBars.length >= 2) {
      const chains = validBars.map((node) => {
        const chain = [];
        for (let p = node; p; p = parentEl(p)) {
          if (p.nodeType === 1) chain.push(p);
        }
        return chain.reverse();
      });
      const minLen = Math.min(...chains.map((c) => c.length));
      for (let i = 0; i < minLen; i += 1) {
        if (chains.every((c) => c[i] === chains[0][i])) {
          lca = chains[0][i];
        } else {
          break;
        }
      }
    }

    const regionRoot =
      lca && lca !== doc.body && lca !== doc.documentElement
        ? lca
        : semMain && !isExcludedElement(semMain, false)
          ? semMain
          : null;

    const bodyLines = doc?.body ? collectText(doc.body, doc).map((e) => e.text) : [];
    let regionLines = regionRoot ? collectText(regionRoot, doc).map((e) => e.text) : [];
    if (regionLines.length === 0 && bodyLines.length > 0) regionLines = bodyLines;

    const detectTier = (arr) => {
      for (const line of arr.slice(0, 20)) {
        const match = line.match(/^(?:GOOGLE\s+AI\s+|AI\s+)?(ULTRA|PRO|PLUS|ADVANCED)$/i);
        if (match) return match[1].toUpperCase();
      }
      return null;
    };

    let planTier = detectTier(bodyLines);
    const barItems = [];

    for (const bar of validBars) {
      let cur = parentEl(bar) || bar;
      let best = cur;
      for (let depth = 0; depth < 8 && cur && cur !== doc.body && cur !== doc.documentElement; depth += 1, cur = parentEl(cur)) {
        if (
          isExcludedElement(cur, isBarOrHost(cur)) ||
          (validBars.length >= 2 && cur === regionRoot) ||
          validBars.filter((b) => shadowContains(cur, b)).length > 1
        ) {
          break;
        }

        const texts = collectText(cur, doc).map((e) => e.text);
        if (texts.reduce((sum, t) => sum + t.length, 0) > 320 && depth > 0) break;

        const hasCur = texts.some((t) => classifyHeading(t)?.kind === 'current');
        const hasWk = texts.some((t) => classifyHeading(t)?.kind === 'weekly');
        if (hasCur && hasWk) break;

        best = cur;
        if ((hasCur || hasWk) && texts.some((t) => RESET_RE.test(t))) break;
      }

      const cardData = extractCard(bar, singleBarHost(bar, validBars), best, doc, nowMs);
      if (cardData) barItems.push(cardData);
    }

    let items = normalizeUsageItems(barItems, nowMs);
    const pools = bodyLines !== regionLines && bodyLines.length > 0 ? [regionLines, bodyLines] : [regionLines];
    for (const pool of pools) {
      if (items.length >= 2) break;
      const extra = extractFromLines(pool, nowMs);
      if (extra.length > 0) {
        const seenKinds = new Set(items.map((x) => x.windowKind));
        items = normalizeUsageItems([...items, ...extra.filter((t) => !seenKinds.has(t.windowKind))], nowMs);
      }
    }

    let rescueLines = null;
    if (items.length === 0) {
      rescueLines = collectRescue(doc);
      if (!planTier && rescueLines.length > 0) planTier = detectTier(rescueLines);
      if (rescueLines.length > 0) items = extractFromLines(rescueLines, nowMs);
    }

    const buildDiag = () => ({
      path: safePath,
      rawBars: rawCount,
      validBars: validBars.length,
      textLines: regionLines.length,
      rescueLines: (rescueLines || []).length,
      bodyTextLen: doc?.body ? String(doc.body.textContent || '').length : 0,
      bodyTags: Array.from(doc?.body?.children || [])
        .slice(0, 6)
        .map((c) => String(c.tagName || '').toLowerCase().replace(/[^a-z0-9-]/g, ''))
        .filter(Boolean)
        .join(','),
      iframeCount: doc?.querySelectorAll ? doc.querySelectorAll('iframe').length : 0,
      pctLines: regionLines.filter((l) => parsePct(l) !== null).length,
      hasCurHeading: regionLines.some((l) => classifyHeading(l)?.kind === 'current'),
      hasWkHeading: regionLines.some((l) => classifyHeading(l)?.kind === 'weekly'),
      hasSpinner: Boolean(hasSpinner),
    });

    if (
      items.length === 0 &&
      regionLines.length === 0 &&
      validBars.length === 0 &&
      (rescueLines || (rescueLines = collectRescue(doc))).length === 0
    ) {
      return { ready: false, reason: hasSpinner ? 'loading_spinner' : 'empty_shell', diag: buildDiag() };
    }

    if (items.length === 0 && hasSpinner && validBars.length === 0) {
      return { ready: false, reason: 'loading_spinner', diag: buildDiag() };
    }

    if (items.length === 0 && validBars.length === 0 && regionLines.some((l) => l.length <= 80 && UPSTREAM_ERR_RE.test(l))) {
      return { ready: true, ok: false, errorCode: 'upstream_error', errorText: '页面暂时返回「出了点问题」' };
    }

    const summaryLines = items.length
      ? []
      : regionLines
          .filter((l) => l.length <= 80 && !BARE_HDR_RE.test(l) && ALLOW_SUM_RE.test(l) && SUBST_SUM_RE.test(l))
          .slice(0, 4);

    if (items.length > 0 || summaryLines.length > 0) {
      return { ready: true, ok: true, accountPath: pathname || '/usage', planTier, items, summaryLines };
    }
    return { ready: false, reason: 'no_quota_cards', diag: buildDiag() };
  }

  const api = {
    extractUsageFromDOM,
    normalizeUsageItems,
    redactEmail,
    parseResetAtMs,
    validateUsageUrl,
    isExcludedElement,
  };
  rootScope.__geminiUsageParser = api;
  if (typeof module !== 'undefined' && module.exports) {
    module.exports = api;
  }
})(typeof globalThis !== 'undefined' ? globalThis : window);
