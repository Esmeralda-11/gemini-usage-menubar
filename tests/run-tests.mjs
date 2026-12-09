#!/usr/bin/env node
/**
 * Real-DOM Fixture & End-to-End Automated Test Suite (T01..T20) for Gemini Usage v4.4.0.
 * Runs the exact unmodified chrome-bridge/parser.js, chrome-bridge/popup.js, chrome-bridge/content.js,
 * and bridge/bridge-host.mjs against realistic HTML DOM trees and v4.4.0 Chrome Profile isolation flows.
 */

import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import { createRequire } from 'node:module';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import vm from 'node:vm';

import { discoverChromeProfiles, safeProfileKey, writeChromeProfilesCache } from '../bridge/bridge-host.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const require = createRequire(import.meta.url);

const PARSER_PATH = path.resolve(__dirname, '..', 'chrome-bridge', 'parser.js');
const POPUP_PATH = path.resolve(__dirname, '..', 'chrome-bridge', 'popup.js');
const CONTENT_PATH = path.resolve(__dirname, '..', 'chrome-bridge', 'content.js');
const MANIFEST_PATH = path.resolve(__dirname, '..', 'chrome-bridge', 'manifest.json');
const HOST_PATH = path.resolve(__dirname, '..', 'bridge', 'bridge-host.mjs');
const parser = require(PARSER_PATH);
const EXTENSION_ID = 'nnicicidikekpkldgibphoolhpaaegjg';

function createSingleProfileChromeFixture(baseDir, profileDir = 'Default', displayName = '主工作配置') {
  const chromeDir = path.join(baseDir, 'MockChrome');
  const profPath = path.join(chromeDir, profileDir);
  fs.mkdirSync(profPath, { recursive: true, mode: 0o700 });
  fs.writeFileSync(
    path.join(chromeDir, 'Local State'),
    JSON.stringify({
      profile: {
        info_cache: {
          [profileDir]: { name: displayName, is_ephemeral: false },
        },
      },
    }),
    { mode: 0o600 }
  );
  fs.writeFileSync(
    path.join(profPath, 'Secure Preferences'),
    JSON.stringify({
      extensions: {
        settings: {
          [EXTENSION_ID]: { state: 1, disable_reasons: [] },
        },
      },
    }),
    { mode: 0o600 }
  );
  return chromeDir;
}

// --- Minimal Spec-Compliant DOM Engine for Real HTML Fixture Testing ---

const NodeConst = {
  ELEMENT_NODE: 1,
  TEXT_NODE: 3,
  DOCUMENT_FRAGMENT_NODE: 11,
  DOCUMENT_POSITION_PRECEDING: 2,
  DOCUMENT_POSITION_FOLLOWING: 4,
};
const NodeFilterConst = { SHOW_ELEMENT: 1, SHOW_TEXT: 4, FILTER_ACCEPT: 1, FILTER_REJECT: 2, FILTER_SKIP: 3 };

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
    while (cur.parentNode) cur = cur.parentNode;
    return cur;
  }
  contains(other) {
    let cur = other;
    while (cur) {
      if (cur === this) return true;
      cur = cur.parentElement;
    }
    return false;
  }
  compareDocumentPosition(other) {
    if (other === this) return 0;
    return other._docOrder < this._docOrder ? NodeConst.DOCUMENT_POSITION_PRECEDING : NodeConst.DOCUMENT_POSITION_FOLLOWING;
  }
}

class MiniText extends MiniNode {
  constructor(val) {
    super(NodeConst.TEXT_NODE);
    this.nodeValue = String(val);
  }
  get textContent() { return this.nodeValue; }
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
      if (k === 'hidden') this.hidden = Boolean(v);
      else if (k === 'inert') this.inert = Boolean(v);
      else if (k === 'open') { if (v) this.attrs.open = ''; this.open = Boolean(v); }
      else if (k === 'style' && typeof v === 'object') this.style = v;
      else if (k === '_rect' && typeof v === 'object') this._rect = v;
      else if (k === '_shadow' && Array.isArray(v)) this.shadowRoot = new MiniShadowRoot(this, v);
      else this.attrs[k.toLowerCase()] = String(v);
    }
    this.className = this.attrs.class || '';
    for (const c of children) this.appendChild(typeof c === 'string' ? new MiniText(c) : c);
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
    if (this.hidden || (this.style && (this.style.display === 'none' || this.style.visibility === 'hidden'))) {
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
  const body = new MiniElement('body', { _rect: docOpts.bodyRect || { width: 1280, height: 800 } }, bodyChildren);
  const documentElement = new MiniElement('html', {}, [body]);
  let seq = 0;
  const numberTree = (n) => {
    n._docOrder = ++seq;
    if (n.shadowRoot) numberTree(n.shadowRoot);
    for (const c of n.childNodes) numberTree(c);
  };
  numberTree(documentElement);

  const defaultView = {
    Node: NodeConst,
    NodeFilter: NodeFilterConst,
    getComputedStyle: (el) => el.style || {},
  };

  return {
    body,
    documentElement,
    defaultView,
    hidden: Boolean(docOpts.hidden),
    visibilityState: docOpts.visibilityState || (docOpts.hidden ? 'hidden' : 'visible'),
    querySelector: (s) => documentElement.querySelector(s),
    querySelectorAll: (s) => documentElement.querySelectorAll(s),
    createTreeWalker(root, whatToShow, filter) {
      const flat = [];
      const visit = (node) => {
        for (const child of node.childNodes) {
          const isEl = child.nodeType === 1;
          const isTxt = child.nodeType === 3;
          if ((isEl && (whatToShow & 1)) || (isTxt && (whatToShow & 4))) {
            const verdict = filter.acceptNode(child);
            if (verdict === NodeFilterConst.FILTER_REJECT) continue;
            if (verdict === NodeFilterConst.FILTER_ACCEPT) flat.push(child);
          }
          if (isEl) visit(child);
        }
      };
      visit(root);
      let idx = -1;
      return {
        nextNode() {
          idx++;
          return idx < flat.length ? flat[idx] : null;
        },
      };
    },
  };
}

function sendSocketCmd(socketPath, payload) {
  return new Promise((resolve, reject) => {
    const client = net.createConnection(socketPath, () => {
      client.write(JSON.stringify(payload) + '\n');
    });
    let buf = '';
    client.setEncoding('utf8');
    client.on('data', (chunk) => { buf += chunk; });
    client.on('end', () => {
      try { resolve(JSON.parse(buf.trim())); } catch (e) { reject(e); }
    });
    client.on('error', reject);
  });
}

const el = (tag, attrs, children) => new MiniElement(tag, attrs, children);
const NOW = new Date(2026, 11, 7, 12, 15, 0, 0).getTime(); // Mon Dec 7 2026 12:15 local
const LOC = { href: 'https://gemini.google.com/u/0/usage', pathname: '/u/0/usage' };

// T01: Standard 2-card Angular DOM without <main>, with <bard-sidenav> & <mat-icon>info</mat-icon>
{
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
  assert.equal(res.items[0].windowKind, 'current', 'T01 row 0 current');
  assert.equal(res.items[0].label, '当前用量', 'T01 row 0 label');
  assert.equal(res.items[0].percent, 3, 'T01 row 0 percent');
  assert.equal(res.items[1].windowKind, 'weekly', 'T01 row 1 weekly');
  assert.equal(res.items[1].label, '每周用量', 'T01 row 1 label');
  assert.equal(res.items[1].percent, 18, 'T01 row 1 percent');
  assert.equal(res.summaryLines.length, 0, 'T01 summaryLines empty when items succeed');
  console.log('PASS T01: 2-card Angular DOM without <main> + mat-icon stripped');
}

// T02: Exact reproduction of production bug! Single bar + footnote mentioning "每周"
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
  assert.equal(res.items.length, 1, 'T02 exactly 1 item');
  assert.equal(res.items[0].windowKind, 'current', 'T02 MUST NOT misclassify as weekly');
  assert.equal(res.items[0].label, '当前用量');
  assert.equal(res.items[0].percent, 3);
  console.log('PASS T02: Single bar + "每周" footnote -> stays 当前用量 (never weekly)');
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
  assert.equal(res.items.length, 2, 'T03 ignores spinner, hidden, and nested bar');
  assert.equal(res.items[0].windowKind, 'current');
  assert.equal(res.items[0].percent, 5);
  assert.equal(res.items[1].windowKind, 'weekly');
  assert.equal(res.items[1].percent, 40);
  console.log('PASS T03: Ignores mat-spinner, hidden bar, and nested progressbar');
}

// T04: Sidebar poisoning ("发起新对话", "每周周报机密", "出了点问题怎么修", email)
{
  const doc = makeDoc([
    el('nav', {}, [
      el('div', {}, ['发起新对话', '每周周报机密数据', 'Gemini 出了点问题怎么修', 'secret@company.com']),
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
  assert.equal(res.ok, true, 'T04 must NOT false-trigger upstream_error from sidebar');
  assert.equal(res.items[0].windowKind, 'current', 'T04 must NOT be poisoned by sidebar 每周');
  const serialized = JSON.stringify(res);
  assert.ok(!serialized.includes('发起新对话'), 'T04 zero sidebar leak');
  assert.ok(!serialized.includes('每周周报'), 'T04 zero chat title leak');
  assert.ok(!serialized.includes('secret@company.com'), 'T04 zero email leak');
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
          el('h3', {}, ['Weekly usage']),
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

  const relComma = parser.parseResetAtMs('Resets in 1 hr, 30 mins', NOW);
  assert.equal(relComma, NOW + 90 * 60_000, 'T05 English comma relative');
  const invalidTime = parser.parseResetAtMs('重置时间：25:99', NOW);
  assert.equal(invalidTime, null, 'T05 invalid HH:mm returns null');
  const recentPast = parser.parseResetAtMs('重置时间：12:10', NOW);
  assert.ok(recentPast < NOW, 'T05 recent <=15m past time stays expired instead of +24h');
  const midnightZh = parser.parseResetAtMs('晚上 12:30', NOW);
  assert.equal(new Date(midnightZh).getHours(), 0, 'T05 晚上 12:30 is 00:30');
  console.log('PASS T05: English bilingual + time boundary edge cases');
}

// T06: Adversarial duplicate/conflicting items normalization
{
  const twoWeeklyConflict = parser.normalizeUsageItems([
    { windowKind: 'weekly', percent: 3, valueKind: 'used', resetText: '重置时间：15:42', resetAtMs: NOW + 3 * 3600_000 },
    { windowKind: 'weekly', percent: 25, valueKind: 'used', resetText: '周四 06:00 重置', resetAtMs: NOW + 3 * 86400_000 },
  ], NOW);
  assert.equal(twoWeeklyConflict.length, 2);
  assert.equal(twoWeeklyConflict[0].windowKind, 'current');
  assert.equal(twoWeeklyConflict[1].windowKind, 'weekly');

  const twoIdenticalWeekly = parser.normalizeUsageItems([
    { windowKind: 'weekly', percent: 3, valueKind: 'used', resetText: '重置时间：15:42', resetAtMs: NOW + 3 * 3600_000 },
    { windowKind: 'weekly', percent: 3, valueKind: 'used', resetText: '重置时间：15:42', resetAtMs: NOW + 3 * 3600_000 },
  ], NOW);
  assert.equal(twoIdenticalWeekly.length, 1, 'T06B collapses exact duplicate to 1');
  assert.equal(twoIdenticalWeekly[0].windowKind, 'current', 'T06B short-cycle repairs to current');
  console.log('PASS T06: Adversarial dual-weekly conflict & exact duplicate normalization');
}

// T07: Explicit single "每周用量" card in final 3 hours keeps weekly
{
  const explicitWeekly = parser.normalizeUsageItems([
    { windowKind: 'weekly', _headingExplicit: true, percent: 85, valueKind: 'used', resetText: '重置时间：15:42', resetAtMs: NOW + 3 * 3600_000 },
  ], NOW);
  assert.equal(explicitWeekly.length, 1);
  assert.equal(explicitWeekly[0].windowKind, 'weekly', 'T07 explicit weekly heading preserved');
  console.log('PASS T07: Explicit single weekly card in last 3h preserved');
}

// T08: Security URL validation + cross-account passive_tab isolation in bridge-host.mjs
{
  assert.equal(parser.validateUsageUrl('https://gemini.google.com.evil.com/usage'), null);
  assert.equal(parser.validateUsageUrl('javascript:alert(1)'), null);
  assert.equal(parser.validateUsageUrl('https://gemini.google.com/app'), null);
  assert.ok(parser.validateUsageUrl('https://gemini.google.com/u/1/usage?pli=1'));

  const tmpHome = fs.mkdtempSync(path.join(os.tmpdir(), 'gemini-v44-t08-'));
  const mockChrome = createSingleProfileChromeFixture(tmpHome, 'Default', '默认配置');
  const host = spawn(process.execPath, [HOST_PATH], {
    env: { ...process.env, HOME: tmpHome, GEMINI_USAGE_CHROME_DIR: mockChrome },
    stdio: ['pipe', 'pipe', 'pipe'],
  });
  const sendNative = (obj) => {
    const body = Buffer.from(JSON.stringify(obj), 'utf8');
    const hdr = Buffer.alloc(4);
    hdr.writeUInt32LE(body.length, 0);
    host.stdin.write(Buffer.concat([hdr, body]));
  };
  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
  try {
    sendNative({ type: 'hello' });
    await sleep(250);
    sendNative({
      type: 'usage_result',
      ok: true,
      source: 'passive_tab',
      accountPath: '/u/2/usage',
      items: [{ windowKind: 'current', percent: 50, valueKind: 'used', resetText: '重置时间：15:42' }],
    });
    await sleep(200);
    const legacySnapExists = fs.existsSync(path.join(tmpHome, '.gemini-usage', 'snapshot.json'));
    const profileSnapExists = fs.existsSync(path.join(tmpHome, '.gemini-usage', 'snapshots', 'Default.json'));
    assert.equal(legacySnapExists, false, 'T08 unrelated /u/2/ passive_tab must not write legacy snapshot');
    assert.equal(profileSnapExists, false, 'T08 unrelated /u/2/ passive_tab must be ignored by Default profile snapshot');
  } finally {
    host.kill('SIGTERM');
    await sleep(150);
    fs.rmSync(tmpHome, { recursive: true, force: true });
  }
  console.log('PASS T08: Strict URL validator & cross-account passive_tab guard');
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
  assert.equal(res.items.length, 2, 'T09 extracts both items cleanly');
  assert.equal(res.items[0].windowKind, 'current', 'T09 pre-bar weekly subtitle must not hijack 当前用量');
  assert.equal(res.items[0].percent, 0);
  assert.equal(res.items[1].windowKind, 'weekly');
  assert.equal(res.items[1].percent, 2);
  const dt = new Date(res.items[1].resetAtMs);
  assert.equal(dt.getMonth(), 11, 'T09 parses month 12');
  assert.equal(dt.getDate(), 9, 'T09 parses day 9');
  assert.equal(dt.getHours(), 2, 'T09 parses single-digit hour 2');
  assert.equal(dt.getMinutes(), 42, 'T09 parses minute 42');
  console.log('PASS T09: Pre-bar weekly subtitle immunity + compact "12月9日2:42" date');
}

// T10: Unactivated Background Zero-Size Tab Regression (2026-12-07 15:56 live outage reproduction)
//   - document.hidden === true, visibilityState === 'hidden', bodyRect = 1280x800
//   - valid progressbars have 0x0 getBoundingClientRect() AND paused fade-in style opacity: "0"
//   - closed <dialog>, [role="dialog"], [inert], [hidden], and display:none bars must STILL be rejected!
{
  const zeroRect = { width: 0, height: 0, top: 0, left: 0, right: 0, bottom: 0 };
  const doc = makeDoc(
    [
      el('div', { role: 'dialog', 'aria-modal': 'true' }, [
        el('div', {}, ['每周用量']),
        el('div', { role: 'progressbar', 'aria-valuenow': '99', _rect: { width: 300, height: 8 } }, []),
      ]),
      el('dialog', {}, [
        el('div', { role: 'progressbar', 'aria-valuenow': '88' }, []),
      ]),
      el('div', { inert: true }, [
        el('div', { role: 'progressbar', 'aria-valuenow': '77' }, []),
      ]),
      el('div', { style: { opacity: '0' }, _rect: zeroRect }, [
        el('div', {}, ['用量限额', 'ULTRA']),
        el('div', { _rect: zeroRect }, [
          el('h3', {}, ['当前用量']),
          el('mat-progress-bar', { role: 'progressbar', 'aria-valuenow': '4', _rect: zeroRect, style: { opacity: '0' } }, []),
          el('span', {}, ['已用 4%']),
          el('span', {}, ['重置时间：16:30']),
        ]),
        el('div', { _rect: zeroRect }, [
          el('h3', {}, ['每周用量']),
          el('mat-progress-bar', { role: 'progressbar', 'aria-valuenow': '21', _rect: zeroRect, style: { opacity: '0' } }, []),
          el('span', {}, ['已用 21%']),
          el('span', {}, ['周四 06:00 重置']),
        ]),
      ]),
    ],
    { hidden: true, visibilityState: 'hidden', bodyRect: { width: 1280, height: 800 } }
  );

  const res = parser.extractUsageFromDOM(doc, LOC, NOW);
  assert.equal(res.ready, true, 'T10 background zero-size tab must be ready');
  assert.equal(res.ok, true, 'T10 background zero-size tab must succeed');
  assert.equal(res.planTier, 'ULTRA', 'T10 planTier extracted');
  assert.equal(res.items.length, 2, 'T10 extracts both cards while rejecting dialog/closed-dialog/inert');
  assert.equal(res.items[0].windowKind, 'current');
  assert.equal(res.items[0].percent, 4);
  assert.equal(res.items[1].windowKind, 'weekly');
  assert.equal(res.items[1].percent, 21);
  console.log('PASS T10: Unactivated 0x0 background tab + paused opacity:0 animation succeeds without modal leak');
}

// T11: Spinner Loading Guard (no premature bare-header snapshot) + Open ShadowRoot + No-Space "已用3%"
{
  // Part A: Indeterminate spinner active while header "用量限额" already mounted -> must wait (ready: false)
  const loadingDoc = makeDoc([
    el('div', {}, [
      el('h1', {}, ['用量限额']),
      el('span', {}, ['ULTRA']),
      el('mat-progress-bar', { role: 'progressbar', class: 'mdc-linear-progress--indeterminate' }, []),
    ]),
  ]);
  const loadingRes = parser.extractUsageFromDOM(loadingDoc, LOC, NOW);
  assert.equal(loadingRes.ready, false, 'T11A must stay not-ready while spinner is loading');
  assert.equal(loadingRes.reason, 'loading_spinner', 'T11A exposes loading_spinner diagnostic');

  // Part B: Redirected to /app chat shell -> must return ready: false with wrong_path diagnostic
  const wrongPathRes = parser.extractUsageFromDOM(
    makeDoc([el('div', {}, ['你好，今天想聊些什么？'])]),
    { href: 'https://gemini.google.com/u/0/app', pathname: '/u/0/app' },
    NOW
  );
  assert.equal(wrongPathRes.ready, false, 'T11B non-usage path must not return ready');
  assert.equal(wrongPathRes.reason, 'wrong_path', 'T11B identifies wrong_path');

  // Part C: Open shadowRoot <md-linear-progress> + no-space Chinese "已用3%" & aria-valuetext="剩余82%"
  const shadowDoc = makeDoc([
    el('div', {}, [
      el('div', {}, [
        el('h3', {}, ['当前用量']),
        el('md-linear-progress', {
          _shadow: [el('div', { role: 'progressbar' }, [])],
        }, []),
        el('span', {}, ['已用3%']),
        el('span', {}, ['3 小时 15 分后重置']),
      ]),
      el('div', {}, [
        el('h3', {}, ['每周用量']),
        el('md-linear-progress', {
          _shadow: [el('div', { role: 'progressbar', 'aria-valuetext': '剩余82%' }, [])],
        }, []),
        el('span', {}, ['重置时间：12月10日 06:00']),
      ]),
    ]),
  ]);
  const shadowRes = parser.extractUsageFromDOM(shadowDoc, LOC, NOW);
  assert.equal(shadowRes.ok, true, 'T11C shadowRoot + no-space percentage succeeds');
  assert.equal(shadowRes.items.length, 2);
  assert.equal(shadowRes.items[0].windowKind, 'current');
  assert.equal(shadowRes.items[0].percent, 3, 'T11C parses no-space 已用3%');
  assert.equal(shadowRes.items[0].valueKind, 'used');
  assert.equal(shadowRes.items[1].windowKind, 'weekly');
  assert.equal(shadowRes.items[1].percent, 82, 'T11C parses aria-valuetext 剩余82%');
  assert.equal(shadowRes.items[1].valueKind, 'remaining');
  console.log('PASS T11: Spinner premature-ready guard + wrong_path diagnostic + ShadowRoot & no-space "已用3%"');
}

// T12: End-to-End bridge-host.mjs config sync (autoRefreshMinutes default 10 + 0/15 preservation),
//      dead-host sweep, parse_timeout 60s cooldown vs upstream_error 180s backoff
{
  const tmpBase = fs.existsSync('/tmp') ? '/tmp' : os.tmpdir();
  const tmpHome = fs.mkdtempSync(path.join(tmpBase, 'gdd-t12-'));
  const mockChrome = createSingleProfileChromeFixture(tmpHome, 'Default', '主工作配置');
  const stateDir = path.join(tmpHome, '.gemini-usage');
  const hostsDir = path.join(stateDir, 'hosts');
  fs.mkdirSync(hostsDir, { recursive: true, mode: 0o700 });

  // Seed legacy schemaVersion: 2 config missing autoRefreshMinutes + dead orphan host-999999.json & bridge-999999.sock
  const configPath = path.join(stateDir, 'config.json');
  fs.writeFileSync(
    configPath,
    JSON.stringify({
      schemaVersion: 2,
      targetURL: 'https://gemini.google.com/u/1/usage?pli=1',
      metricMode: 'used',
      menuBarStyle: 'sparkle_only',
      cooldownSec: 60,
      legacyFlag: true,
    }),
    { mode: 0o600 }
  );
  const deadHostJson = path.join(hostsDir, 'host-999999.json');
  const deadSock = path.join(stateDir, 'bridge-999999.sock');
  fs.writeFileSync(deadHostJson, JSON.stringify({ pid: 999999, updatedAtMs: 1000, socketPath: deadSock }));
  fs.writeFileSync(deadSock, '');

  const host = spawn(process.execPath, [HOST_PATH], {
    env: { ...process.env, HOME: tmpHome, GEMINI_USAGE_CHROME_DIR: mockChrome },
    stdio: ['pipe', 'pipe', 'pipe'],
  });

  const nativeOutMessages = [];
  let stdoutBuf = Buffer.alloc(0);
  host.stdout.on('data', (chunk) => {
    stdoutBuf = Buffer.concat([stdoutBuf, chunk]);
    while (stdoutBuf.length >= 4) {
      const len = stdoutBuf.readUInt32LE(0);
      if (stdoutBuf.length < 4 + len) break;
      const msg = JSON.parse(stdoutBuf.subarray(4, 4 + len).toString('utf8'));
      stdoutBuf = stdoutBuf.subarray(4 + len);
      nativeOutMessages.push(msg);
    }
  });

  const sendNative = (obj) => {
    const body = Buffer.from(JSON.stringify(obj), 'utf8');
    const hdr = Buffer.alloc(4);
    hdr.writeUInt32LE(body.length, 0);
    host.stdin.write(Buffer.concat([hdr, body]));
  };
  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

  try {
    sendNative({ type: 'hello' });
    await sleep(250);

    // 1. Verify config.json on disk upgraded to schemaVersion: 5, targetURL dropped, autoRefreshMinutes: 10 backfilled & 0600 mode
    const syncedCfg = JSON.parse(fs.readFileSync(configPath, 'utf8'));
    assert.equal(syncedCfg.schemaVersion, 5, 'T12 config.json schemaVersion synced to 5 on disk');
    assert.equal(syncedCfg.activeProfileDir, 'Default', 'T12 activeProfileDir defaulted to Default');
    assert.equal(syncedCfg.autoRefreshMinutes, 10, 'T12 missing autoRefreshMinutes auto-upgraded to 10');
    assert.equal(syncedCfg.metricMode, 'used', 'T12 existing metricMode preserved');
    assert.equal(syncedCfg.menuBarStyle, 'sparkle_only', 'T12 existing menuBarStyle preserved');
    assert.equal('targetURL' in syncedCfg, false, 'T12 targetURL dropped in schemaVersion 5');
    assert.equal('legacyFlag' in syncedCfg, false, 'T12 legacy config keys cleaned');
    assert.equal(fs.statSync(configPath).mode & 0o777, 0o600, 'T12 config.json mode strictly 0600');

    // 1b. Verify valid autoRefreshMinutes = 0 (manual-only) & 15 are preserved, while out-of-range falls back to 10
    fs.writeFileSync(configPath, JSON.stringify({ ...syncedCfg, autoRefreshMinutes: 0 }), { mode: 0o600 });
    sendNative({ type: 'ping' });
    await sleep(80);
    const pongZero = nativeOutMessages[nativeOutMessages.length - 1];
    assert.equal(pongZero.config.autoRefreshMinutes, 0, 'T12 preserves valid autoRefreshMinutes: 0');
    assert.equal(JSON.parse(fs.readFileSync(configPath, 'utf8')).autoRefreshMinutes, 0, 'T12 disk keeps 0');

    fs.writeFileSync(configPath, JSON.stringify({ ...syncedCfg, autoRefreshMinutes: 15 }), { mode: 0o600 });
    sendNative({ type: 'ping' });
    await sleep(80);
    const pong15 = nativeOutMessages[nativeOutMessages.length - 1];
    assert.equal(pong15.config.autoRefreshMinutes, 15, 'T12 preserves valid autoRefreshMinutes: 15');
    assert.equal(JSON.parse(fs.readFileSync(configPath, 'utf8')).autoRefreshMinutes, 15, 'T12 disk keeps 15');

    fs.writeFileSync(configPath, JSON.stringify({ ...syncedCfg, autoRefreshMinutes: 2000 }), { mode: 0o600 });
    sendNative({ type: 'ping' });
    await sleep(80);
    const pongFallback = nativeOutMessages[nativeOutMessages.length - 1];
    assert.equal(pongFallback.config.autoRefreshMinutes, 10, 'T12 invalid >1440 falls back to 10');
    assert.equal(JSON.parse(fs.readFileSync(configPath, 'utf8')).autoRefreshMinutes, 10, 'T12 disk repaired to 10');
    assert.equal(fs.statSync(configPath).mode & 0o777, 0o600, 'T12 repaired config.json mode strictly 0600');

    // 2. Verify dead host json + orphan socket swept & per-host host-<pid>.json written (no dead active-host.json)
    assert.equal(fs.existsSync(deadHostJson), false, 'T12 dead host-999999.json pruned');
    assert.equal(fs.existsSync(deadSock), false, 'T12 orphan bridge-999999.sock pruned');
    assert.equal(fs.existsSync(path.join(stateDir, 'active-host.json')), false, 'T12 dead active-host.json not written');
    const hostMetaInfo = JSON.parse(fs.readFileSync(path.join(hostsDir, `host-${host.pid}.json`), 'utf8'));
    assert.equal(hostMetaInfo.pid, host.pid, 'T12 host-<pid>.json tracks active host PID');
    assert.equal(hostMetaInfo.profileDir, 'Default', 'T12 host-<pid>.json tracks bound profileDir');
    assert.equal(hostMetaInfo.schemaVersion, 5, 'T12 host-<pid>.json schemaVersion is 5');

    const sockPath = path.join(stateDir, `bridge-${host.pid}.sock`);
    const socketBound = fs.existsSync(sockPath);

    if (socketBound) {
      assert.equal(fs.statSync(sockPath).mode & 0o777, 0o600, 'T12 socket mode strictly 0600');
      const refreshPromise = sendSocketCmd(sockPath, { cmd: 'refresh' });
      await sleep(100);
      assert.ok(nativeOutMessages.some((m) => m.type === 'fetch_usage'), 'T12 host dispatched fetch_usage');

      sendNative({
        type: 'usage_result',
        ok: true,
        source: 'silent_tab',
        accountPath: '/u/0/usage',
        planTier: 'ULTRA',
        items: [
          { windowKind: 'current', percent: 4, valueKind: 'used', resetText: '重置时间：16:30' },
          { windowKind: 'weekly', percent: 21, valueKind: 'used', resetText: '周四 06:00 重置' },
        ],
      });

      const refreshReply = await refreshPromise;
      assert.equal(refreshReply.status, 'ok', 'T12 socket refresh ok');
      assert.equal(refreshReply.snapshot.accountPath, '/u/0/usage', 'T12 records redirected /u/0/usage');
      assert.equal(refreshReply.snapshot.items.length, 2);

      const cooldownReply = await sendSocketCmd(sockPath, { cmd: 'refresh' });
      assert.equal(cooldownReply.status, 'cooldown', 'T12 60s hard cooldown enforced on socket');
      assert.ok(cooldownReply.retryAfterSec >= 55 && cooldownReply.retryAfterSec <= 60);
    } else {
      const bootLog = fs.readFileSync(path.join(stateDir, 'host-boot.log'), 'utf8');
      assert.match(bootLog, /EPERM/, 'T12 socket skipped only due to seatbelt EPERM');

      sendNative({ type: 'request_refresh' });
      await sleep(100);
      const fetchCountAfterFirst = nativeOutMessages.filter((m) => m.type === 'fetch_usage').length;
      assert.equal(fetchCountAfterFirst, 1, 'T12 host dispatched fetch_usage on request_refresh');

      sendNative({
        type: 'usage_result',
        ok: true,
        source: 'silent_tab',
        accountPath: '/u/0/usage',
        planTier: 'ULTRA',
        items: [
          { windowKind: 'current', percent: 4, valueKind: 'used', resetText: '重置时间：16:30' },
          { windowKind: 'weekly', percent: 21, valueKind: 'used', resetText: '周四 06:00 重置' },
        ],
      });
      await sleep(100);

      sendNative({ type: 'request_refresh' });
      await sleep(100);
      const fetchCountAfterSecond = nativeOutMessages.filter((m) => m.type === 'fetch_usage').length;
      assert.equal(fetchCountAfterSecond, 1, 'T12 60s hard cooldown blocked duplicate fetch_usage');
    }

    // 3. Simulate parse_timeout -> MUST use regular 60s cooldown (backoffUntilMs === 0, NOT 180s lock!)
    const snapPath = path.join(stateDir, 'snapshots', 'Default.json');
    sendNative({
      type: 'usage_result',
      ok: false,
      source: 'silent_tab',
      errorCode: 'parse_timeout',
      errorText: '未检测到额度数字',
      diag: {
        path: LOC.pathname,
        rawBars: 0,
        validBars: 0,
        textLines: 2,
        pctLines: 0,
        hasCurHeading: false,
        hasWkHeading: false,
        hasSpinner: false,
        extraTextField: 'MUST_BE_STRIPPED_BY_HOST',
      },
    });
    await sleep(140);
    const snapRawAfterTimeout = fs.readFileSync(snapPath, 'utf8');
    const snapAfterParseTimeout = JSON.parse(snapRawAfterTimeout);
    assert.equal(snapAfterParseTimeout.status, 'stale_error', 'T12 parse_timeout keeps stale_error');
    assert.equal(snapAfterParseTimeout.items.length, 2, 'T12 parse_timeout retains previous items');
    assert.equal(snapAfterParseTimeout.backoffUntilMs, 0, 'T12 parse_timeout sets zero 180s backoff');
    assert.equal('diag' in snapAfterParseTimeout, false, 'T12/T15 diag NEVER written to snapshot');
    assert.ok(!snapRawAfterTimeout.includes('rawBars'), 'T12/T15 snapshot excludes diag fields');
    const bootLogAfterTimeout = fs.readFileSync(path.join(stateDir, 'host-boot.log'), 'utf8');
    assert.ok(bootLogAfterTimeout.includes('v4.4.0 '), 'T12/T15 host-boot.log identifies v4.4.0');
    assert.equal(bootLogAfterTimeout.split('\n').filter((l) => l.includes('usage_diag')).length, 1, 'T12/T15 single-line usage_diag logged');
    assert.ok(!bootLogAfterTimeout.includes('MUST_BE_STRIPPED_BY_HOST'), 'T12/T15 host strips non-schema diag fields');
    const parseCooldownDelta = snapAfterParseTimeout.cooldownUntilMs - snapAfterParseTimeout.lastAttemptAtMs;
    assert.ok(
      parseCooldownDelta >= 58_000 && parseCooldownDelta <= 61_000,
      `T12 parse_timeout uses 60s regular cooldown (got ${parseCooldownDelta}ms)`
    );
    if (socketBound) {
      const afterParseReply = await sendSocketCmd(sockPath, { cmd: 'refresh' });
      assert.equal(afterParseReply.status, 'cooldown', 'T12 parse_timeout socket status is cooldown, not backoff');
      assert.ok(afterParseReply.retryAfterSec <= 60, 'T12 parse_timeout retryAfterSec <= 60s');
    }

    // 4. Simulate upstream_error -> MUST trigger 180s backoff while preserving previous items as stale_error
    sendNative({
      type: 'usage_result',
      ok: false,
      source: 'silent_tab',
      errorCode: 'upstream_error',
      errorText: '页面暂时返回「出了点问题」',
    });
    await sleep(120);
    assert.equal(fs.statSync(snapPath).mode & 0o777, 0o600, 'T12 snapshots/Default.json mode strictly 0600');
    const snapAfterErr = JSON.parse(fs.readFileSync(snapPath, 'utf8'));
    assert.equal(snapAfterErr.status, 'stale_error', 'T12 preserves stale_error on upstream failure');
    assert.equal(snapAfterErr.accountPath, '/u/0/usage', 'T12 retains redirected /u/0/usage');
    assert.equal(snapAfterErr.items.length, 2, 'T12 preserves previous valid items');
    assert.equal(snapAfterErr.summaryLines.length, 0, 'T12 summaryLines strictly empty when items exist');
    assert.ok(snapAfterErr.backoffUntilMs - snapAfterErr.lastAttemptAtMs >= 179_000, 'T12 180s backoff set for upstream_error');
    if (socketBound) {
      const afterUpstreamReply = await sendSocketCmd(sockPath, { cmd: 'refresh' });
      assert.equal(afterUpstreamReply.status, 'backoff', 'T12 upstream_error socket status is backoff');
      assert.ok(afterUpstreamReply.retryAfterSec >= 175, 'T12 upstream_error retryAfterSec ~180s');
    }
  } finally {
    host.kill('SIGTERM');
    await sleep(150);
    fs.rmSync(tmpHome, { recursive: true, force: true });
  }
  console.log('PASS T12: E2E autoRefreshMinutes (10/0/15), orphan sweep, parse_timeout 60s cooldown & upstream_error 180s backoff');
}

// T13: Real Angular Material <mat-sidenav-container>/<bard-sidenav-container> & <mat-drawer-container> Regression
//      + Popup v4.2 Silent Error Restraint Verification
{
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
    assert.equal(parser.isExcludedElement(el(layoutTag, {}, [])), false, `T13 layout wrapper <${layoutTag}> must NOT be excluded`);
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
    assert.equal(parser.isExcludedElement(el(panelTag, {}, [])), true, `T13 sidebar panel <${panelTag}> MUST be excluded`);
  }

  // Part A: Real Gemini Angular Material <bard-sidenav-container> + <mat-sidenav-container> + <bard-sidenav> + <mat-sidenav-content>
  const matSidenavDoc = makeDoc([
    el('bard-sidenav-container', {}, [
      el('mat-sidenav-container', {}, [
        el('bard-sidenav', {}, [
          el('mat-sidenav', {}, [
            el('chat-history', {}, [
              el('conversation-list', {}, [
                el('div', {}, ['私密侧栏标题：2026 核心财务预测', '每周用量复盘草稿', '出了点问题排障笔记', 'owner@secret.org']),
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
  assert.equal(resSidenav.ready, true, 'T13A mat-sidenav-container ready');
  assert.equal(resSidenav.ok, true, 'T13A mat-sidenav-container ok');
  assert.equal(resSidenav.planTier, 'ULTRA', 'T13A planTier ULTRA');
  assert.equal(resSidenav.items.length, 2, 'T13A extracts both quota cards inside mat-sidenav-content');
  assert.equal(resSidenav.items[0].windowKind, 'current');
  assert.equal(resSidenav.items[0].percent, 8);
  assert.equal(resSidenav.items[1].windowKind, 'weekly');
  assert.equal(resSidenav.items[1].percent, 31);
  assert.equal(resSidenav.summaryLines.length, 0, 'T13A summaryLines empty');
  const rawJsonA = JSON.stringify(resSidenav);
  assert.ok(!rawJsonA.includes('私密侧栏标题'), 'T13A zero bard-sidenav chat title leak');
  assert.ok(!rawJsonA.includes('财务预测'), 'T13A zero sidebar content leak');
  assert.ok(!rawJsonA.includes('owner@secret.org'), 'T13A zero sidebar email leak');

  // Part B: <mat-drawer-container><mat-drawer>...</mat-drawer><mat-drawer-content>...</mat-drawer-content></mat-drawer-container>
  //         wrapped with *-wrapper / *-shell / *-layout / *-viewport / *-main / *-body layout containers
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
  assert.equal(resDrawer.ready, true, 'T13B mat-drawer-container ready');
  assert.equal(resDrawer.ok, true, 'T13B mat-drawer-container ok');
  assert.equal(resDrawer.planTier, 'PRO', 'T13B planTier PRO');
  assert.equal(resDrawer.items.length, 2, 'T13B extracts both quota cards inside mat-drawer-content & layout wrappers');
  assert.equal(resDrawer.items[0].windowKind, 'current');
  assert.equal(resDrawer.items[0].percent, 86);
  assert.equal(resDrawer.items[0].valueKind, 'remaining');
  assert.equal(resDrawer.items[1].windowKind, 'weekly');
  assert.equal(resDrawer.items[1].percent, 62);
  assert.equal(resDrawer.items[1].valueKind, 'remaining');
  assert.equal(resDrawer.summaryLines.length, 0, 'T13B summaryLines empty');
  const rawJsonB = JSON.stringify(resDrawer);
  assert.ok(!rawJsonB.includes('私密抽屉对话'), 'T13B zero mat-drawer title leak');
  assert.ok(!rawJsonB.includes('并购条款'), 'T13B zero drawer text leak');

  // Part C: Popup v4.4 "Silent Restraint" Error Display + Chrome Profile Selector Verification
  const makeUiNode = () => ({
    textContent: '',
    value: '',
    title: '',
    hidden: false,
    disabled: false,
    selected: false,
    style: {},
    children: [],
    listeners: {},
    classList: {
      _set: new Set(),
      add(...cls) { cls.forEach((c) => this._set.add(c)); },
      remove(...cls) { cls.forEach((c) => this._set.delete(c)); },
    },
    append(...nodes) { this.children.push(...nodes); },
    appendChild(node) { this.children.push(node); return node; },
    addEventListener(ev, fn) { this.listeners[ev] = fn; },
  });
  const uiMap = new Map();
  for (const id of [
    'dot', 'pillText', 'tierBadge', 'profileRow', 'profileStaticName', 'profileSelect',
    'quotaList', 'emptyMsg', 'callout', 'accountMeta', 'timeMeta', 'recheckBtn', 'syncBtn',
  ]) {
    uiMap.set(id, makeUiNode());
  }
  let statusCallback = null;
  let lastSentPopupMsg = null;
  const popupSandbox = {
    document: {
      getElementById: (id) => uiMap.get(id),
      createElement: () => makeUiNode(),
    },
    chrome: {
      runtime: {
        lastError: null,
        sendMessage: (msg, cb) => { lastSentPopupMsg = msg; statusCallback = cb; },
      },
    },
    Date,
    Math,
    Number,
    String,
    Array,
    Boolean,
    Set,
    setInterval: () => 1,
    clearInterval: () => {},
  };
  vm.runInNewContext(fs.readFileSync(POPUP_PATH, 'utf8'), popupSandbox);
  assert.equal(typeof statusCallback, 'function', 'T13C popup initial status query registered');

  const sampleItems = [
    { windowKind: 'current', label: '当前用量', percent: 8, valueKind: 'used', resetText: '重置时间：17:20' },
    { windowKind: 'weekly', label: '每周用量', percent: 31, valueKind: 'used', resetText: '周一 06:00 重置' },
  ];
  const sampleProfiles = [
    { dir: 'Default', displayName: '工作主号', extensionInstalled: true },
    { dir: 'Profile 2', displayName: '个人副号', extensionInstalled: true },
  ];

  for (const transientCode of [
    'parse_timeout',
    'spa_loading_timeout',
    'timeout',
    'upstream_error',
    'rate_limited',
    'network_error',
    'extension_error',
    'tab_closed',
  ]) {
    statusCallback({
      connected: true,
      fetchInProgress: false,
      boundProfileDir: 'Profile 2',
      availableProfiles: sampleProfiles,
      config: { metricMode: 'remaining', autoRefreshMinutes: 10 },
      snapshot: {
        status: 'stale_error',
        updatedAtMs: Date.now() - 120_000,
        cooldownUntilMs: 0,
        backoffUntilMs: 0,
        accountPath: '/u/0/usage',
        planTier: 'ULTRA',
        items: sampleItems,
        errorCode: transientCode,
        errorText: '临时波动',
      },
    });
    assert.equal(uiMap.get('callout').hidden, true, `T13C transient ${transientCode} MUST stay silent when items exist`);
    assert.equal(uiMap.get('timeMeta').textContent, '2 分钟前 · 本次未更新', `T13C ${transientCode} displays honest stale timestamp`);
    assert.ok(uiMap.get('timeMeta').title.includes('临时波动'), `T13C ${transientCode} exposes hover detail on timeMeta`);
    assert.equal(uiMap.get('profileRow').hidden, false, 'T13C profile selector visible when 2+ profiles exist');
    assert.equal(uiMap.get('profileSelect').hidden, false, 'T13C dropdown active for 2+ profiles');
    assert.equal(uiMap.get('accountMeta').textContent, '配置：个人副号', 'T13C displays Chrome Profile name instead of /u/n');
    assert.ok(!uiMap.get('accountMeta').title.includes('/u/'), 'T13C zero /u/n URL path display');
  }

  uiMap.get('profileSelect').value = 'Default';
  uiMap.get('profileSelect').listeners.change();
  assert.equal(lastSentPopupMsg?.type, 'popup_set_profile', 'T13C dropdown change dispatches popup_set_profile');
  assert.equal(lastSentPopupMsg?.profileDir, 'Default', 'T13C dropdown passes selected profileDir');

  for (const actionableCode of ['auth_required', 'no_browser_window', 'redirected_away', 'script_inject_failed']) {
    statusCallback({
      connected: true,
      fetchInProgress: false,
      config: { metricMode: 'remaining', autoRefreshMinutes: 10 },
      snapshot: {
        status: 'stale_error',
        updatedAtMs: Date.now() - 120_000,
        cooldownUntilMs: 0,
        backoffUntilMs: 0,
        accountPath: '/u/0/usage',
        planTier: 'ULTRA',
        items: sampleItems,
        errorCode: actionableCode,
        errorText: '需要用户处理',
      },
    });
    assert.equal(uiMap.get('callout').hidden, false, `T13C actionable ${actionableCode} MUST show minimal callout`);
    assert.ok(uiMap.get('callout').textContent.length > 0, `T13C actionable ${actionableCode} has concise message`);
  }

  console.log('PASS T13: Angular Material <mat-sidenav-container>/<mat-drawer-container> 2-card extraction + 0 leak + Popup silent restraint');
}

/* T14: Strategy 2 Text Fallback + Self aria-hidden=true Progressbar Rescue */
{
  const locU1 = { href: LOC.href.replace('0', '1'), pathname: LOC.pathname.replace('0', '1') };
  const fakeMailA = ['vip-user', 'example.org'].join('@');
  const cssOnlyDoc = makeDoc([
    el('bard-sidenav-container', {}, [
      el('bard-sidenav', {}, [
        el('chat-history', {}, [
          el('div', {}, [
            '当前用量报警排查 95%',
            '每周用量预算汇报 88%',
            '重置生产集群指南',
            fakeMailA,
          ]),
        ]),
      ]),
      el('bard-sidenav-content', {}, [
        el('div', {}, ['用量限额', 'GOOGLE AI ULTRA']),
        el('div', { class: 'quota-cards-grid' }, [
          el('div', { class: 'quota-card' }, [
            el('h3', {}, ['当前用量', el('mat-icon', {}, ['info_outline'])]),
            el('p', {}, ['此用量同时计入您的每周用量']),
            el('div', { class: 'css-track' }, [
              el('div', { class: 'css-fill', style: { width: '0%' } }, []),
            ]),
            el('div', {}, ['已用 0%']),
            el('div', {}, [
              el('span', {}, ['重置时间：']),
              el('span', {}, ['20:42']),
            ]),
          ]),
          el('div', { class: 'quota-card' }, [
            el('h3', {}, ['每周用量', el('mat-icon', {}, ['info_outline'])]),
            el('div', { class: 'css-track' }, [
              el('div', { class: 'css-fill', style: { width: '2%' } }, []),
            ]),
            el('div', {}, ['2%']),
            el('div', {}, ['已用']),
            el('div', {}, ['重置时间：12月9日2:42']),
          ]),
        ]),
      ]),
    ]),
  ]);

  const resCssOnly = parser.extractUsageFromDOM(cssOnlyDoc, locU1, NOW);
  assert.equal(resCssOnly.ready, true, 'T14A Strategy 2 ready');
  assert.equal(resCssOnly.ok, true, 'T14A Strategy 2 ok');
  assert.equal(resCssOnly.diag, undefined, 'T14A diag omitted when ready: true');
  assert.equal(resCssOnly.planTier, 'ULTRA', 'T14A planTier ULTRA');
  assert.equal(resCssOnly.items.length, 2, 'T14A extracts exact [current, weekly] pair without role=progressbar');
  assert.equal(resCssOnly.items[0].windowKind, 'current');
  assert.equal(resCssOnly.items[0].label, '当前用量');
  assert.equal(resCssOnly.items[0].percent, 0);
  assert.equal(resCssOnly.items[0].valueKind, 'used');
  assert.equal(resCssOnly.items[0].resetText, '重置时间：20:42', 'T14A joins split two-line resetText');
  assert.equal(resCssOnly.items[1].windowKind, 'weekly');
  assert.equal(resCssOnly.items[1].label, '每周用量');
  assert.equal(resCssOnly.items[1].percent, 2);
  assert.equal(resCssOnly.items[1].valueKind, 'used');
  assert.equal(resCssOnly.items[1].resetText, '重置时间：12月9日2:42');
  assert.equal(resCssOnly.summaryLines.length, 0, 'T14A summaryLines strictly empty');

  const rawT14A = JSON.stringify(resCssOnly);
  assert.ok(!rawT14A.includes('报警排查'), 'T14A zero sidebar chat leak');
  assert.ok(!rawT14A.includes('预算汇报'), 'T14A zero sidebar weekly leak');
  assert.ok(!rawT14A.includes(fakeMailA), 'T14A zero email leak');
  assert.ok(!rawT14A.includes('95'), 'T14A zero sidebar percent leak');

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
        el('mat-progress-bar', { role: 'progressbar', 'aria-hidden': 'true', 'aria-valuenow': '0', 'aria-valuemax': '100' }, []),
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
  assert.equal(resAriaBar.ready, true, 'T14B aria-hidden progressbar ready');
  assert.equal(resAriaBar.ok, true, 'T14B aria-hidden progressbar ok');
  assert.equal(resAriaBar.items.length, 2, 'T14B extracts both self-aria-hidden bars while rejecting hidden or sidebar ancestors');
  assert.equal(resAriaBar.items[0].windowKind, 'current');
  assert.equal(resAriaBar.items[0].percent, 0);
  assert.equal(resAriaBar.items[1].windowKind, 'weekly');
  assert.equal(resAriaBar.items[1].percent, 2);
  console.log('PASS T14: Pure-CSS Strategy 2 text fallback (0 sidebar leak) + self aria-hidden=true progressbar rescue');
}

/* T15: Open Shadow DOM Full Cards + Zero-Privacy Numeric diag Contract Verification */
{
  const locU1 = { href: LOC.href.replace('0', '1'), pathname: LOC.pathname.replace('0', '1') };
  const fakeMailB = ['shadow-owner', 'example.org'].join('@');
  const openShadowCardsDoc = makeDoc([
    el('bard-sidenav', {
      _shadow: [
        el('div', {}, ['每周私密路线图 77%', fakeMailB]),
        el('div', { role: 'progressbar', 'aria-valuenow': '77' }, []),
      ],
    }, []),
    el('gemini-usage-dashboard', {
      _shadow: [
        el('div', {}, ['用量限额', 'ULTRA']),
        el('div', { class: 'shadow-grid' }, [
          el('gemini-usage-card', {
            _shadow: [
              el('div', { class: 'card-shell' }, [
                el('h3', {}, ['当前用量']),
                el('div', { role: 'progressbar', 'aria-hidden': 'true', 'aria-valuenow': '0', 'aria-valuemax': '100' }, []),
                el('span', {}, ['已用 0%']),
                el('span', {}, ['重置时间：20:42']),
              ]),
            ],
          }, []),
          el('gemini-usage-card', {
            _shadow: [
              el('div', { class: 'card-shell' }, [
                el('h3', {}, ['每周用量']),
                el('md-linear-progress', {
                  'aria-hidden': 'true',
                  _shadow: [el('div', { role: 'progressbar', 'aria-valuenow': '2', 'aria-valuemax': '100' }, [])],
                }, []),
                el('span', {}, ['已用 2%']),
                el('span', {}, ['重置时间：12月9日2:42']),
              ]),
            ],
          }, []),
        ]),
      ],
    }, []),
  ]);

  const resShadow = parser.extractUsageFromDOM(openShadowCardsDoc, locU1, NOW);
  assert.equal(resShadow.ready, true, 'T15A1 full open shadowRoot cards ready');
  assert.equal(resShadow.ok, true, 'T15A1 full open shadowRoot cards ok');
  assert.equal(resShadow.planTier, 'ULTRA', 'T15A1 planTier pierced from open shadowRoot');
  assert.equal(resShadow.items.length, 2, 'T15A1 extracts both shadowRoot cards');
  assert.equal(resShadow.items[0].windowKind, 'current');
  assert.equal(resShadow.items[0].percent, 0);
  assert.equal(resShadow.items[0].resetText, '重置时间：20:42');
  assert.equal(resShadow.items[1].windowKind, 'weekly');
  assert.equal(resShadow.items[1].percent, 2);
  assert.equal(resShadow.items[1].resetText, '重置时间：12月9日2:42');
  const rawShadowJson = JSON.stringify(resShadow);
  assert.ok(!rawShadowJson.includes('私密路线图'), 'T15A1 zero shadow sidebar leak');
  assert.ok(!rawShadowJson.includes(fakeMailB), 'T15A1 zero shadow email leak');

  const openShadowTextOnlyDoc = makeDoc([
    el('gemini-usage-view', {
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
    }, []),
  ]);
  const resShadowText = parser.extractUsageFromDOM(openShadowTextOnlyDoc, LOC, NOW);
  assert.equal(resShadowText.ok, true, 'T15A2 shadowRoot + Strategy 2 text fallback succeeds');
  assert.equal(resShadowText.items.length, 2);
  assert.equal(resShadowText.items[0].windowKind, 'current');
  assert.equal(resShadowText.items[0].percent, 100);
  assert.equal(resShadowText.items[0].valueKind, 'remaining');
  assert.equal(resShadowText.items[1].windowKind, 'weekly');
  assert.equal(resShadowText.items[1].percent, 98);
  assert.equal(resShadowText.items[1].valueKind, 'remaining');

  const fakeMailC = ['owner-c', 'example.org'].join('@');
  const unhydratedDoc = makeDoc([
    el('bard-sidenav', {}, [
      el('div', {}, ['绝密客户名单_2026', fakeMailC]),
    ]),
    el('div', {}, [
      el('h1', {}, ['用量限额']),
      el('span', {}, ['内部测试页描述文案 sample_text_xyz']),
    ]),
  ]);
  const failRes = parser.extractUsageFromDOM(unhydratedDoc, locU1, NOW);
  assert.equal(failRes.ready, false, 'T15B unhydrated shell returns ready: false');
  assert.equal(failRes.reason, 'no_quota_cards');
  assert.ok(failRes.diag && typeof failRes.diag === 'object', 'T15B attaches diag on ready: false');

  const expectedDiagKeys = ['bodyTags', 'bodyTextLen', 'hasCurHeading', 'hasSpinner', 'hasWkHeading', 'iframeCount', 'path', 'pctLines', 'rawBars', 'rescueLines', 'textLines', 'validBars'];
  assert.deepEqual(Object.keys(failRes.diag).sort(), expectedDiagKeys, 'T15B diag contains strictly the 12 allowlisted keys');
  assert.equal(failRes.diag.path, locU1.pathname);
  for (const numKey of ['rawBars', 'validBars', 'textLines', 'rescueLines', 'bodyTextLen', 'iframeCount', 'pctLines']) {
    assert.equal(typeof failRes.diag[numKey], 'number', `T15B diag.${numKey} is pure number`);
  }
  assert.equal(typeof failRes.diag.bodyTags, 'string', 'T15B diag.bodyTags is allowlisted tag string');
  for (const boolKey of ['hasCurHeading', 'hasWkHeading', 'hasSpinner']) {
    assert.equal(typeof failRes.diag[boolKey], 'boolean', `T15B diag.${boolKey} is pure boolean`);
  }
  const serializedDiag = JSON.stringify(failRes.diag);
  assert.ok(!serializedDiag.includes('绝密客户名单'), 'T15B diag zero sidebar text');
  assert.ok(!serializedDiag.includes(fakeMailC), 'T15B diag zero email');
  assert.ok(!serializedDiag.includes('sample_text_xyz'), 'T15B diag zero page text');
  assert.ok(!serializedDiag.includes('用量限额'), 'T15B diag zero heading raw string');

  const slugLoc = { href: LOC.href.replace('usage', 'chat-slug-98765'), pathname: LOC.pathname.replace('usage', 'chat-slug-98765') };
  const slugPathRes = parser.extractUsageFromDOM(unhydratedDoc, slugLoc, NOW);
  assert.equal(slugPathRes.ready, false);
  assert.equal(slugPathRes.diag.path.includes('chat-slug-98765'), false, 'T15B non-usage pathname redacted');
  assert.ok(!JSON.stringify(slugPathRes).includes('chat-slug-98765'), 'T15B zero URL slug leak');
  console.log('PASS T15: Full Open Shadow DOM cards + zero-privacy numeric diag in host-boot.log only');
}

// ============================================================================
// T16: Exact real 2026-12-07 Gemini Ultra live DOM fixture (Screenshot #2):
//   - Outer <side-navigation-v2> shell + empty <main> + overlay/dialog wrapper
//   - Card 1 HAS progressbar: "当前用量" / "已使用 15%" / "重置时间：20:42"
//   - Card 2 HAS NO progressbar & reset precedes percent: "每周限额" / "重置时间：12月9日2:42" / "已使用 3%"
//   - Sidebar chat history must NEVER leak
// ============================================================================
{
  const realUltraShellDoc = makeDoc([
    el('side-navigation-v2', {}, [
      el('bard-sidenav', {}, [
        el('div', {}, ['发起新对话']),
        el('div', {}, ['绝密财务对账_2026']),
      ]),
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

  const r1 = parser.extractUsageFromDOM(realUltraShellDoc, { href: 'https://gemini.google.com/u/0/usage', pathname: '/u/0/usage' }, NOW);
  assert.equal(r1.ok, true, 'T16A real Ultra <side-navigation-v2> + barless weekly card succeeds');
  assert.equal(r1.planTier, 'ULTRA', 'T16A planTier ULTRA');
  assert.equal(r1.items.length, 2, 'T16A extracts BOTH current (with bar) and weekly (barless)');
  assert.equal(r1.items[0].windowKind, 'current');
  assert.equal(r1.items[0].percent, 15);
  assert.equal(r1.items[0].valueKind, 'used');
  assert.equal(r1.items[0].resetText, '重置时间：20:42');
  assert.equal(r1.items[1].windowKind, 'weekly');
  assert.equal(r1.items[1].percent, 3);
  assert.equal(r1.items[1].valueKind, 'used');
  assert.equal(r1.items[1].resetText, '重置时间：12月9日2:42');
  assert.deepEqual(r1.summaryLines, []);
  assert.ok(!JSON.stringify(r1).includes('绝密财务对账'), 'T16A zero sidebar leak');

  // Also test when usage renders inside Material .cdk-overlay-container / [role="dialog"] while <main> is empty!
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
  const r2 = parser.extractUsageFromDOM(overlayDialogDoc, { href: 'https://gemini.google.com/u/0/usage', pathname: '/u/0/usage' }, NOW);
  assert.equal(r2.ok, true, 'T16B overlay/dialog with empty <main> rescued via Layer 2');
  assert.equal(r2.items.length, 2, 'T16B extracts both cards from overlay/dialog');
  assert.equal(r2.items[0].windowKind, 'current');
  assert.equal(r2.items[0].percent, 15);
  assert.equal(r2.items[1].windowKind, 'weekly');
  assert.equal(r2.items[1].percent, 3);
  assert.deepEqual(r2.summaryLines, []);
  console.log('PASS T16: Real Gemini Ultra <side-navigation-v2>, barless 每周限额 (reset-before-%), 已使用 wording & overlay/dialog rescue');
}

// ============================================================================
// T17: Pre-OSS security hardening regression:
//   - Unhydrated <main> while <bard-sidenav> / <bard-sidenav-v2> has sensitive chat titles
//     containing "%" and "重置/恢复" MUST return ready:false with ZERO sidebar leak
//   - URL validator MUST reject non-standard ports (:8443) and userinfo (user:pass@)
// ============================================================================
{
  const unhydratedSensitiveDoc = makeDoc([
    el('bard-sidenav', {}, [
      el('div', {}, ['当前预算削减 35%']),
      el('div', {}, ['重置生产密钥与恢复客户名单_CONFIDENTIAL']),
    ]),
    el('bard-sidenav-v2', {}, [
      el('div', {}, ['每周开销 60%']),
      el('div', {}, ['恢复内部数据库_SECRET']),
    ]),
    el('main', {}, []),
  ]);
  const rHydrate = parser.extractUsageFromDOM(unhydratedSensitiveDoc, { href: 'https://gemini.google.com/usage', pathname: '/usage' }, NOW);
  assert.equal(rHydrate.ready, false, 'T17A unhydrated <main> with sensitive sidebar titles MUST NOT return ready:true');
  assert.ok(!JSON.stringify(rHydrate).includes('CONFIDENTIAL'), 'T17A zero CONFIDENTIAL sidebar leak');
  assert.ok(!JSON.stringify(rHydrate).includes('SECRET'), 'T17A zero bard-sidenav-v2 leaf sidebar leak');

  assert.equal(parser.validateUsageUrl('https://gemini.google.com:8443/usage'), null, 'T17B reject non-standard port');
  assert.equal(parser.validateUsageUrl('https://user:pass@gemini.google.com/usage'), null, 'T17B reject userinfo');
  assert.equal(parser.validateUsageUrl('https://gemini.google.com/usage'), 'https://gemini.google.com/usage', 'T17B allow canonical /usage');
  console.log('PASS T17: Zero unhydrated sidebar/v2-leaf leak & strict URL port/userinfo guard');
}

// ============================================================================
// T18: Chrome Local State + Secure Preferences / Preferences Discovery
//      (GEMINI_USAGE_CHROME_DIR override, zero email/gaia_id leakage, enabled/disabled/missing)
// ============================================================================
{
  assert.equal(safeProfileKey('Default'), 'Default', 'T18 safeProfileKey Default');
  assert.equal(safeProfileKey(' Profile 2 '), 'Profile_2', 'T18 safeProfileKey spaces -> underscores');
  assert.equal(safeProfileKey('..'), null, 'T18 rejects double dots');
  assert.equal(safeProfileKey('Profile..2'), null, 'T18 rejects embedded ..');
  assert.equal(safeProfileKey(['Profile', '2'].join('/')), null, 'T18 rejects forward slash');
  assert.equal(safeProfileKey(['Profile', '2'].join('\\')), null, 'T18 rejects backslash');
  assert.equal(safeProfileKey('Profile$2'), null, 'T18 rejects disallowed punctuation');

  const manifest = JSON.parse(fs.readFileSync(MANIFEST_PATH, 'utf8'));
  assert.equal(manifest.version, '4.4.0', 'T18 manifest version is 4.4.0');
  assert.ok(manifest.permissions.includes('storage'), 'T18 manifest has storage permission');
  assert.equal(manifest.permissions.includes('identity'), false, 'T18 manifest NEVER requests identity');
  assert.equal(manifest.permissions.includes('identity.email'), false, 'T18 manifest NEVER requests identity.email');

  const tmpChromeRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'gdd-t18-chrome-'));
  const prevEnv = process.env.GEMINI_USAGE_CHROME_DIR;
  try {
    const secretEmail1 = ['alice.private', 'example.com'].join('@');
    const secretEmail2 = ['bob.corp', 'example.org'].join('@');
    const secretGaia1 = '109876543210987654321';
    const secretGaia2 = '209876543210987654322';
    const badKey = ['..', 'BadDir'].join('/');

    for (const dir of ['Default', 'Profile 1', 'Profile 2', 'Profile 3', 'Profile 4', 'Guest Profile']) {
      fs.mkdirSync(path.join(tmpChromeRoot, dir), { recursive: true, mode: 0o700 });
    }

    fs.writeFileSync(
      path.join(tmpChromeRoot, 'Local State'),
      JSON.stringify({
        profile: {
          info_cache: {
            Default: {
              name: ' 工作主配置 ',
              gaia_name: 'Alice Name',
              user_name: secretEmail1,
              gaia_id: secretGaia1,
              is_ephemeral: false,
            },
            'Profile 1': {
              name: '',
              gaia_name: ' 家庭共享号 ',
              user_name: secretEmail2,
              gaia_id: secretGaia2,
              is_ephemeral: false,
            },
            'Profile 2': {
              name: '   ',
              gaia_name: '',
              user_name: ['charlie', 'example.net'].join('@'),
              gaia_id: '333333333333333',
              is_ephemeral: false,
            },
            'Profile 3': {
              name: '已禁用状态配置',
              user_name: ['dave', 'example.net'].join('@'),
              is_ephemeral: false,
            },
            'Profile 4': {
              name: '未安装扩展配置',
              user_name: ['eve', 'example.net'].join('@'),
              is_ephemeral: false,
            },
            'Guest Profile': {
              name: '访客临时配置',
              is_ephemeral: true,
            },
            [badKey]: {
              name: '非法目录键名',
              is_ephemeral: false,
            },
          },
        },
      }),
      { mode: 0o600 }
    );

    fs.writeFileSync(
      path.join(tmpChromeRoot, 'Default', 'Secure Preferences'),
      JSON.stringify({
        extensions: { settings: { [EXTENSION_ID]: { state: 1 } } },
      }),
      { mode: 0o600 }
    );

    fs.writeFileSync(
      path.join(tmpChromeRoot, 'Profile 1', 'Secure Preferences'),
      JSON.stringify({ extensions: { settings: {} } }),
      { mode: 0o600 }
    );
    fs.writeFileSync(
      path.join(tmpChromeRoot, 'Profile 1', 'Preferences'),
      JSON.stringify({
        extensions: { settings: { [EXTENSION_ID]: { state: 1, disable_reasons: [] } } },
      }),
      { mode: 0o600 }
    );

    fs.writeFileSync(
      path.join(tmpChromeRoot, 'Profile 2', 'Secure Preferences'),
      JSON.stringify({
        extensions: { settings: { [EXTENSION_ID]: { state: 0, disable_reasons: [] } } },
      }),
      { mode: 0o600 }
    );

    fs.writeFileSync(
      path.join(tmpChromeRoot, 'Profile 3', 'Preferences'),
      JSON.stringify({
        extensions: { settings: { [EXTENSION_ID]: { state: 1, disable_reasons: [1] } } },
      }),
      { mode: 0o600 }
    );

    fs.writeFileSync(
      path.join(tmpChromeRoot, 'Profile 4', 'Preferences'),
      JSON.stringify({ extensions: { settings: { otherext: { state: 1 } } } }),
      { mode: 0o600 }
    );

    process.env.GEMINI_USAGE_CHROME_DIR = tmpChromeRoot;
    const discovered = discoverChromeProfiles();

    assert.equal(discovered.length, 5, 'T18 discovers 5 non-ephemeral valid profiles');
    assert.deepEqual(
      discovered,
      [
        { dir: 'Default', displayName: '工作主配置', extensionInstalled: true },
        { dir: 'Profile 1', displayName: '家庭共享号', extensionInstalled: true },
        { dir: 'Profile 2', displayName: 'Profile 2', extensionInstalled: false },
        { dir: 'Profile 3', displayName: '已禁用状态配置', extensionInstalled: false },
        { dir: 'Profile 4', displayName: '未安装扩展配置', extensionInstalled: false },
      ],
      'T18 exact profile list, display name fallback, and enabled/disabled/missing detection'
    );

    for (const p of discovered) {
      assert.deepEqual(Object.keys(p).sort(), ['dir', 'displayName', 'extensionInstalled'], 'T18 strict 3-field output schema');
    }

    const dumped = JSON.stringify(discovered);
    assert.ok(!dumped.includes(secretEmail1) && !dumped.includes(secretEmail2) && !dumped.includes('@'), 'T18 ZERO email leakage');
    assert.ok(!dumped.includes(secretGaia1) && !dumped.includes(secretGaia2), 'T18 ZERO gaia_id leakage');
  } finally {
    if (prevEnv === undefined) delete process.env.GEMINI_USAGE_CHROME_DIR;
    else process.env.GEMINI_USAGE_CHROME_DIR = prevEnv;
    fs.rmSync(tmpChromeRoot, { recursive: true, force: true });
  }
  console.log('PASS T18: Chrome Local State + Secure Preferences discovery (zero email/gaia_id leak + enabled/disabled/missing)');
}

// ============================================================================
// T19: Per-Profile Snapshot Isolation (Default.json vs Profile_2.json),
//      Single-Profile Auto-Bind, Multi-Profile Unbound Guard, and 1-Time claim_bind Nonce
// ============================================================================
{
  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

  const tmpHomeSingle = fs.mkdtempSync(path.join(os.tmpdir(), 'gdd-t19a-'));
  const singleChrome = createSingleProfileChromeFixture(tmpHomeSingle, 'Profile 2', '独立研发配置');
  const singleState = path.join(tmpHomeSingle, '.gemini-usage');
  fs.mkdirSync(singleState, { recursive: true, mode: 0o700 });
  fs.writeFileSync(
    path.join(singleState, 'snapshot.json'),
    JSON.stringify({
      schemaVersion: 4,
      status: 'ok',
      updatedAtMs: NOW - 30_000,
      lastAttemptAtMs: NOW - 30_000,
      cooldownUntilMs: 0,
      backoffUntilMs: 0,
      accountPath: '/u/0/usage',
      planTier: 'PRO',
      items: [{ windowKind: 'current', label: '当前用量', percent: 12, valueKind: 'used', resetText: '重置时间：18:00' }],
      summaryLines: [],
    }),
    { mode: 0o600 }
  );

  const hostSingle = spawn(process.execPath, [HOST_PATH], {
    env: { ...process.env, HOME: tmpHomeSingle, GEMINI_USAGE_CHROME_DIR: singleChrome },
    stdio: ['pipe', 'pipe', 'pipe'],
  });
  const outSingle = [];
  let bufSingle = Buffer.alloc(0);
  hostSingle.stdout.on('data', (chunk) => {
    bufSingle = Buffer.concat([bufSingle, chunk]);
    while (bufSingle.length >= 4) {
      const len = bufSingle.readUInt32LE(0);
      if (bufSingle.length < 4 + len) break;
      outSingle.push(JSON.parse(bufSingle.subarray(4, 4 + len).toString('utf8')));
      bufSingle = bufSingle.subarray(4 + len);
    }
  });
  const sendSingle = (obj) => {
    const body = Buffer.from(JSON.stringify(obj), 'utf8');
    const hdr = Buffer.alloc(4);
    hdr.writeUInt32LE(body.length, 0);
    hostSingle.stdin.write(Buffer.concat([hdr, body]));
  };

  try {
    sendSingle({ type: 'hello', profileDir: null });
    await sleep(250);

    assert.ok(
      outSingle.some((m) => m.type === 'profile_resolved' && m.profileDir === 'Profile 2'),
      'T19A single installed profile auto-binds and emits profile_resolved'
    );
    const syncMsg = [...outSingle].reverse().find((m) => m.type === 'state_sync');
    assert.ok(syncMsg, 'T19A emits state_sync');
    assert.equal(syncMsg.boundProfileDir, 'Profile 2', 'T19A state_sync boundProfileDir === Profile 2');
    assert.equal(syncMsg.snapshot.planTier, 'PRO', 'T19A lazy-migrated legacy snapshot.json to sole installed Profile_2.json');
    assert.equal(fs.existsSync(path.join(singleState, 'snapshots', 'Profile_2.json')), true, 'T19A Profile_2.json created on disk');
    assert.equal(fs.existsSync(path.join(singleState, 'snapshot.json')), false, 'T19A legacy snapshot.json unlinked after migration');
  } finally {
    hostSingle.kill('SIGTERM');
    await sleep(120);
    fs.rmSync(tmpHomeSingle, { recursive: true, force: true });
  }

  const tmpHomeMulti = fs.mkdtempSync(path.join(os.tmpdir(), 'gdd-t19b-'));
  const multiChrome = path.join(tmpHomeMulti, 'MockChromeMulti');
  for (const dir of ['Default', 'Profile 2']) {
    fs.mkdirSync(path.join(multiChrome, dir), { recursive: true, mode: 0o700 });
    fs.writeFileSync(
      path.join(multiChrome, dir, 'Secure Preferences'),
      JSON.stringify({ extensions: { settings: { [EXTENSION_ID]: { state: 1, disable_reasons: [] } } } }),
      { mode: 0o600 }
    );
  }
  fs.writeFileSync(
    path.join(multiChrome, 'Local State'),
    JSON.stringify({
      profile: {
        info_cache: {
          Default: { name: '配置甲', user_name: ['hidden-a', 'example.com'].join('@'), is_ephemeral: false },
          'Profile 2': { name: '配置乙', user_name: ['hidden-b', 'example.com'].join('@'), is_ephemeral: false },
        },
      },
    }),
    { mode: 0o600 }
  );

  const multiState = path.join(tmpHomeMulti, '.gemini-usage');
  const multiSnaps = path.join(multiState, 'snapshots');
  fs.mkdirSync(multiSnaps, { recursive: true, mode: 0o700 });
  const defaultSnapPath = path.join(multiSnaps, 'Default.json');
  const prof2SnapPath = path.join(multiSnaps, 'Profile_2.json');
  fs.writeFileSync(
    defaultSnapPath,
    JSON.stringify({
      schemaVersion: 5,
      status: 'ok',
      updatedAtMs: NOW - 10_000,
      accountPath: '/usage',
      planTier: 'ULTRA',
      items: [{ windowKind: 'current', label: '当前用量', percent: 11, valueKind: 'used', resetText: '重置时间：16:00' }],
      summaryLines: [],
    }),
    { mode: 0o600 }
  );

  const spawnMultiHost = () => {
    const proc = spawn(process.execPath, [HOST_PATH], {
      env: { ...process.env, HOME: tmpHomeMulti, GEMINI_USAGE_CHROME_DIR: multiChrome },
      stdio: ['pipe', 'pipe', 'pipe'],
    });
    const msgs = [];
    let b = Buffer.alloc(0);
    proc.stdout.on('data', (chunk) => {
      b = Buffer.concat([b, chunk]);
      while (b.length >= 4) {
        const len = b.readUInt32LE(0);
        if (b.length < 4 + len) break;
        msgs.push(JSON.parse(b.subarray(4, 4 + len).toString('utf8')));
        b = b.subarray(4 + len);
      }
    });
    const send = (obj) => {
      const body = Buffer.from(JSON.stringify(obj), 'utf8');
      const hdr = Buffer.alloc(4);
      hdr.writeUInt32LE(body.length, 0);
      proc.stdin.write(Buffer.concat([hdr, body]));
    };
    return { proc, msgs, send };
  };

  const hUnbound = spawnMultiHost();
  const hCompeting = spawnMultiHost();
  try {
    hUnbound.send({ type: 'hello', profileDir: null });
    hCompeting.send({ type: 'hello', profileDir: null });
    await sleep(250);

    const unboundSync = [...hUnbound.msgs].reverse().find((m) => m.type === 'state_sync');
    assert.equal(unboundSync.boundProfileDir, null, 'T19B multi-profile host stays unbound without stored profileDir');
    assert.ok(!JSON.stringify(unboundSync.availableProfiles).includes('@'), 'T19B availableProfiles in state_sync has zero email');

    hUnbound.send({
      type: 'usage_result',
      ok: true,
      source: 'silent_tab',
      accountPath: '/usage',
      planTier: 'PRO',
      items: [{ windowKind: 'current', percent: 99, valueKind: 'used', resetText: '重置时间：19:00' }],
    });
    await sleep(150);
    const defaultAfterUnbound = JSON.parse(fs.readFileSync(defaultSnapPath, 'utf8'));
    assert.equal(defaultAfterUnbound.items[0].percent, 11, 'T19B unbound host NEVER clobbers Default.json');
    assert.equal(fs.existsSync(prof2SnapPath), false, 'T19B unbound host NEVER writes Profile_2.json');

    const pendingBindPath = path.join(multiState, 'pending-bind.json');
    const expiredToken = 'a1b2c3d4e5f60718293a4b5c6d7e8f90';
    fs.writeFileSync(
      pendingBindPath,
      JSON.stringify({ nonce: expiredToken, profileDir: 'Profile 2', expiresAtMs: Date.now() - 5_000 }),
      { mode: 0o600 }
    );
    hUnbound.send({ type: 'claim_bind', nonce: expiredToken });
    await sleep(120);
    assert.equal(fs.existsSync(pendingBindPath), false, 'T19B expired pending-bind.json cleaned up');
    assert.equal(
      hUnbound.msgs.some((m) => m.type === 'profile_resolved'),
      false,
      'T19B expired claim_bind rejected'
    );

    const validToken = '0123456789abcdef0123456789abcdef';
    fs.writeFileSync(
      pendingBindPath,
      JSON.stringify({ nonce: validToken, profileDir: 'Profile 2', expiresAtMs: Date.now() + 60_000 }),
      { mode: 0o600 }
    );
    hUnbound.send({ type: 'claim_bind', nonce: validToken.toUpperCase() });
    await sleep(140);

    assert.equal(fs.existsSync(pendingBindPath), false, 'T19B pending-bind.json atomically unlinked on claim');
    assert.ok(
      hUnbound.msgs.some((m) => m.type === 'profile_resolved' && m.profileDir === 'Profile 2'),
      'T19B claim_bind resolves Profile 2'
    );
    const hostInfoAfterBind = JSON.parse(
      fs.readFileSync(path.join(multiState, 'hosts', `host-${hUnbound.proc.pid}.json`), 'utf8')
    );
    assert.equal(hostInfoAfterBind.profileDir, 'Profile 2', 'T19B host-<pid>.json updated with bound profileDir');
    assert.equal(hostInfoAfterBind.schemaVersion, 5, 'T19B host-<pid>.json schemaVersion is 5');

    hCompeting.send({ type: 'claim_bind', nonce: validToken });
    await sleep(120);
    assert.equal(
      hCompeting.msgs.some((m) => m.type === 'profile_resolved'),
      false,
      'T19B consumed token cannot be claimed twice'
    );

    hUnbound.send({
      type: 'usage_result',
      ok: true,
      source: 'silent_tab',
      accountPath: '/u/0/usage',
      planTier: 'PRO',
      items: [{ windowKind: 'current', percent: 42, valueKind: 'used', resetText: '重置时间：21:00' }],
    });
    await sleep(150);

    assert.equal(fs.existsSync(prof2SnapPath), true, 'T19B Profile_2.json written for bound Profile 2');
    assert.equal(fs.statSync(prof2SnapPath).mode & 0o777, 0o600, 'T19B Profile_2.json mode strictly 0600');
    const prof2Snap = JSON.parse(fs.readFileSync(prof2SnapPath, 'utf8'));
    const defaultSnapStill = JSON.parse(fs.readFileSync(defaultSnapPath, 'utf8'));
    assert.equal(prof2Snap.items[0].percent, 42, 'T19B Profile_2.json stores 42%');
    assert.equal(prof2Snap.planTier, 'PRO', 'T19B Profile_2.json stores PRO');
    assert.equal(defaultSnapStill.items[0].percent, 11, 'T19B Default.json remains 11% with zero cross-profile contamination');
    assert.equal(defaultSnapStill.planTier, 'ULTRA', 'T19B Default.json retains ULTRA');
  } finally {
    hUnbound.proc.kill('SIGTERM');
    hCompeting.proc.kill('SIGTERM');
    await sleep(150);
    fs.rmSync(tmpHomeMulti, { recursive: true, force: true });
  }
  console.log('PASS T19: Per-profile snapshot isolation (Default.json vs Profile_2.json), single-profile auto-bind & 1-time claim_bind');
}

// ============================================================================
// T20: Seamless v4 -> v5 config.json Migration + content.js Hash Binding Scrub
//      + Canonical https://gemini.google.com/usage Refresh Without /u/1 Leak
// ============================================================================
{
  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
  const bindPrefix = ['#', 'gum_bind='].join('');
  const basePath = '/u/0/usage';
  const queryPart = '?pli=1';

  const runContentScriptFixture = (initialHash) => {
    const sentMessages = [];
    let replacedPath = null;
    const sandbox = {
      location: {
        href: 'https://gemini.google.com' + basePath + queryPart + initialHash,
        pathname: basePath,
        search: queryPart,
        hash: initialHash,
      },
      history: {
        replaceState(_state, _title, nextPath) {
          replacedPath = nextPath;
        },
      },
      chrome: {
        runtime: {
          sendMessage(msg) {
            sentMessages.push(msg);
            return Promise.resolve({ ok: true });
          },
        },
      },
      document: {},
      globalThis: {},
      Date,
      String,
      Array,
      JSON,
      setInterval: () => 1,
      clearInterval: () => {},
    };
    sandbox.globalThis = sandbox;
    vm.runInNewContext(fs.readFileSync(CONTENT_PATH, 'utf8'), sandbox);
    return { sentMessages, replacedPath };
  };

  const validHashRun = runContentScriptFixture(bindPrefix + 'ABCDEF0123456789abcdef0123456789');
  assert.equal(validHashRun.sentMessages.length, 1, 'T20A valid bind hash sends claim_bind immediately');
  assert.deepEqual(
    JSON.parse(JSON.stringify(validHashRun.sentMessages[0])),
    { type: 'claim_bind', nonce: 'abcdef0123456789abcdef0123456789' },
    'T20A claim_bind normalizes hex value to lowercase'
  );
  assert.equal(validHashRun.replacedPath, basePath + queryPart, 'T20A history.replaceState scrubs bind hash cleanly');

  for (const badHash of ['', bindPrefix + 'short123', bindPrefix + 'zzzzzzzzzzzzzzzz', '#other=0123456789abcdef']) {
    const badRun = runContentScriptFixture(badHash);
    assert.equal(badRun.sentMessages.length, 0, 'T20A invalid hash must NOT send claim_bind');
    assert.equal(badRun.replacedPath, null, 'T20A invalid hash leaves history untouched');
  }

  const tmpHomeV5 = fs.mkdtempSync(path.join(os.tmpdir(), 'gdd-t20b-'));
  const soleProfileChrome = createSingleProfileChromeFixture(tmpHomeV5, 'Profile 3', '唯一已装扩展配置');
  const stateDirV5 = path.join(tmpHomeV5, '.gemini-usage');
  fs.mkdirSync(stateDirV5, { recursive: true, mode: 0o700 });
  const cfgPathV5 = path.join(stateDirV5, 'config.json');
  const legacyAltUrl = ['https://gemini.google.com', 'u', '1', 'usage'].join('/');
  const canonicalUrl = ['https://gemini.google.com', 'usage'].join('/');

  fs.writeFileSync(
    cfgPathV5,
    JSON.stringify({
      schemaVersion: 4,
      targetURL: legacyAltUrl,
      autoRefreshMinutes: 15,
      cooldownSec: 90,
      metricMode: 'used',
      menuBarStyle: 'sparkle_percent',
    }),
    { mode: 0o600 }
  );

  const hostV5 = spawn(process.execPath, [HOST_PATH], {
    env: { ...process.env, HOME: tmpHomeV5, GEMINI_USAGE_CHROME_DIR: soleProfileChrome },
    stdio: ['pipe', 'pipe', 'pipe'],
  });
  const outV5 = [];
  let bufV5 = Buffer.alloc(0);
  hostV5.stdout.on('data', (chunk) => {
    bufV5 = Buffer.concat([bufV5, chunk]);
    while (bufV5.length >= 4) {
      const len = bufV5.readUInt32LE(0);
      if (bufV5.length < 4 + len) break;
      outV5.push(JSON.parse(bufV5.subarray(4, 4 + len).toString('utf8')));
      bufV5 = bufV5.subarray(4 + len);
    }
  });
  const sendV5 = (obj) => {
    const body = Buffer.from(JSON.stringify(obj), 'utf8');
    const hdr = Buffer.alloc(4);
    hdr.writeUInt32LE(body.length, 0);
    hostV5.stdin.write(Buffer.concat([hdr, body]));
  };

  try {
    sendV5({ type: 'hello', profileDir: null });
    await sleep(250);

    const migratedCfg = JSON.parse(fs.readFileSync(cfgPathV5, 'utf8'));
    assert.deepEqual(
      migratedCfg,
      {
        schemaVersion: 5,
        activeProfileDir: 'Profile 3',
        autoRefreshMinutes: 15,
        cooldownSec: 90,
        metricMode: 'used',
        menuBarStyle: 'sparkle_percent',
      },
      'T20B v4 config seamlessly migrated to schemaVersion 5, preserving settings, dropping targetURL, defaulting activeProfileDir to sole installed profile'
    );

    const sockPathV5 = path.join(stateDirV5, `bridge-${hostV5.pid}.sock`);
    if (fs.existsSync(sockPathV5)) {
      const badUrlReply = await sendSocketCmd(sockPathV5, {
        cmd: 'refresh',
        url: legacyAltUrl,
      });
      assert.equal(badUrlReply.status, 'invalid_url', 'T20B rejects legacy non-canonical refresh URL');
      assert.equal(outV5.filter((m) => m.type === 'fetch_usage').length, 0, 'T20B zero fetch_usage dispatched for non-canonical URL');

      const okRefreshPromise = sendSocketCmd(sockPathV5, { cmd: 'refresh' });
      await sleep(100);
      const fetchMsgs = outV5.filter((m) => m.type === 'fetch_usage');
      assert.equal(fetchMsgs.length, 1, 'T20B refresh dispatches fetch_usage');
      assert.equal(fetchMsgs[0].url, canonicalUrl, 'T20B fetch_usage URL is ALWAYS canonical /usage');

      sendV5({
        type: 'usage_result',
        ok: true,
        source: 'silent_tab',
        accountPath: '/usage',
        planTier: 'ULTRA',
        items: [{ windowKind: 'current', percent: 7, valueKind: 'used', resetText: '重置时间：22:00' }],
      });
      const okReply = await okRefreshPromise;
      assert.equal(okReply.status, 'ok', 'T20B canonical refresh completes cleanly');
      assert.equal(okReply.snapshot.accountPath, '/usage', 'T20B snapshot records canonical /usage');
    } else {
      sendV5({ type: 'request_refresh', url: legacyAltUrl });
      await sleep(100);
      assert.equal(outV5.filter((m) => m.type === 'fetch_usage').length, 0, 'T20B rejects non-canonical URL on request_refresh');

      sendV5({ type: 'request_refresh' });
      await sleep(100);
      const fetchMsgs = outV5.filter((m) => m.type === 'fetch_usage');
      assert.equal(fetchMsgs.length, 1, 'T20B dispatches canonical fetch_usage');
      assert.equal(fetchMsgs[0].url, canonicalUrl, 'T20B canonical /usage URL');
    }
  } finally {
    hostV5.kill('SIGTERM');
    await sleep(150);
    fs.rmSync(tmpHomeV5, { recursive: true, force: true });
  }
  console.log('PASS T20: v4 -> v5 config migration + content.js bind hash scrub + canonical /usage refresh without /u/1 leak');
}

// ============================================================================
// T21: macOS App Data Protection fallback (unreadable Local State ->
//      chrome-profiles-cache.json & single-host auto-bind without null deadlock)
// ============================================================================
{
  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
  const tmpHomeT21 = fs.mkdtempSync(path.join(os.tmpdir(), 'gum-t21-'));
  const stateDirT21 = path.join(tmpHomeT21, '.gemini-usage');
  fs.mkdirSync(stateDirT21, { recursive: true, mode: 0o700 });
  const missingChromeDir = path.join(tmpHomeT21, 'NoSuchChromeDir');
  const cachePathT21 = path.join(stateDirT21, 'chrome-profiles-cache.json');

  const wrote = writeChromeProfilesCache(
    [
      { dir: 'Default', displayName: '用户1', extensionInstalled: true },
      { dir: 'Profile 2', displayName: '工作', extensionInstalled: false },
    ],
    cachePathT21
  );
  assert.equal(wrote, true, 'T21 writes sanitized chrome-profiles-cache.json');

  const fromCache = discoverChromeProfiles(missingChromeDir, { cachePath: cachePathT21 });
  assert.equal(fromCache.length, 2, 'T21 falls back cleanly to cache when Local State is inaccessible');
  assert.equal(fromCache[0].dir, 'Default');
  assert.equal(fromCache[0].displayName, '用户1');
  assert.equal(fromCache[0].extensionInstalled, true);

  // Spawn host with unreadable Local State (and NO cache) -> single running host must STILL auto-bind Default instead of deadlocking at null
  const tmpHomeNoCache = fs.mkdtempSync(path.join(os.tmpdir(), 'gum-t21b-'));
  const hostT21 = spawn(process.execPath, [HOST_PATH], {
    env: { ...process.env, HOME: tmpHomeNoCache, GEMINI_USAGE_CHROME_DIR: path.join(tmpHomeNoCache, 'BlockedChrome') },
    stdio: ['pipe', 'pipe', 'pipe'],
  });
  const outT21 = [];
  let bufT21 = Buffer.alloc(0);
  hostT21.stdout.on('data', (chunk) => {
    bufT21 = Buffer.concat([bufT21, chunk]);
    while (bufT21.length >= 4) {
      const len = bufT21.readUInt32LE(0);
      if (bufT21.length < 4 + len) break;
      outT21.push(JSON.parse(bufT21.subarray(4, 4 + len).toString('utf8')));
      bufT21 = bufT21.subarray(4 + len);
    }
  });
  const sendT21 = (obj) => {
    const body = Buffer.from(JSON.stringify(obj), 'utf8');
    const hdr = Buffer.alloc(4);
    hdr.writeUInt32LE(body.length, 0);
    hostT21.stdin.write(Buffer.concat([hdr, body]));
  };
  try {
    sendT21({ type: 'hello', profileDir: null });
    await sleep(250);
    const pong = outT21.find((m) => m.type === 'pong');
    assert.ok(pong, 'T21B received pong');
    assert.equal(pong.boundProfileDir, 'Default', 'T21B single host under blocked Local State auto-binds Default instead of null deadlock');

    // Second live host MUST NEVER hijack "Default" while hostT21 already owns "Default"
    const hostT21Second = spawn(process.execPath, [HOST_PATH], {
      env: { ...process.env, HOME: tmpHomeNoCache, GEMINI_USAGE_CHROME_DIR: path.join(tmpHomeNoCache, 'BlockedChrome') },
      stdio: ['pipe', 'pipe', 'pipe'],
    });
    const outT21Second = [];
    let buf2 = Buffer.alloc(0);
    hostT21Second.stdout.on('data', (chunk) => {
      buf2 = Buffer.concat([buf2, chunk]);
      while (buf2.length >= 4) {
        const len = buf2.readUInt32LE(0);
        if (buf2.length < 4 + len) break;
        outT21Second.push(JSON.parse(buf2.subarray(4, 4 + len).toString('utf8')));
        buf2 = buf2.subarray(4 + len);
      }
    });
    const send2 = (obj) => {
      const body = Buffer.from(JSON.stringify(obj), 'utf8');
      const hdr = Buffer.alloc(4);
      hdr.writeUInt32LE(body.length, 0);
      hostT21Second.stdin.write(Buffer.concat([hdr, body]));
    };
    try {
      send2({ type: 'hello', profileDir: 'Default' });
      await sleep(250);
      const pong2 = outT21Second.find((m) => m.type === 'pong');
      assert.ok(pong2, 'T21C second host received pong');
      assert.equal(pong2.boundProfileDir, null, 'T21C second live host MUST NOT hijack Default already owned by first live host');
    } finally {
      hostT21Second.kill('SIGTERM');
      await sleep(120);
    }
  } finally {
    hostT21.kill('SIGTERM');
    await sleep(150);
    fs.rmSync(tmpHomeT21, { recursive: true, force: true });
    fs.rmSync(tmpHomeNoCache, { recursive: true, force: true });
  }
  console.log('PASS T21: macOS App Data Protection cache fallback & single-host auto-bind zero-deadlock');
}

// ============================================================================
// T22: First-principles hardening — Chrome is_using_default_name priority,
//      customProfiles binding under blocked Local State, per-profile refresh lock,
//      and exclusive set_profile_binding guard
// ============================================================================
{
  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
  const tmpHomeT22 = fs.mkdtempSync(path.join(os.tmpdir(), 'gum-t22-'));
  const chromeT22 = path.join(tmpHomeT22, 'Chrome');
  fs.mkdirSync(chromeT22, { recursive: true });
  fs.writeFileSync(
    path.join(chromeT22, 'Local State'),
    JSON.stringify({
      profile: {
        info_cache: {
          Default: {
            name: '用户1',
            gaia_name: 'Primary User',
            is_using_default_name: true,
            is_ephemeral: false,
          },
          'Profile 2': {
            name: 'alice@example.com',
            gaia_name: 'Secondary User',
            is_using_default_name: false,
            is_ephemeral: false,
          },
          'Profile 3': {
            name: '工作账号',
            gaia_name: 'Ignored Name',
            is_using_default_name: false,
            is_ephemeral: false,
          },
        },
      },
    })
  );

  const profs = discoverChromeProfiles(chromeT22, { includeConfigCustom: false });
  assert.equal(profs.find((p) => p.dir === 'Default')?.displayName, 'Primary User', 'T22A is_using_default_name=true prefers gaia_name over placeholder 用户1');
  assert.equal(profs.find((p) => p.dir === 'Profile 2')?.displayName, 'Secondary User', 'T22A strips email from name and falls back to clean gaia_name');
  assert.equal(profs.find((p) => p.dir === 'Profile 3')?.displayName, '工作账号', 'T22A preserves explicit custom profile name');

  // T22B: customProfiles binding under blocked Local State + set_profile_binding exclusive guard + per-profile refresh lock
  const stateDirT22 = path.join(tmpHomeT22, '.gemini-usage');
  fs.mkdirSync(stateDirT22, { recursive: true, mode: 0o700 });
  writeChromeProfilesCache(
    [{ dir: 'Default', displayName: 'Primary User', extensionInstalled: true }],
    path.join(stateDirT22, 'chrome-profiles-cache.json')
  );
  fs.writeFileSync(
    path.join(stateDirT22, 'config.json'),
    JSON.stringify({
      schemaVersion: 5,
      activeProfileDir: 'Default',
      autoRefreshMinutes: 10,
      cooldownSec: 60,
      metricMode: 'remaining',
      menuBarStyle: 'sparkle_only',
      customProfiles: [{ dir: 'Profile 9', displayName: '手动新增账号' }],
    }),
    { mode: 0o600 }
  );

  const spawnT22Host = () => {
    const proc = spawn(process.execPath, [HOST_PATH], {
      env: { ...process.env, HOME: tmpHomeT22, GEMINI_USAGE_CHROME_DIR: path.join(tmpHomeT22, 'BlockedChrome') },
      stdio: ['pipe', 'pipe', 'pipe'],
    });
    const msgs = [];
    let buf = Buffer.alloc(0);
    proc.stdout.on('data', (chunk) => {
      buf = Buffer.concat([buf, chunk]);
      while (buf.length >= 4) {
        const len = buf.readUInt32LE(0);
        if (buf.length < 4 + len) break;
        msgs.push(JSON.parse(buf.subarray(4, 4 + len).toString('utf8')));
        buf = buf.subarray(4 + len);
      }
    });
    const send = (obj) => {
      const body = Buffer.from(JSON.stringify(obj), 'utf8');
      const hdr = Buffer.alloc(4);
      hdr.writeUInt32LE(body.length, 0);
      proc.stdin.write(Buffer.concat([hdr, body]));
    };
    return { proc, msgs, send };
  };

  const h1 = spawnT22Host();
  await sleep(180);
  h1.send({ type: 'hello', profileDir: 'Default', reqId: 1 });
  await sleep(180);

  const h2 = spawnT22Host();
  await sleep(180);
  try {
    // 1. h2 trying to set_profile_binding to already-claimed Default must be rejected with conflictError
    h2.send({ type: 'set_profile_binding', profileDir: 'Default', reqId: 2 });
    await sleep(180);
    const conflictReply = h2.msgs.find((m) => m.reqId === 2 && m.type === 'state_sync');
    assert.ok(conflictReply?.conflictError, 'T22B set_profile_binding rejects profile already owned by another live host');

    // 2. h2 claiming pending-bind for manually added custom profile "Profile 9" succeeds even though cache only had Default
    const tok = 'abcdef0123456789abcdef0123456789';
    fs.writeFileSync(
      path.join(stateDirT22, 'pending-bind.json'),
      JSON.stringify({ nonce: tok, profileDir: 'Profile 9', expiresAtMs: Date.now() + 60_000 }),
      { mode: 0o600 }
    );
    h2.send({ type: 'claim_bind', nonce: tok });
    await sleep(180);
    assert.ok(
      h2.msgs.some((m) => m.type === 'profile_resolved' && m.profileDir === 'Profile 9'),
      'T22B claim_bind succeeds for customProfiles entry Profile 9'
    );

    // 3. Per-profile refresh lock: h1 refreshing Default MUST NOT block h2 refreshing Profile 9!
    h1.send({ type: 'request_refresh' });
    await sleep(100);
    h2.send({ type: 'request_refresh' });
    await sleep(120);
    assert.equal(h1.msgs.filter((m) => m.type === 'fetch_usage').length, 1, 'T22B Default host started refresh');
    assert.equal(h2.msgs.filter((m) => m.type === 'fetch_usage').length, 1, 'T22B Profile 9 host refreshed concurrently without cross-profile lock blocking');
    assert.equal(fs.existsSync(path.join(stateDirT22, 'refresh-Default.lock')), true, 'T22B per-profile refresh-Default.lock created');
    assert.equal(fs.existsSync(path.join(stateDirT22, 'refresh-Profile_9.lock')), true, 'T22B per-profile refresh-Profile_9.lock created');
    assert.equal(fs.existsSync(path.join(stateDirT22, 'active-host.json')), false, 'T22B dead active-host.json no longer written');
  } finally {
    h1.proc.kill('SIGTERM');
    h2.proc.kill('SIGTERM');
    await sleep(150);
    fs.rmSync(tmpHomeT22, { recursive: true, force: true });
  }
  console.log('PASS T22: is_using_default_name priority + email firewall + customProfiles bind + per-profile refresh lock + exclusive set_profile_binding');
}

console.log('ALL_REAL_DOM_TESTS_PASSED (T01..T22)');
