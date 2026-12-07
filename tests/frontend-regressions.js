#!/usr/bin/env node
'use strict';

// No packages, network, installer, credentials, or services: execute the actual page
// script in a small DOM fixture and round-trip generated assignments in local Bash.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { spawnSync } = require('node:child_process');
const { test } = require('node:test');
const htmlPath = path.resolve(__dirname, '../interface/index.html');
const html = fs.readFileSync(htmlPath, 'utf8');
const scriptMatch = html.match(/<script>([\s\S]*?)<\/script>/);
assert.ok(scriptMatch, 'page must contain its real inline script');

class Element {
  constructor(tag = 'div', attrs = {}) {
    this.tagName = tag.toLowerCase();
    this.attrs = attrs;
    this.id = attrs.id || '';
    this.value = attrs.value || '';
    this.disabled = Object.hasOwn(attrs, 'disabled');
    this.checked = Object.hasOwn(attrs, 'checked');
    this.style = {};
    this.children = [];
    this.listeners = new Map();
    this.className = attrs.class || '';
    this.textContent = '';
    const classes = new Set(this.className.split(/\s+/).filter(Boolean));
    this.classList = {
      contains: name => classes.has(name),
      toggle: (name, on = !classes.has(name)) => on ? classes.add(name) : classes.delete(name),
    };
  }
  appendChild(child) { child.parentNode = this; this.children.push(child); return child; }
  insertBefore(child) { return this.appendChild(child); }
  closest(selector) {
    for (let node = this.parentNode; node; node = node.parentNode) {
      if (selector === '.ctl' && node.className.split(/\s+/).includes('ctl')) return node;
    }
    return null;
  }
  getAttribute(name) { return this.attrs[name] ?? null; }
  setAttribute(name, value) { this.attrs[name] = value; }
  addEventListener(type, fn) {
    if (!this.listeners.has(type)) this.listeners.set(type, []);
    this.listeners.get(type).push(fn);
  }
  async emit(type) { for (const fn of this.listeners.get(type) || []) await fn(); }
}

function attrsOf(source) {
  const attrs = {};
  const re = /([\w:-]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s=<>]+)))?/g;
  for (const match of source.matchAll(re)) attrs[match[1]] = match[2] ?? match[3] ?? match[4] ?? '';
  return attrs;
}

function loadPage() {
  const elements = [];
  const ids = new Map();
  const markup = html.replace(/<(script|style)\b[^>]*>[\s\S]*?<\/\1>/g, '');
  for (const match of markup.matchAll(/<([a-z][\w-]*)(\s[^>]*|)>/gi)) {
    const element = new Element(match[1], attrsOf(match[2]));
    element.parentNode = new Element('div', { class: element.id === 'wspt' ? 'ctl' : '' });
    elements.push(element);
    if (element.id) ids.set(element.id, element);
  }
  for (const match of markup.matchAll(/<select\b([^>]*)>([\s\S]*?)<\/select>/g)) {
    const attrs = attrsOf(match[1]);
    const element = attrs.id ? ids.get(attrs.id) : elements.find(e => e.tagName === 'select' && e.attrs['data-target'] === attrs['data-target']);
    if (!element) continue;
    const options = Array.from(match[2].matchAll(/<option\b([^>]*)>/g), m => attrsOf(m[1]));
    element.value = (options.find(option => Object.hasOwn(option, 'selected')) || options[0])?.value || '';
  }
  const events = new Element();
  const copied = [];
  const document = {
    body: new Element('body'),
    getElementById: id => ids.get(id) || null,
    createElement: tag => new Element(tag),
    addEventListener: (type, fn) => events.addEventListener(type, fn),
    querySelectorAll: selector => {
      const [tag, className] = selector.split('.');
      return elements.filter(e => e.tagName === tag && e.className.split(/\s+/).includes(className));
    },
  };
  const context = vm.createContext({
    document, window: { confirm: () => context.confirmResult }, URL, Uint8Array,
    navigator: { clipboard: { writeText: async text => copied.push(text) } },
    localStorage: { getItem: () => null, setItem: () => {} },
    location: { reload: () => {} },
    btoa: text => Buffer.from(text, 'binary').toString('base64'),
    setTimeout: () => 0, clearTimeout: () => {},
  });
  context.confirmResult = true;
  // Only expose references; no copied/reimplemented production functions. All page
  // initialization and input/change/copy/random-port handlers run unchanged.
  const source = scriptMatch[1];
  const end = source.lastIndexOf('})();');
  assert.ok(end > 0, 'must locate page closure to expose actual functions');
  const instrumented = source.slice(0, end) +
    'globalThis.frontend = { val, qv, buildSbm, syncArgo, syncWs, regen, parseBashAssignments, applyCommandText, validateForm };\n' + source.slice(end);
  new vm.Script(instrumented, { filename: htmlPath }).runInContext(context);
  const get = id => { assert.ok(ids.has(id), `fixture missing ${id}`); return ids.get(id); };
  return {
    get, api: context.frontend, copied,
    confirm: value => { context.confirmResult = value; },
    set: (id, value) => { get(id).value = value; },
    change: async (id, value) => { get(id).value = value; await events.emit('change'); },
    command: () => context.frontend.buildSbm(),
  };
}

async function configuredPage() {
  const page = loadPage();
  await page.change('cmd-form', 'sbm');
  await page.change('ws-mode', 'cdn');
  await page.change('argo', 'vlpt');
  await page.change('argo-tunnel-mode', 'fixed');
  for (const [id, value] of Object.entries({
    wspt: '2443', cdn_host: 'ws-edge.example', cdn_port: '8443', ws_cdn_sni: 'ws-origin.example',
    argo_pt: '2444', argo_cdn_host: 'argo-edge.example', argo_cdn_port: '2053',
    agn: 'fixed-argo.example', agk: 'demo-fixed-token', name: 'MiXeD-中文 Node',
  })) page.set(id, value);
  return page;
}

test('secret preview is masked while copy retains the exact complete command', async () => {
  const page = loadPage();
  page.set('passwd', "secret'complex");
  page.api.regen();
  assert.ok(!page.get('cmd').value.includes('complex'));
  await page.get('copy').emit('click');
  assert.equal(page.copied[0], page.command());
  await page.get('show-secrets').emit('click');
  assert.equal(page.get('cmd').value, page.command());
});

test('overwrite copy requires independent confirmation including imported commands', async () => {
  const page = loadPage();
  page.api.applyCommandText("vlrt=2443 sbm rep");
  page.api.regen();
  page.confirm(false);
  await page.get('copy').emit('click');
  assert.equal(page.copied.length, 0);
  page.confirm(true);
  await page.get('copy').emit('click');
  assert.equal(page.copied[0], page.command());
});

function absent(command, keys) {
  for (const key of keys) assert.doesNotMatch(command, new RegExp(`(?:^|\\s)${key}=`), `${key} must not be emitted`);
}
const wsKeys = ['wspt', 'ws_mode', 'cdn_host', 'cdn_port', 'ws_cdn_sni', 'cert', 'cert_b64', 'key_b64'];
const argoKeys = ['argo', 'argo_pt', 'argo_cdn_host', 'argo_cdn_port', 'agn', 'agk'];

test('initially inactive fields are disabled and val excludes retained values', () => {
  const page = loadPage();
  for (const id of ['wspt', 'cdn_host', 'cdn_port', 'ws_cdn_sni', 'ws_cert_mode', 'ws_cert_content', 'ws_key_content',
    'argo_pt', 'argo_cdn_host', 'argo_cdn_port', 'argo-tunnel-mode', 'agn', 'agk']) {
    assert.equal(page.get(id).disabled, true, `${id} must start disabled`);
  }
  page.set('wspt', '2443');
  page.set('agk', 'stale-disabled-token');
  assert.equal(page.api.val('wspt'), '');
  assert.equal(page.api.val('agk'), '');
  assert.equal(page.api.val('does-not-exist'), '');
  absent(page.command(), [...wsKeys, ...argoKeys]);
});

test('Otter window profile starts automatic and follows the active Otter port', async () => {
  const page = loadPage();
  assert.equal(page.get('ot_quic_window').value, 'auto');
  assert.equal(page.get('ot_quic_window').disabled, true);
  assert.equal(page.get('otter-extra').style.display, 'none');
  await page.change('otpt', '24444');
  assert.equal(page.get('ot_quic_window').disabled, false);
  assert.equal(page.get('otter-extra').style.display, '');
  assert.match(page.command(), /otpt=24444/);
  assert.match(page.command(), /ot_quic_window='auto'/);
  for (const profile of ['default', 'high']) {
    await page.change('ot_quic_window', profile);
    assert.ok(page.command().includes(`ot_quic_window='${profile}'`));
  }
  await page.change('otpt', '');
  assert.equal(page.get('ot_quic_window').disabled, true);
  assert.equal(page.get('ot_quic_window').value, 'high');
  absent(page.command(), ['otpt', 'ot_quic_window']);
  await page.change('otpt', '24444');
  assert.match(page.command(), /ot_quic_window='high'/);
  await page.change('ot_quic_window', 'auto');
  assert.match(page.command(), /ot_quic_window='auto'/);
});

test('Otter window profile imports with its port and cannot escape the active profile choices', async () => {
  const page = loadPage();
  for (const profile of ['auto', 'default', 'high']) {
    page.api.applyCommandText(`otpt=24444 ot_quic_window='${profile}' name='HK-Otter' sbm ins`);
    assert.equal(page.get('ot_quic_window').value, profile);
    assert.equal(page.get('ot_quic_window').disabled, false);
    assert.equal(page.get('name').value, 'HK-Otter');
    assert.ok(page.command().includes(`ot_quic_window='${profile}'`));
  }
  page.set('otpt', ''); // Builder must gate retained values before UI sync runs.
  absent(page.command(), ['otpt', 'ot_quic_window']);
  await page.change('otpt', '24444');
  page.set('ot_quic_window', 'unexpected');
  absent(page.command(), ['ot_quic_window']);
});

test('fill then disable then copy excludes all retained ports and fixed credentials', async () => {
  const page = await configuredPage();
  assert.match(page.command(), /wspt=2443/);
  assert.match(page.command(), /agk='demo-fixed-token'/);
  await page.change('ws-mode', '');
  await page.change('argo', '');
  await page.get('copy').emit('click');
  const copied = page.copied.at(-1);
  assert.equal(copied, page.command());
  absent(copied, [...wsKeys, ...argoKeys]);
  assert.doesNotMatch(copied, /2443|2444|ws-edge|argo-edge|demo-fixed-token|fixed-argo/);
  assert.equal(page.get('wspt').value, '2443');
  assert.equal(page.get('agk').value, 'demo-fixed-token');
  assert.equal(page.get('agk').disabled, true);
});

test('reopen restores retained user input and fixed-mode selection', async () => {
  const page = await configuredPage();
  const before = page.command();
  await page.change('ws-mode', '');
  await page.change('argo', '');
  await page.change('ws-mode', 'cdn');
  await page.change('argo', 'vlpt');
  assert.equal(page.command(), before);
  assert.equal(page.get('wspt').disabled, false);
  assert.equal(page.get('agk').disabled, false);
});

test('fixed to temporary to fixed excludes secrets then restores them', async () => {
  const page = await configuredPage();
  await page.change('argo-tunnel-mode', 'temporary');
  absent(page.command(), ['agn', 'agk']);
  assert.match(page.command(), /argo='vlpt'/);
  assert.equal(page.get('agk').value, 'demo-fixed-token');
  assert.equal(page.get('agk').disabled, true);
  assert.equal(page.get('argo-fixed-extra').style.display, 'none');
  await page.change('argo-tunnel-mode', 'fixed');
  assert.match(page.command(), /agn='fixed-argo.example'/);
  assert.match(page.command(), /agk='demo-fixed-token'/);
  assert.equal(page.get('argo-fixed-extra').style.display, '');
});

test('WS disabled while Argo enabled retains only Argo configuration', async () => {
  const page = await configuredPage();
  await page.change('ws-mode', '');
  absent(page.command(), wsKeys);
  assert.match(page.command(), /argo_pt=2444/);
  assert.match(page.command(), /argo_cdn_host='argo-edge.example'/);
  assert.match(page.command(), /argo_cdn_port=2053/);
  assert.match(page.command(), /agk='demo-fixed-token'/);
});

test('Argo disabled while WS enabled retains only WS configuration', async () => {
  const page = await configuredPage();
  await page.change('argo', '');
  absent(page.command(), argoKeys);
  assert.match(page.command(), /wspt=2443/);
  assert.match(page.command(), /cdn_host='ws-edge.example'/);
});

test('builder gates features even before UI disabled state is synchronized', async () => {
  const page = await configuredPage();
  page.set('ws-mode', '');
  page.set('argo', '');
  assert.equal(page.get('wspt').disabled, false);
  assert.equal(page.get('agk').disabled, false);
  absent(page.command(), [...wsKeys, ...argoKeys]);
  page.set('argo', 'vlpt');
  for (const mode of ['temporary', 'unexpected']) {
    page.set('argo-tunnel-mode', mode);
    absent(page.command(), ['agn', 'agk']);
  }
});

test('WS metadata requires an active port; blank Argo port keeps its backend default', async () => {
  const page = await configuredPage();
  page.set('wspt', '');
  page.set('argo_pt', '');
  absent(page.command(), wsKeys);
  assert.match(page.command(), /argo='vlpt'/);
  absent(page.command(), ['argo_pt']);
  page.set('wspt', '2443');
  page.get('wspt').disabled = true;
  absent(page.command(), wsKeys);
});

test('custom certificate secrets follow WS and certificate-mode switches', async () => {
  const page = await configuredPage();
  await page.change('ws_cert_mode', 'custom');
  page.set('ws_cert_content', 'DEMO CERT 中文');
  page.set('ws_key_content', 'DEMO PRIVATE KEY');
  assert.ok(page.command().includes(`cert_b64='${Buffer.from('DEMO CERT 中文').toString('base64')}'`));
  assert.ok(page.command().includes(`key_b64='${Buffer.from('DEMO PRIVATE KEY').toString('base64')}'`));
  await page.change('ws_cert_mode', 'self');
  absent(page.command(), ['cert_b64', 'key_b64']);
  assert.equal(page.get('ws_key_content').disabled, true);
  await page.change('ws_cert_mode', 'custom');
  await page.change('ws-mode', '');
  absent(page.command(), wsKeys);
});

test('disabled random-port handlers cannot revive hidden fields', async () => {
  const page = await configuredPage();
  await page.change('ws-mode', '');
  await page.change('argo', '');
  const before = page.command();
  await page.get('rand-wspt').emit('click');
  const wrapper = page.get('argo_pt').parentNode;
  const randomButton = wrapper.children.find(child => child.tagName === 'button');
  assert.ok(randomButton, 'actual initializer must install Argo random-port handler');
  await randomButton.emit('click');
  assert.equal(page.get('wspt').value, '2443');
  assert.equal(page.get('argo_pt').value, '2444');
  assert.equal(page.get('argo_pt').disabled, true);
  assert.equal(page.command(), before);
});

function runBash(input, parseOnly = false) {
  const args = ['--noprofile', '--norc', ...(parseOnly ? ['-n'] : [])];
  const executable = process.platform === 'win32' ? 'wsl.exe' : 'bash';
  const commandArgs = process.platform === 'win32' ? ['-d', 'Debian', '-e', 'bash', ...args] : args;
  const result = spawnSync(executable, commandArgs, { input, encoding: 'utf8', timeout: 20000, windowsHide: true });
  assert.ifError(result.error);
  assert.equal(result.status, 0, result.stderr);
  return result.stdout;
}

test('machine name and shell special characters round-trip through a local stub', async () => {
  const page = await configuredPage();
  const name = "MiXeD 中文 O'Reilly ; $(printf INJECTED) `printf BACKTICK` \"quoted\" \\ path";
  const password = "p'ass; $(printf SUBSTITUTED) `printf EXECUTED`\nsecond-line";
  const token = "demo-token' ; $(printf TOKEN_EXECUTED)";
  page.set('name', name);
  page.set('passwd', password);
  page.set('agk', token);
  await page.change('sbm-tail', 'ins');
  const stub = "sbm() { printf '%s\\0' \"$name\" \"$passwd\" \"$agn\" \"$agk\" \"$@\"; }\n";
  const output = runBash(stub + page.command() + '\n');
  assert.deepEqual(output.split('\0'), [name, password, 'fixed-argo.example', token, 'ins', '']);
  assert.equal(page.api.qv(''), "''");
  assert.equal(page.api.qv('2443'), '2443');
  await page.change('cmd-form', 'install');
  const install = page.command();
  assert.ok(install.includes('releases/latest/download/install.sh'));
  assert.ok(install.includes('curl -fsSL'));
  runBash(install + '\n', true); // Parse only: never fetch or execute install.sh.
});

test('command backfill parses saved shell assignments back into the form', () => {
  const page = loadPage();
  const parsed = page.api.parseBashAssignments("vlrt=2083 hypt=11443 name='HK O'\\''Reilly' sbm ins");
  assert.equal(parsed.vlrt, '2083');
  assert.equal(parsed.hypt, '11443');
  assert.equal(parsed.name, "HK O'Reilly");
  const count = page.api.applyCommandText("vlrt=2083 hypt=11443 name='HK-Node' argo='vlpt' agn='a.example' agk='tok123' sbm ins");
  assert.ok(count >= 6);
  assert.equal(page.get('vlrt').value, '2083');
  assert.equal(page.get('name').value, 'HK-Node');
  assert.equal(page.get('argo-tunnel-mode').value, 'fixed');
  assert.equal(page.get('agn').value, 'a.example');
  assert.equal(page.get('cmd-form').value, 'sbm');
  assert.equal(page.get('sbm-tail').value, 'ins');
});

test('duplicate active ports surface an inline validation warning', () => {
  const page = loadPage();
  page.set('vlrt', '2083');
  page.set('hypt', '2083');
  page.api.validateForm();
  assert.match(page.get('port-validation').textContent, /冲突/);
  assert.equal(page.get('port-validation').style.display, '');
  page.set('hypt', '11443');
  page.api.validateForm();
  assert.equal(page.get('port-validation').style.display, 'none');
});

test('worker build template enforces hardened security headers and HEAD handling', () => {
  const buildPy = fs.readFileSync(path.resolve(__dirname, '../interface/build.py'), 'utf8');
  assert.ok(buildPy.includes("'permissions-policy'"));
  assert.ok(buildPy.includes("'cross-origin-opener-policy'"));
  assert.ok(buildPy.includes("request.method === 'HEAD'"));
  assert.ok(buildPy.includes('405'));
});


test('task selection exposes maintenance and keeps append as the default', async () => {
  const page = loadPage();
  assert.equal(page.get('task-mode').value, 'append');
  assert.match(page.command(), /ins$/);
  page.set('task-mode', 'doctor');
  await page.get('task-mode').emit('change');
  assert.equal(page.command(), 'sbm doctor');
  assert.match(page.get('action-plan').textContent, /只读/);
  page.set('task-mode', 'replace');
  await page.get('task-mode').emit('change');
  assert.match(page.command(), /rep$/);
  page.set('task-mode', 'first');
  await page.get('task-mode').emit('change');
  assert.match(page.command(), /ins$/);
});
