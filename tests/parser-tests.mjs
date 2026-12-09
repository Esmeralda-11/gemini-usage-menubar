// Gemini Usage MenuBar v5.1.0 — Real-DOM Parser, Privacy Firewall & Extension Contract Tests (T01..T17)
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { createRequire } from 'node:module';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import vm from 'node:vm';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const require = createRequire(import.meta.url);

const PARSER_PATH = path.resolve(__dirname, '..', 'chrome-bridge', 'parser.js');
const BACKGROUND_PATH = path.resolve(__dirname, '..', 'chrome-bridge', 'background.js');
const POPUP_PATH = path.resolve(__dirname, '..', 'chrome-bridge', 'popup.js');
const CONTENT_PATH = path.resolve(__dirname, '..', 'chrome-bridge', 'content.js');
const MANIFEST_PATH = path.resolve(__dirname, '..', 'chrome-bridge', 'manifest.json');
const parser = require(PARSER_PATH);

const NodeConst = {
  ELEMENT_NODE: 1,
  TEXT_NODE: 3,
  DOCUMENT_FRAGMENT_NODE: 11,
  DOCUMENT_POSITION_PRECEDING: 2,
  DOCUMENT_POSITION_FOLLOWING: 4,
};

const NodeFilterConst = {
  SHOW_ELEMENT: 1,
  SHOW_TEXT: 4,
  FILTER_ACCEPT: 1,
  FILTER_REJECT: 2,
  FILTER_SKIP: 3,
};

class MiniNode {
  constructor(nodeType) {
    this.nodeType = nodeType;
    this.parentElement = null;
    this.parentNode = null;
    this.childNodes = [];
    this._docOrder = 0;
  }

  getRootNode() {
    let cur = this;
    while (cur.parentNode) {
      cur = cur.parentNode;
    }
    return cur;
  }

  contains(other) {
    for (let cur = other; cur; cur = cur.parentElement) {
      if (cur === this) return true;
    }
    return false;
  }

  compareDocumentPosition(other) {
    if (other === this) return 0;
    return other._docOrder < this._docOrder
      ? NodeConst.DOCUMENT_POSITION_PRECEDING
      : NodeConst.DOCUMENT_POSITION_FOLLOWING;
  }
}

class MiniText extends MiniNode {
  constructor(val) {
    super(NodeConst.TEXT_NODE);
    this.nodeValue = String(val);
  }

  get textContent() {
    return this.nodeValue;
  }
}

class MiniShadowRoot extends MiniNode {
  constructor(host, children = []) {
    super(NodeConst.DOCUMENT_FRAGMENT_NODE);
    this.host = host;
    for (const c of children) {
      const node = typeof c === 'string' ? new MiniText(c) : c;
      node.parentNode = this;
      node.parentElement = null;
      this.childNodes.push(node);
    }
  }
}

class MiniElement extends MiniNode {
  constructor(tagName, attrs = {}, children = []) {
    super(NodeConst.ELEMENT_NODE);
    this.tagName = tagName.toUpperCase();
    this.attrs = {};
    this.style = {};
    this.hidden = false;
    this.inert = false;
    this.shadowRoot = null;
    this._rect = null;

    for (const [k, v] of Object.entries(attrs)) {
      if (k === 'hidden') {
        this.hidden = Boolean(v);
      } else if (k === 'inert') {
        this.inert = Boolean(v);
      } else if (k === 'open') {
        if (v) this.attrs.open = '';
        this.open = Boolean(v);
      } else if (k === 'style' && typeof v === 'object') {
        this.style = v;
      } else if (k === '_rect' && typeof v === 'object') {
        this._rect = v;
      } else if (k === '_shadow' && Array.isArray(v)) {
        this.shadowRoot = new MiniShadowRoot(this, v);
      } else {
        this.attrs[k.toLowerCase()] = String(v);
      }
    }

    this.className = this.attrs.class || '';
    for (const c of children) {
      this.appendChild(typeof c === 'string' ? new MiniText(c) : c);
    }
  }

  appendChild(child) {
    child.parentElement = this;
    child.parentNode = this;
    this.childNodes.push(child);
    return child;
  }

  getBoundingClientRect() {
    return this._rect || { width: 0, height: 0, top: 0, left: 0, right: 0, bottom: 0 };
  }

  getAttribute(name) {
    const k = name.toLowerCase();
    return Object.prototype.hasOwnProperty.call(this.attrs, k) ? this.attrs[k] : null;
  }

  get textContent() {
    return this.childNodes.map((c) => c.textContent).join(' ');
  }

  get innerText() {
    if (
      this.hidden ||
      (this.style && (this.style.display === 'none' || this.style.visibility === 'hidden'))
    ) {
      return '';
    }
    return this.childNodes
      .map((c) => (c.nodeType === 3 ? c.nodeValue : c.innerText))
      .filter((s) => s && s.trim())
      .join('\n');
  }

  matches(selectorList) {
    return selectorList.split(',').some((raw) => {
      const sel = raw.trim();
      if (!sel) return false;
      if (sel === 'dialog:not([open])') {
        return this.tagName === 'DIALOG' && !this.open && this.getAttribute('open') === null;
      }
      if (sel.startsWith('.')) {
        return this.className.split(/\s+/).includes(sel.slice(1));
      }
      const attrMatch = sel.match(/^\[([^=\]]+)(?:="([^"]*)")?\]$/);
      if (attrMatch) {
        const [, attr, val] = attrMatch;
        if (attr === 'hidden') return this.hidden || this.getAttribute('hidden') !== null;
        if (attr === 'inert') return this.inert || this.getAttribute('inert') !== null;
        const actual = this.getAttribute(attr);
        return val === undefined ? actual !== null : actual === val;
      }
      return this.tagName.toLowerCase() === sel.toLowerCase();
    });
  }

  querySelectorAll(sel) {
    const out = [];
    const walk = (n) => {
      for (const c of n.childNodes) {
        if (c.nodeType === 1) {
          if (c.matches(sel)) out.push(c);
          walk(c);
        }
      }
    };
    walk(this);
    return out;
  }

  querySelector(sel) {
    return this.querySelectorAll(sel)[0] || null;
  }
}

function makeDoc(bodyChildren, docOpts = {}) {
  const body = new MiniElement(
    'body',
    { _rect: docOpts.bodyRect || { width: 1280, height: 800 } },
    bodyChildren,
  );
  const documentElement = new MiniElement('html', {}, [body]);
  let seq = 0;
  const numberTree = (n) => {
    n._docOrder = ++seq;
    if (n.shadowRoot) numberTree(n.shadowRoot);
    for (const c of n.childNodes) numberTree(c);
  };
  numberTree(documentElement);

  return {
    body,
    documentElement,
    defaultView: {
      Node: NodeConst,
      NodeFilter: NodeFilterConst,
      getComputedStyle: (el) => el.style || {},
    },
    hidden: Boolean(docOpts.hidden),
    visibilityState: docOpts.visibilityState || (docOpts.hidden ? 'hidden' : 'visible'),
    querySelector: (s) => documentElement.querySelector(s),
    querySelectorAll: (s) => documentElement.querySelectorAll(s),
  };
}

const el = (tag, attrs, children) => new MiniElement(tag, attrs, children);
const NOW = new Date(2026, 11, 7, 12, 15, 0, 0).getTime();
const LOC = { href: 'https://gemini.google.com/u/0/usage', pathname: '/u/0/usage' };

// T01: Standard 2-card Angular DOM without <main>, with <bard-sidenav> & <mat-icon>info</mat-icon>
{
  assert.equal(typeof parser.normalizeUsageItems, 'undefined', 'Normalization moved to Swift single source of truth');
  const doc = makeDoc([
    el('bard-sidenav', {}, [el('div', {}, ['发起新对话', '库', '已安排', '示例历史对话'])]),
    el('div', {}, [
      el('div', {}, ['用量限额', 'ULTRA']),
      el('div', {}, [
        el('div', {}, [
          el('div', {}, [
            el('div', {}, ['当前用量', el('mat-icon', {}, ['info'])]),
            el('div', { role: 'progressbar', 'aria-valuenow': '3', 'aria-valuemax': '100' }, []),
            el('div', {}, ['已用 3%']),
            el('div', {}, ['重置时间：15:42']),
          ]),
        ]),
        el('div', {}, [
          el('div', {}, [
            el('div', {}, ['每周用量', el('mat-icon', {}, ['info'])]),
            el('div', { role: 'progressbar', 'aria-valuenow': '18', 'aria-valuemax': '100' }, []),
            el('div', {}, ['已用 18%']),
            el('div', {}, ['周一 06:00 重置']),
          ]),
        ]),
      ]),
    ]),
  ]);
  const res = parser.extractUsageFromDOM(doc, LOC, NOW);
  assert.equal(res.ok, true, 'T01 ok');
  assert.equal(res.planTier, 'ULTRA', 'T01 planTier');
  assert.equal(res.items.length, 2, 'T01 2 cards');
  assert.equal(res.items[0].windowKind, 'current');
  assert.equal(res.items[0].headingExplicit, true);
  assert.equal('label' in res.items[0], false);
  assert.equal(res.items[0].percent, 3);
  assert.equal(res.items[1].windowKind, 'weekly');
  assert.equal(res.items[1].headingExplicit, true);
  assert.equal(res.items[1].percent, 18);
  assert.equal(res.summaryLines.length, 0);
  console.log('PASS T01: 2-card Angular DOM without <main> + mat-icon stripped');
}

// T02: Single bar + footnote mentioning "每周"
{
  const doc = makeDoc([
    el('div', {}, [
      el('div', {}, ['用量限额', 'ULTRA']),
      el('div', {}, [
        el('div', {}, ['当前用量', el('mat-icon', {}, ['info'])]),
        el('div', { role: 'progressbar', 'aria-valuenow': '3' }, []),
        el('div', {}, ['重置时间：15:42']),
        el('p', {}, ['提示：当前用量同时受每周总上限约束，高级模型会消耗更多额度。']),
      ]),
    ]),
  ]);
  const res = parser.extractUsageFromDOM(doc, LOC, NOW);
  assert.equal(res.ok, true);
  assert.equal(res.items.length, 1);
  assert.equal(res.items[0].windowKind, 'current');
  assert.equal(res.items[0].headingExplicit, true);
  assert.equal(res.items[0].percent, 3);
  console.log('PASS T02: Single bar + "每周" footnote -> raw extraction stays current');
}

// T03: Nested progressbar + Angular mat-spinner + display:none hidden bar
{
  const doc = makeDoc([
    el('mat-spinner', { role: 'progressbar', mode: 'indeterminate' }, []),
    el('div', { style: { display: 'none' } }, [
      el('div', { role: 'progressbar', 'aria-valuenow': '99' }, []),
    ]),
    el('div', {}, [
      el('div', {}, [
        el('span', {}, ['当前用量']),
        el('div', { role: 'progressbar', 'aria-valuenow': '5' }, [
          el('div', { role: 'progressbar', 'aria-valuenow': '5' }, []),
        ]),
        el('span', {}, ['重置时间：15:42']),
      ]),
      el('div', {}, [
        el('span', {}, ['每周用量']),
        el('div', { role: 'progressbar', 'aria-valuenow': '40' }, []),
        el('span', {}, ['周四 06:00 重置']),
      ]),
    ]),
  ]);
  const res = parser.extractUsageFromDOM(doc, LOC, NOW);
  assert.equal(res.items.length, 2);
  assert.equal(res.items[0].windowKind, 'current');
  assert.equal(res.items[0].percent, 5);
  assert.equal(res.items[1].windowKind, 'weekly');
  assert.equal(res.items[1].percent, 40);
  console.log('PASS T03: Ignores mat-spinner, hidden bar, and nested progressbar');
}

// T04: Sidebar poisoning ("发起新对话", "每周周报机密", "出了点问题怎么修", sample email)
{
  const fakeSidebarMail = ['sample-acct', 'example.org'].join('@');
  const doc = makeDoc([
    el('nav', {}, [
      el('div', {}, ['发起新对话', '每周周报机密数据', 'Gemini 出了点问题怎么修', fakeSidebarMail]),
    ]),
    el('div', {}, [
      el('div', {}, [
        el('span', {}, ['当前用量']),
        el('div', { role: 'progressbar', 'aria-valuenow': '10' }, []),
        el('span', {}, ['重置时间：15:42']),
      ]),
    ]),
  ]);
  const res = parser.extractUsageFromDOM(doc, LOC, NOW);
  assert.equal(res.ok, true);
  assert.equal(res.items[0].windowKind, 'current');
  const serialized = JSON.stringify(res);
  assert.ok(!serialized.includes('发起新对话'));
  assert.ok(!serialized.includes('每周周报'));
  assert.ok(!serialized.includes(fakeSidebarMail));
  assert.equal(
    parser.redactEmail(`联系 ${['user.name+tag', 'example.org'].join('@')} 获取帮助`),
    '联系 获取帮助',
  );
  console.log('PASS T04: Zero sidebar privacy leak & zero false upstream_error');
}

// T05: Bilingual English + tricky time parsing edge cases
{
  const doc = makeDoc([
    el('div', {}, [
      el('div', {}, ['AI ULTRA']),
      el('div', {}, [
        el('div', {}, [
          el('h3', {}, ['Current usage']),
          el('div', { role: 'progressbar', 'aria-valuenow': '97' }, []),
          el('span', {}, ['97% remaining']),
          el('span', {}, ['Resets at 3:42 PM']),
        ]),
        el('div', {}, [
          el('h3', {}, ['Weekly limit']),
          el('div', { role: 'progressbar', 'aria-valuenow': '80' }, []),
          el('span', {}, ['80% remaining']),
          el('span', {}, ['Resets Thu, 6:00 AM']),
        ]),
      ]),
    ]),
  ]);
  const res = parser.extractUsageFromDOM(doc, LOC, NOW);
  assert.equal(res.planTier, 'ULTRA');
  assert.equal(res.items.length, 2);
  assert.equal(res.items[0].windowKind, 'current');
  assert.equal(res.items[0].valueKind, 'remaining');
  assert.equal(res.items[1].windowKind, 'weekly');
  assert.equal(parser.parseResetAtMs('Resets in 1 hr, 30 mins', NOW), NOW + 90 * 60_000);
  assert.equal(parser.parseResetAtMs('重置时间：25:99', NOW), null);
  assert.ok(parser.parseResetAtMs('重置时间：12:10', NOW) < NOW);
  assert.equal(new Date(parser.parseResetAtMs('晚上 12:30', NOW)).getHours(), 0);
  console.log('PASS T05: English bilingual + time boundary edge cases');
}

// T06: Browser-side lightweight exact-duplicate deduplication vs raw conflict passthrough to Swift
{
  const duplicateBarsDoc = makeDoc([
    el('div', {}, [
      el('div', {}, [
        el('h3', {}, ['每周用量']),
        el('div', { role: 'progressbar', 'aria-valuenow': '3' }, []),
        el('span', {}, ['重置时间：15:42']),
      ]),
      el('div', {}, [
        el('h3', {}, ['每周用量']),
        el('div', { role: 'progressbar', 'aria-valuenow': '3' }, []),
        el('span', {}, ['重置时间：15:42']),
      ]),
    ]),
  ]);
  const dupRes = parser.extractUsageFromDOM(duplicateBarsDoc, LOC, NOW);
  assert.equal(dupRes.items.length, 1, 'Exact duplicate DOM cards deduplicated so background/content do not miscount 2 cards');
  assert.equal(dupRes.items[0].windowKind, 'weekly', 'Browser parser does not rewrite windowKind');

  const twoDistinctWeeklyDoc = makeDoc([
    el('div', {}, [
      el('div', {}, [
        el('h3', {}, ['每周用量']),
        el('div', { role: 'progressbar', 'aria-valuenow': '25' }, []),
        el('span', {}, ['周四 06:00 重置']),
      ]),
      el('div', {}, [
        el('h3', {}, ['每周用量']),
        el('div', { role: 'progressbar', 'aria-valuenow': '3' }, []),
        el('span', {}, ['重置时间：15:42']),
      ]),
    ]),
  ]);
  const conflictRes = parser.extractUsageFromDOM(twoDistinctWeeklyDoc, LOC, NOW);
  assert.equal(conflictRes.items.length, 2, 'Distinct conflicting cards passed intact to Swift for normalization');
  assert.equal(conflictRes.items[0].percent, 25);
  assert.equal(conflictRes.items[1].percent, 3);
  console.log('PASS T06: Lightweight exact-duplicate deduplication & raw conflict passthrough');
}

// T07: Raw DOM extraction preserves explicit heading flag on single weekly card in final 3 hours
{
  const singleWeeklyDoc = makeDoc([
    el('div', {}, [
      el('div', {}, [
        el('h3', {}, ['每周用量']),
        el('div', { role: 'progressbar', 'aria-valuenow': '85' }, []),
        el('span', {}, ['已用 85%']),
        el('span', {}, ['重置时间：15:42']),
      ]),
    ]),
  ]);
  const res = parser.extractUsageFromDOM(singleWeeklyDoc, LOC, NOW);
  assert.equal(res.ok, true);
  assert.equal(res.items.length, 1);
  assert.equal(res.items[0].windowKind, 'weekly');
  assert.equal(res.items[0].headingExplicit, true);
  assert.equal(res.items[0].percent, 85);
  assert.ok(res.items[0].resetAtMs > NOW && res.items[0].resetAtMs - NOW <= 4 * 3600_000);
  console.log('PASS T07: Raw DOM extraction preserves headingExplicit=true on single weekly card in last 3h');
}

// T09: Pre-bar subtitle mentioning "每周" + real-world compact Chinese date "12月9日2:42"
{
  const doc = makeDoc([
    el('div', {}, [
      el('div', {}, [
        el('h3', {}, ['当前用量']),
        el('p', {}, ['此用量同时计入您的每周用量']),
        el('div', { role: 'progressbar', 'aria-valuenow': '0' }, []),
        el('div', {}, ['重置时间：20:42']),
      ]),
      el('div', {}, [
        el('h3', {}, ['每周用量']),
        el('div', { role: 'progressbar', 'aria-valuenow': '2' }, []),
        el('div', {}, ['重置时间：12月9日2:42']),
      ]),
    ]),
  ]);
  const res = parser.extractUsageFromDOM(doc, LOC, NOW);
  assert.equal(res.ok, true);
  assert.equal(res.items.length, 2);
  assert.equal(res.items[0].windowKind, 'current');
  assert.equal(res.items[0].percent, 0);
  assert.equal(res.items[1].windowKind, 'weekly');
  assert.equal(res.items[1].percent, 2);
  const dt = new Date(res.items[1].resetAtMs);
  assert.equal(dt.getMonth(), 11);
  assert.equal(dt.getDate(), 9);
  assert.equal(dt.getHours(), 2);
  assert.equal(dt.getMinutes(), 42);
  console.log('PASS T09: Pre-bar weekly subtitle immunity + compact "12月9日2:42" date');
}

// T10: Unactivated Background Zero-Size Tab Regression
{
  const zeroRect = { width: 0, height: 0, top: 0, left: 0, right: 0, bottom: 0 };
  const doc = makeDoc(
    [
      el('div', { role: 'dialog', 'aria-modal': 'true' }, [
        el('div', {}, ['每周用量']),
        el('div', { role: 'progressbar', 'aria-valuenow': '99', _rect: { width: 300, height: 8 } }, []),
      ]),
      el('dialog', {}, [el('div', { role: 'progressbar', 'aria-valuenow': '88' }, [])]),
      el('div', { inert: true }, [el('div', { role: 'progressbar', 'aria-valuenow': '77' }, [])]),
      el('div', { style: { opacity: '0' }, _rect: zeroRect }, [
        el('div', {}, ['用量限额', 'ULTRA']),
        el('div', { _rect: zeroRect }, [
          el('h3', {}, ['当前用量']),
          el(
            'mat-progress-bar',
            { role: 'progressbar', 'aria-valuenow': '4', _rect: zeroRect, style: { opacity: '0' } },
            [],
          ),
          el('span', {}, ['已用 4%']),
          el('span', {}, ['重置时间：16:30']),
        ]),
        el('div', { _rect: zeroRect }, [
          el('h3', {}, ['每周用量']),
          el(
            'mat-progress-bar',
            { role: 'progressbar', 'aria-valuenow': '21', _rect: zeroRect, style: { opacity: '0' } },
            [],
          ),
          el('span', {}, ['已用 21%']),
          el('span', {}, ['周四 06:00 重置']),
        ]),
      ]),
    ],
    { hidden: true, visibilityState: 'hidden', bodyRect: { width: 1280, height: 800 } },
  );
  const res = parser.extractUsageFromDOM(doc, LOC, NOW);
  assert.equal(res.ready, true);
  assert.equal(res.ok, true);
  assert.equal(res.planTier, 'ULTRA');
  assert.equal(res.items.length, 2);
  assert.equal(res.items[0].windowKind, 'current');
  assert.equal(res.items[0].percent, 4);
  assert.equal(res.items[1].windowKind, 'weekly');
  assert.equal(res.items[1].percent, 21);
  console.log('PASS T10: Unactivated 0x0 background tab + paused opacity:0 animation succeeds without modal leak');
}

// T11: Spinner Loading Guard + wrong_path + Open ShadowRoot + No-Space "已用3%"
{
  const loadingDoc = makeDoc([
    el('div', {}, [
      el('h1', {}, ['用量限额']),
      el('span', {}, ['ULTRA']),
      el('mat-progress-bar', { role: 'progressbar', class: 'mdc-linear-progress--indeterminate' }, []),
    ]),
  ]);
  const loadingRes = parser.extractUsageFromDOM(loadingDoc, LOC, NOW);
  assert.equal(loadingRes.ready, false);
  assert.equal(loadingRes.reason, 'loading_spinner');

  const wrongPathRes = parser.extractUsageFromDOM(
    makeDoc([el('div', {}, ['你好，今天想聊些什么？'])]),
    { href: 'https://gemini.google.com/u/0/app', pathname: '/u/0/app' },
    NOW,
  );
  assert.equal(wrongPathRes.ready, false);
  assert.equal(wrongPathRes.reason, 'wrong_path');

  const shadowDoc = makeDoc([
    el('div', {}, [
      el('div', {}, [
        el('h3', {}, ['当前用量']),
        el('md-linear-progress', { _shadow: [el('div', { role: 'progressbar' }, [])] }, []),
        el('span', {}, ['已用3%']),
        el('span', {}, ['3 小时 15 分后重置']),
      ]),
      el('div', {}, [
        el('h3', {}, ['每周用量']),
        el(
          'md-linear-progress',
          { _shadow: [el('div', { role: 'progressbar', 'aria-valuetext': '剩余82%' }, [])] },
          [],
        ),
        el('span', {}, ['重置时间：12月10日 06:00']),
      ]),
    ]),
  ]);
  const shadowRes = parser.extractUsageFromDOM(shadowDoc, LOC, NOW);
  assert.equal(shadowRes.ok, true);
  assert.equal(shadowRes.items.length, 2);
  assert.equal(shadowRes.items[0].windowKind, 'current');
  assert.equal(shadowRes.items[0].percent, 3);
  assert.equal(shadowRes.items[0].valueKind, 'used');
  assert.equal(shadowRes.items[1].windowKind, 'weekly');
  assert.equal(shadowRes.items[1].percent, 82);
  assert.equal(shadowRes.items[1].valueKind, 'remaining');
  console.log('PASS T11: Spinner premature-ready guard + wrong_path diagnostic + ShadowRoot & no-space "已用3%"');
}

// T14: Strategy 2 Text Fallback + Self aria-hidden=true Progressbar Rescue
{
  const locU1 = { href: LOC.href.replace('0', '1'), pathname: LOC.pathname.replace('0', '1') };
  const fakeMailA = ['vip-user', 'example.org'].join('@');
  const cssOnlyDoc = makeDoc([
    el('bard-sidenav-container', {}, [
      el('bard-sidenav', {}, [
        el('chat-history', {}, [
          el('div', {}, ['当前用量报警排查 95%', '每周用量预算汇报 88%', '重置生产集群指南', fakeMailA]),
        ]),
      ]),
      el('bard-sidenav-content', {}, [
        el('div', {}, ['用量限额', 'GOOGLE AI ULTRA']),
        el('div', { class: 'quota-cards-grid' }, [
          el('div', { class: 'quota-card' }, [
            el('h3', {}, ['当前用量', el('mat-icon', {}, ['info_outline'])]),
            el('p', {}, ['此用量同时计入您的每周用量']),
            el('div', { class: 'css-track' }, [el('div', { class: 'css-fill', style: { width: '0%' } }, [])]),
            el('div', {}, ['已用 0%']),
            el('div', {}, [el('span', {}, ['重置时间：']), el('span', {}, ['20:42'])]),
          ]),
          el('div', { class: 'quota-card' }, [
            el('h3', {}, ['每周用量', el('mat-icon', {}, ['info_outline'])]),
            el('div', { class: 'css-track' }, [el('div', { class: 'css-fill', style: { width: '2%' } }, [])]),
            el('div', {}, ['2%']),
            el('div', {}, ['已用']),
            el('div', {}, ['重置时间：12月9日2:42']),
          ]),
        ]),
      ]),
    ]),
  ]);
  const resCssOnly = parser.extractUsageFromDOM(cssOnlyDoc, locU1, NOW);
  assert.equal(resCssOnly.ready, true);
  assert.equal(resCssOnly.ok, true);
  assert.equal(resCssOnly.planTier, 'ULTRA');
  assert.equal(resCssOnly.items.length, 2);
  assert.equal(resCssOnly.items[0].windowKind, 'current');
  assert.equal(resCssOnly.items[0].percent, 0);
  assert.equal(resCssOnly.items[0].resetText, '重置时间：20:42');
  assert.equal(resCssOnly.items[1].windowKind, 'weekly');
  assert.equal(resCssOnly.items[1].percent, 2);
  assert.equal(resCssOnly.items[1].resetText, '重置时间：12月9日2:42');
  assert.equal(resCssOnly.summaryLines.length, 0);
  const rawT14A = JSON.stringify(resCssOnly);
  assert.ok(!rawT14A.includes('报警排查') && !rawT14A.includes(fakeMailA) && !rawT14A.includes('95'));

  const selfAriaHiddenDoc = makeDoc([
    el('bard-sidenav', {}, [
      el('div', {}, ['每周侧栏干扰']),
      el('div', { role: 'progressbar', 'aria-hidden': 'true', 'aria-valuenow': '76' }, []),
    ]),
    el('div', { 'aria-hidden': 'true' }, [
      el('h3', {}, ['当前用量']),
      el('div', { role: 'progressbar', 'aria-valuenow': '91' }, []),
    ]),
    el('div', {}, [
      el('div', {}, ['ULTRA']),
      el('div', {}, [
        el('h3', {}, ['当前用量']),
        el(
          'mat-progress-bar',
          { role: 'progressbar', 'aria-hidden': 'true', 'aria-valuenow': '0', 'aria-valuemax': '100' },
          [],
        ),
        el('span', {}, ['已用 0%']),
        el('span', {}, ['重置时间：20:42']),
      ]),
      el('div', {}, [
        el('h3', {}, ['每周用量']),
        el('progress', { 'aria-hidden': 'true', value: '2', max: '100' }, []),
        el('span', {}, ['已用 2%']),
        el('span', {}, ['重置时间：12月9日2:42']),
      ]),
    ]),
  ]);
  const resAriaBar = parser.extractUsageFromDOM(selfAriaHiddenDoc, LOC, NOW);
  assert.equal(resAriaBar.ok, true);
  assert.equal(resAriaBar.items.length, 2);
  assert.equal(resAriaBar.items[0].percent, 0);
  assert.equal(resAriaBar.items[1].percent, 2);
  console.log('PASS T14: Pure-CSS Strategy 2 text fallback (0 sidebar leak) + self aria-hidden=true progressbar rescue');
}

// T15: Open Shadow DOM Full Cards + Zero-Privacy Numeric diag Contract Verification
{
  const locU1 = { href: LOC.href.replace('0', '1'), pathname: LOC.pathname.replace('0', '1') };
  const fakeMailB = ['shadow-owner', 'example.org'].join('@');
  const openShadowCardsDoc = makeDoc([
    el(
      'bard-sidenav',
      {
        _shadow: [
          el('div', {}, ['每周私密路线图 77%', fakeMailB]),
          el('div', { role: 'progressbar', 'aria-valuenow': '77' }, []),
        ],
      },
      [],
    ),
    el(
      'gemini-usage-dashboard',
      {
        _shadow: [
          el('div', {}, ['用量限额', 'ULTRA']),
          el('div', { class: 'shadow-grid' }, [
            el(
              'gemini-usage-card',
              {
                _shadow: [
                  el('div', { class: 'card-shell' }, [
                    el('h3', {}, ['当前用量']),
                    el(
                      'div',
                      { role: 'progressbar', 'aria-hidden': 'true', 'aria-valuenow': '0', 'aria-valuemax': '100' },
                      [],
                    ),
                    el('span', {}, ['已用 0%']),
                    el('span', {}, ['重置时间：20:42']),
                  ]),
                ],
              },
              [],
            ),
            el(
              'gemini-usage-card',
              {
                _shadow: [
                  el('div', { class: 'card-shell' }, [
                    el('h3', {}, ['每周用量']),
                    el(
                      'md-linear-progress',
                      {
                        'aria-hidden': 'true',
                        _shadow: [el('div', { role: 'progressbar', 'aria-valuenow': '2', 'aria-valuemax': '100' }, [])],
                      },
                      [],
                    ),
                    el('span', {}, ['已用 2%']),
                    el('span', {}, ['重置时间：12月9日2:42']),
                  ]),
                ],
              },
              [],
            ),
          ]),
        ],
      },
      [],
    ),
  ]);
  const resShadow = parser.extractUsageFromDOM(openShadowCardsDoc, locU1, NOW);
  assert.equal(resShadow.ok, true);
  assert.equal(resShadow.planTier, 'ULTRA');
  assert.equal(resShadow.items.length, 2);
  assert.equal(resShadow.items[0].percent, 0);
  assert.equal(resShadow.items[1].percent, 2);
  assert.ok(!JSON.stringify(resShadow).includes('私密路线图') && !JSON.stringify(resShadow).includes(fakeMailB));

  const openShadowTextOnlyDoc = makeDoc([
    el(
      'gemini-usage-view',
      {
        _shadow: [
          el('div', {}, [
            el('h3', {}, ['Current usage']),
            el('span', {}, ['100% remaining']),
            el('span', {}, ['Resets at 8:42 PM']),
          ]),
          el('div', {}, [
            el('h3', {}, ['Weekly usage']),
            el('span', {}, ['98% remaining']),
            el('span', {}, ['Resets Wed, 2:42 AM']),
          ]),
        ],
      },
      [],
    ),
  ]);
  const resShadowText = parser.extractUsageFromDOM(openShadowTextOnlyDoc, LOC, NOW);
  assert.equal(resShadowText.ok, true);
  assert.equal(resShadowText.items.length, 2);
  assert.equal(resShadowText.items[0].percent, 100);
  assert.equal(resShadowText.items[1].percent, 98);

  const fakeMailC = ['owner-c', 'example.org'].join('@');
  const unhydratedDoc = makeDoc([
    el('bard-sidenav', {}, [el('div', {}, ['内部路线图清单_2026', fakeMailC])]),
    el('div', {}, [el('h1', {}, ['用量限额']), el('span', {}, ['内部测试页描述文案 sample_text_xyz'])]),
  ]);
  const failRes = parser.extractUsageFromDOM(unhydratedDoc, locU1, NOW);
  assert.equal(failRes.ready, false);
  assert.equal(failRes.reason, 'no_quota_cards');
  const expectedDiagKeys = [
    'bodyTags',
    'bodyTextLen',
    'hasCurHeading',
    'hasSpinner',
    'hasWkHeading',
    'iframeCount',
    'path',
    'pctLines',
    'rawBars',
    'rescueLines',
    'textLines',
    'validBars',
  ];
  assert.deepEqual(Object.keys(failRes.diag).sort(), expectedDiagKeys);
  const serializedDiag = JSON.stringify(failRes.diag);
  assert.ok(
    !serializedDiag.includes('内部路线图清单') &&
      !serializedDiag.includes(fakeMailC) &&
      !serializedDiag.includes('sample_text_xyz'),
  );

  const slugLoc = {
    href: LOC.href.replace('usage', 'chat-slug-98765'),
    pathname: LOC.pathname.replace('usage', 'chat-slug-98765'),
  };
  const slugRes = parser.extractUsageFromDOM(unhydratedDoc, slugLoc, NOW);
  assert.equal(slugRes.ready, false);
  assert.ok(!JSON.stringify(slugRes).includes('chat-slug-98765'));
  console.log('PASS T15: Full Open Shadow DOM cards + zero-privacy numeric diag contract');
}

// T16: Exact real Gemini Ultra live DOM fixture (<side-navigation-v2>, barless 每周限额 reset-before-%, overlay rescue)
{
  const realUltraShellDoc = makeDoc([
    el('side-navigation-v2', {}, [
      el('bard-sidenav', {}, [el('div', {}, ['发起新对话']), el('div', {}, ['侧栏历史对话标题_2026'])]),
      el('div', { class: 'usage-shell' }, [
        el('h1', {}, ['用量限额']),
        el('span', {}, ['ULTRA']),
        el('p', {}, ['方案的用量限额决定你在一段时间内可享受的 Gemini 用量。']),
        el('span', {}, ['刚刚更新']),
        el('div', { class: 'card-current' }, [
          el('span', {}, ['当前用量']),
          el('span', {}, ['已使用 15%']),
          el('div', { role: 'progressbar', 'aria-valuenow': '15', 'aria-valuemax': '100' }, []),
          el('span', {}, ['重置时间：20:42']),
        ]),
        el('div', { class: 'card-weekly-no-bar' }, [
          el('div', { class: 'left' }, [
            el('span', {}, ['每周限额']),
            el('span', {}, ['重置时间：12月9日2:42']),
          ]),
          el('span', { class: 'right' }, ['已使用 3%']),
        ]),
        el('div', { class: 'extra' }, [
          el('span', {}, ['用量设置']),
          el('span', {}, ['额外用量']),
          el('span', {}, ['已关闭']),
        ]),
      ]),
    ]),
  ]);
  const r1 = parser.extractUsageFromDOM(realUltraShellDoc, LOC, NOW);
  assert.equal(r1.ok, true);
  assert.equal(r1.planTier, 'ULTRA');
  assert.equal(r1.items.length, 2);
  assert.equal(r1.items[0].windowKind, 'current');
  assert.equal(r1.items[0].percent, 15);
  assert.equal(r1.items[0].valueKind, 'used');
  assert.equal(r1.items[0].resetText, '重置时间：20:42');
  assert.equal(r1.items[1].windowKind, 'weekly');
  assert.equal(r1.items[1].percent, 3);
  assert.equal(r1.items[1].valueKind, 'used');
  assert.equal(r1.items[1].resetText, '重置时间：12月9日2:42');
  assert.deepEqual(r1.summaryLines, []);
  assert.ok(!JSON.stringify(r1).includes('侧栏历史对话标题'));

  const overlayDialogDoc = makeDoc([
    el('main', {}, []),
    el('div', { class: 'cdk-overlay-container' }, [
      el('div', { role: 'dialog', 'aria-modal': 'true' }, [
        el('span', {}, ['ULTRA']),
        el('div', {}, [
          el('span', {}, ['当前用量']),
          el('span', {}, ['已使用 15%']),
          el('span', {}, ['重置时间：20:42']),
        ]),
        el('div', {}, [
          el('span', {}, ['每周限额']),
          el('span', {}, ['重置时间：12月9日2:42']),
          el('span', {}, ['已使用 3%']),
        ]),
      ]),
    ]),
  ]);
  const r2 = parser.extractUsageFromDOM(overlayDialogDoc, LOC, NOW);
  assert.equal(r2.ok, true);
  assert.equal(r2.items.length, 2);
  assert.equal(r2.items[0].percent, 15);
  assert.equal(r2.items[1].percent, 3);
  assert.deepEqual(r2.summaryLines, []);
  console.log('PASS T16: Real Gemini Ultra <side-navigation-v2>, barless 每周限额 (reset-before-%), 已使用 wording & overlay/dialog rescue');
}

// T17: Unhydrated <main> with sensitive <bard-sidenav> / <bard-sidenav-v2> titles -> ready:false & zero leak
{
  const canonicalLoc = { href: LOC.href.replace('/u/0', ''), pathname: '/usage' };
  const unhydratedSensitiveDoc = makeDoc([
    el('bard-sidenav', {}, [
      el('div', {}, ['当前预算削减 35%']),
      el('div', {}, ['重置环境配置与恢复名单_SIDEBAR_MARKER_A']),
    ]),
    el('bard-sidenav-v2', {}, [
      el('div', {}, ['每周开销 60%']),
      el('div', {}, ['恢复内部归档库_SIDEBAR_MARKER_B']),
    ]),
    el('main', {}, []),
  ]);
  const rHydrate = parser.extractUsageFromDOM(unhydratedSensitiveDoc, canonicalLoc, NOW);
  assert.equal(rHydrate.ready, false);
  assert.ok(!JSON.stringify(rHydrate).includes('SIDEBAR_MARKER_A'));
  assert.ok(!JSON.stringify(rHydrate).includes('SIDEBAR_MARKER_B'));
  console.log('PASS T17: Zero unhydrated sidebar/v2-leaf leak');
}

// T12: Upstream error & auth_required DOM detection + content.js #gum_bind scrub & manifest v5.1.0 contract
{
  const upstreamDoc = makeDoc([el('main', {}, [el('div', {}, ['出了点问题，请稍后重试'])])]);
  const upRes = parser.extractUsageFromDOM(upstreamDoc, LOC, NOW);
  assert.equal(upRes.ready, true);
  assert.equal(upRes.ok, false);
  assert.equal(upRes.errorCode, 'upstream_error');

  const signInHost = ['accounts', 'google', 'com'].join('.');
  const signInLoc = { href: LOC.href.replace('gemini.google.com', signInHost), pathname: '/signin' };
  const authRes = parser.extractUsageFromDOM(makeDoc([el('div', {}, ['Sign in'])]), signInLoc, NOW);
  assert.equal(authRes.ready, true);
  assert.equal(authRes.ok, false);
  assert.equal(authRes.errorCode, 'auth_required');

  const manifest = JSON.parse(fs.readFileSync(MANIFEST_PATH, 'utf8'));
  assert.equal(manifest.version, '5.1.0');
  assert.ok(manifest.key && manifest.key.startsWith('MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8A'));
  assert.deepEqual(manifest.permissions, ['nativeMessaging', 'tabs', 'scripting', 'alarms', 'storage']);
  assert.equal(manifest.permissions.includes('identity'), false);
  assert.equal(manifest.permissions.includes('identity.email'), false);

  const bindPrefix = ['#', 'gum_bind='].join('');
  const runContent = (hash) => {
    const sent = [];
    let replaced = null;
    const sb = {
      location: {
        href: `${LOC.href}?pli=1${hash}`,
        pathname: LOC.pathname,
        search: '?pli=1',
        hash,
      },
      history: {
        replaceState: (_s, _t, u) => {
          replaced = u;
        },
      },
      chrome: {
        runtime: {
          sendMessage: (m) => {
            sent.push(m);
            return Promise.resolve({ ok: true });
          },
        },
      },
      document: {},
      Date,
      String,
      Array,
      JSON,
      setInterval: () => 1,
      clearInterval: () => {},
    };
    sb.globalThis = sb;
    vm.runInNewContext(fs.readFileSync(CONTENT_PATH, 'utf8'), sb);
    return { sent, replaced };
  };

  const okBind = runContent(`${bindPrefix}ABCDEF0123456789abcdef0123456789`);
  assert.equal(okBind.sent.length, 1);
  assert.equal(okBind.sent[0].type, 'claim_bind');
  assert.equal(okBind.sent[0].nonce, 'abcdef0123456789abcdef0123456789');
  assert.equal(okBind.replaced, '/u/0/usage?pli=1');
  assert.equal(runContent(`${bindPrefix}short`).sent.length, 0);
  console.log('PASS T12: Upstream/auth DOM states + manifest v5.1.0 permissions + content.js #gum_bind scrub');
}

// T13: Real Angular Material <mat-sidenav-container>/<bard-sidenav-container> & <mat-drawer-container> + Minimal Popup
{
  if (typeof parser.isExcludedElement === 'function') {
    for (const layoutTag of [
      'mat-sidenav-container',
      'bard-sidenav-container',
      'mat-sidenav-content',
      'bard-sidenav-content',
      'mat-drawer-container',
      'mat-drawer-content',
      'sidenav-wrapper',
      'bard-sidenav-shell',
      'sidebar-layout',
      'drawer-viewport',
      'sidenav-main',
      'drawer-body',
    ]) {
      assert.equal(parser.isExcludedElement(el(layoutTag, {}, [])), false);
    }
    for (const panelTag of [
      'mat-sidenav',
      'bard-sidenav',
      'mat-drawer',
      'side-nav',
      'sidebar',
      'app-main-sidebar',
      'chat-history',
      'conversation-list',
      'nav',
      'aside',
    ]) {
      assert.equal(parser.isExcludedElement(el(panelTag, {}, [])), true);
    }
  }

  const fakeOwnerMail = ['owner', 'example.org'].join('@');
  const matSidenavDoc = makeDoc([
    el('bard-sidenav-container', {}, [
      el('mat-sidenav-container', {}, [
        el('bard-sidenav', {}, [
          el('mat-sidenav', {}, [
            el('chat-history', {}, [
              el('conversation-list', {}, [
                el('div', {}, [
                  '私密侧栏标题：2026 核心财务预测',
                  '每周用量复盘草稿',
                  '出了点问题排障笔记',
                  fakeOwnerMail,
                ]),
                el('div', { role: 'progressbar', 'aria-valuenow': '95' }, []),
              ]),
            ]),
          ]),
        ]),
        el('mat-sidenav-content', {}, [
          el('bard-sidenav-content', {}, [
            el('div', {}, ['用量限额', 'ULTRA']),
            el('div', {}, [
              el('div', {}, [
                el('h3', {}, ['当前用量']),
                el('mat-progress-bar', { role: 'progressbar', 'aria-valuenow': '8', 'aria-valuemax': '100' }, []),
                el('span', {}, ['已用 8%']),
                el('span', {}, ['重置时间：17:20']),
              ]),
              el('div', {}, [
                el('h3', {}, ['每周用量']),
                el('mat-progress-bar', { role: 'progressbar', 'aria-valuenow': '31', 'aria-valuemax': '100' }, []),
                el('span', {}, ['已用 31%']),
                el('span', {}, ['周一 06:00 重置']),
              ]),
            ]),
          ]),
        ]),
      ]),
    ]),
  ]);
  const resSidenav = parser.extractUsageFromDOM(matSidenavDoc, LOC, NOW);
  assert.equal(resSidenav.ok, true);
  assert.equal(resSidenav.planTier, 'ULTRA');
  assert.equal(resSidenav.items.length, 2);
  assert.equal(resSidenav.items[0].percent, 8);
  assert.equal(resSidenav.items[1].percent, 31);
  const rawJsonA = JSON.stringify(resSidenav);
  assert.ok(!rawJsonA.includes('私密侧栏标题') && !rawJsonA.includes(fakeOwnerMail));

  const matDrawerDoc = makeDoc([
    el('mat-drawer-container', {}, [
      el('mat-drawer', {}, [
        el('side-nav', {}, [
          el('sidebar', {}, [
            el('div', {}, ['私密抽屉对话：并购条款清单', '每周预算机密']),
            el('div', { role: 'progressbar', 'aria-valuenow': '99' }, []),
          ]),
        ]),
      ]),
      el('mat-drawer-content', {}, [
        el('sidenav-wrapper', {}, [
          el('bard-sidenav-shell', {}, [
            el('sidebar-layout', {}, [
              el('drawer-viewport', {}, [
                el('sidenav-main', {}, [
                  el('drawer-body', {}, [
                    el('div', {}, ['AI PRO']),
                    el('div', {}, [
                      el('div', {}, [
                        el('h3', {}, ['Current usage']),
                        el('div', { role: 'progressbar', 'aria-valuenow': '86' }, []),
                        el('span', {}, ['86% remaining']),
                        el('span', {}, ['Resets in 2 hrs, 15 mins']),
                      ]),
                      el('div', {}, [
                        el('h3', {}, ['Weekly usage']),
                        el('div', { role: 'progressbar', 'aria-valuenow': '62' }, []),
                        el('span', {}, ['62% remaining']),
                        el('span', {}, ['Resets Mon, 6:00 AM']),
                      ]),
                    ]),
                  ]),
                ]),
              ]),
            ]),
          ]),
        ]),
      ]),
    ]),
  ]);
  const resDrawer = parser.extractUsageFromDOM(matDrawerDoc, LOC, NOW);
  assert.equal(resDrawer.ok, true);
  assert.equal(resDrawer.planTier, 'PRO');
  assert.equal(resDrawer.items.length, 2);
  assert.equal(resDrawer.items[0].percent, 86);
  assert.equal(resDrawer.items[1].percent, 62);
  assert.ok(!JSON.stringify(resDrawer).includes('私密抽屉对话'));

  const nodes = new Map(
    ['dot', 'profileLabel', 'stateLabel', 'checkBtn', 'syncBtn'].map((id) => [
      id,
      {
        className: '',
        textContent: '',
        title: '',
        disabled: false,
        listeners: {},
        classList: {
          add(c) {
            this._c = c;
          },
        },
        addEventListener(e, fn) {
          this.listeners[e] = fn;
        },
      },
    ]),
  );
  let popupCb = null;
  vm.runInNewContext(fs.readFileSync(POPUP_PATH, 'utf8'), {
    document: { getElementById: (id) => nodes.get(id) },
    chrome: {
      runtime: {
        lastError: null,
        sendMessage: (_m, cb) => {
          popupCb = cb;
        },
      },
    },
    Boolean,
    setInterval: () => 1,
    clearInterval: () => {},
  });
  popupCb({
    connected: true,
    boundProfileDir: 'Profile 2',
    boundDisplayName: '工作主号',
    inFlight: false,
  });
  assert.equal(nodes.get('profileLabel').textContent, '工作主号');
  assert.equal(nodes.get('syncBtn').disabled, false);
  popupCb({
    connected: true,
    boundProfileDir: null,
    boundDisplayName: null,
    inFlight: false,
  });
  assert.equal(nodes.get('profileLabel').textContent, '待菜单栏关联');
  assert.equal(nodes.get('syncBtn').disabled, true);
  console.log('PASS T13: Angular Material <mat-sidenav-container>/<mat-drawer-container> + v5.1.0 minimal popup');
}

// T08: Security URL validation + background.js extVersion handshake, slim StateEnvelope, passive_tab & #gum_bind contract
{
  const canonicalBase = LOC.href.replace('/u/0/usage', '');
  const wrongHostUrl = LOC.href.replace('gemini.google.com', ['gemini.google.com', 'example', 'org'].join('.'));
  const plainSchemeUrl = LOC.href.replace('https', 'ftp');
  const portCustomUrl = LOC.href.replace('.com', '.com:8443');
  const userPartUrl = LOC.href.replace('//', '//acct@');
  const chatAppUrl = LOC.href.replace('/u/0/usage', '/app');

  if (typeof parser.validateUsageUrl === 'function') {
    assert.equal(parser.validateUsageUrl(wrongHostUrl), null);
    assert.equal(parser.validateUsageUrl(plainSchemeUrl), null);
    assert.equal(parser.validateUsageUrl(chatAppUrl), null);
    assert.equal(parser.validateUsageUrl(portCustomUrl), null);
    assert.equal(parser.validateUsageUrl(userPartUrl), null);
    assert.ok(parser.validateUsageUrl(`${canonicalBase}/u/1/usage?pli=1`));
  }

  let onMessageHandler = null;
  let onUpdatedHandler = null;
  const hostPosted = [];
  let portMsgListener = null;
  let storageCleared = false;
  let storageSaved = {};

  const bgSource = fs.readFileSync(BACKGROUND_PATH, 'utf8');
  assert.ok(bgSource.includes('REUSE_TAB_TIMEOUT_MS = 15000'), 'Expected 15000ms reuse tab timeout');
  assert.ok(bgSource.includes('COLD_TAB_TIMEOUT_MS = 17000'), 'Expected 17000ms cold background tab timeout');

  const bgSandbox = {
    URL,
    Date,
    Math,
    Promise,
    Map,
    Set,
    Boolean,
    String,
    Number,
    Array,
    JSON,
    setTimeout: (fn) => {
      fn();
      return 1;
    },
    clearTimeout: () => {},
    chrome: {
      runtime: {
        id: 'nnicicidikekpkldgibphoolhpaaegjg',
        lastError: null,
        getManifest: () => ({ version: '5.1.0' }),
        connectNative: () => ({
          postMessage: (m) => hostPosted.push(m),
          disconnect: () => {},
          onMessage: {
            addListener: (fn) => {
              portMsgListener = fn;
            },
          },
          onDisconnect: { addListener: () => {} },
        }),
        onMessage: {
          addListener: (fn) => {
            onMessageHandler = fn;
          },
        },
        onStartup: { addListener: () => {} },
        onInstalled: { addListener: () => {} },
      },
      storage: {
        local: {
          get: async () => storageSaved,
          set: (obj) => Object.assign(storageSaved, obj),
          clear: () => {
            storageCleared = true;
            storageSaved = {};
          },
          remove: () => {
            storageCleared = true;
            storageSaved = {};
          },
        },
      },
      alarms: {
        get: (_n, cb) => cb(null),
        create: () => {},
        onAlarm: { addListener: () => {} },
      },
      tabs: {
        onUpdated: {
          addListener: (fn) => {
            onUpdatedHandler = fn;
          },
        },
        query: async () => [],
        create: async () => ({ id: 9 }),
        remove: async () => {},
      },
      windows: { getAll: async () => [] },
      scripting: { executeScript: async () => [] },
    },
  };
  vm.runInNewContext(bgSource, bgSandbox);
  await new Promise((r) => setImmediate(r));

  const helloMsg = hostPosted.find((m) => m.type === 'hello');
  assert.ok(helloMsg, 'Expected initial hello frame');
  assert.equal(helloMsg.extVersion, '5.1.0', 'Expected hello to report extVersion from manifest');

  let popupStatusRes = null;
  onMessageHandler({ type: 'popup_status' }, { id: 'nnicicidikekpkldgibphoolhpaaegjg' }, (r) => {
    popupStatusRes = r;
  });
  await new Promise((r) => setImmediate(r));
  const pingMsg = hostPosted.find((m) => m.type === 'ping');
  assert.ok(pingMsg, 'Expected ping frame on popup_status');
  assert.equal(pingMsg.extVersion, '5.1.0', 'Expected ping to report extVersion from manifest');

  portMsgListener({
    type: 'pong',
    pid: 12345,
    schemaVersion: 5,
    boundProfileDir: 'Default',
    boundDisplayName: '工作主号',
    inFlight: false,
    reqId: pingMsg.reqId,
  });
  assert.equal(storageSaved.boundProfileDir, 'Default');
  assert.ok(popupStatusRes !== null);

  for (const badUrl of [
    `${canonicalBase}/u/2/usage`,
    wrongHostUrl,
    plainSchemeUrl,
    portCustomUrl,
    userPartUrl,
    chatAppUrl,
  ]) {
    let reply = null;
    onMessageHandler(
      { type: 'passive_usage', payload: { ready: true, ok: true, items: [] } },
      { id: 'nnicicidikekpkldgibphoolhpaaegjg', tab: { id: 42, url: badUrl } },
      (r) => {
        reply = r;
      },
    );
    assert.equal(reply?.ok, false, `T08 rejects non-canonical passive_tab URL: ${badUrl}`);
  }

  for (const goodUrl of [`${canonicalBase}/usage`, `${canonicalBase}/u/0/usage?pli=1`]) {
    let reply = null;
    onMessageHandler(
      { type: 'passive_usage', payload: { ready: true, ok: true, accountPath: '/u/0/usage', items: [] } },
      { id: 'nnicicidikekpkldgibphoolhpaaegjg', tab: { id: 43, url: goodUrl } },
      (r) => {
        reply = r;
      },
    );
    assert.equal(reply?.ok, true, `T08 accepts canonical passive_tab URL: ${goodUrl}`);
  }

  const bindTag = ['#', 'gum_bind='].join('');
  const beforeClaims = hostPosted.filter((m) => m.type === 'claim_bind').length;
  onUpdatedHandler(1, { url: `${wrongHostUrl}${bindTag}0123456789abcdef0123456789abcdef` }, {});
  onUpdatedHandler(1, { url: `${canonicalBase}/usage${bindTag}short123` }, {});
  onUpdatedHandler(1, { url: `${canonicalBase}/usage${bindTag}zzzzzzzzzzzzzzzz` }, {});
  assert.equal(hostPosted.filter((m) => m.type === 'claim_bind').length, beforeClaims);

  onUpdatedHandler(1, { url: `${canonicalBase}/usage${bindTag}ABCDEF0123456789abcdef0123456789` }, {});
  await new Promise((r) => setImmediate(r));
  const claims = hostPosted.filter((m) => m.type === 'claim_bind');
  assert.equal(claims.length, beforeClaims + 1);
  assert.equal(claims[claims.length - 1].nonce, 'abcdef0123456789abcdef0123456789');

  portMsgListener({ type: 'profile_resolved', profileDir: 'Profile 2' });
  assert.equal(storageSaved.boundProfileDir, 'Profile 2');
  portMsgListener({ type: 'profile_resolved', profileDir: null });
  assert.equal(storageCleared, true);
  console.log('PASS T08: Strict URL validator, extVersion handshake, slim StateEnvelope, passive_tab & #gum_bind capture');
}

console.log('ALL_PARSER_TESTS_PASSED (T01..T17)');
