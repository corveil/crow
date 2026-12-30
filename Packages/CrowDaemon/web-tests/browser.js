'use strict';
// A real Chrome for the tests jsdom can't do: jsdom has no layout, so it can't
// say that a row covers the next one or that a text box is 22 px wide.
//
// Serves the real web client (Resources/web, index.html as shipped) from a
// loopback port and drives headless Chrome over the DevTools protocol's pipe,
// with no npm dependency. The page's `/rpc` socket is a fake that answers from
// the test (`page.server`), so no daemon runs and no live data is read.
//
// Chrome: $CROW_WEB_TEST_CHROME, else a Playwright headless shell, else an
// installed Chrome or Chromium. CI's ubuntu-latest has google-chrome.
const { spawn, spawnSync } = require('child_process');
const fs = require('fs');
const http = require('http');
const os = require('os');
const path = require('path');
const { WEB } = require('./load-client');

const XTERM = path.join(__dirname, '../../CrowTerminal/Sources/CrowTerminal/Resources/xterm') + '/';
const TYPES = { '.html': 'text/html', '.js': 'text/javascript', '.css': 'text/css', '.json': 'application/json',
  '.svg': 'image/svg+xml', '.png': 'image/png', '.woff2': 'font/woff2' };
const CALL_TIMEOUT_MS = 30000;

function playwrightShells() {
  const root = process.platform === 'darwin'
    ? path.join(os.homedir(), 'Library/Caches/ms-playwright') : path.join(os.homedir(), '.cache/ms-playwright');
  let builds = [];
  try { builds = fs.readdirSync(root).filter((d) => d.startsWith('chromium_headless_shell-')); } catch (_) { return []; }
  builds.sort((a, b) => Number(b.split('-')[1]) - Number(a.split('-')[1]));
  return builds.flatMap((build) => {
    const dir = path.join(root, build);
    return fs.readdirSync(dir).flatMap((sub) => ['chrome-headless-shell', 'headless_shell']
      .map((name) => path.join(dir, sub, name)));
  });
}

function onPath(name) {
  const found = spawnSync('/bin/sh', ['-c', 'command -v "$1"', 'sh', name], { encoding: 'utf8' });
  return found.status === 0 ? found.stdout.trim() : null;
}

// The Chrome to run, or null when this machine has none.
function findChrome() {
  if (process.env.CROW_WEB_TEST_CHROME) return process.env.CROW_WEB_TEST_CHROME;
  const files = playwrightShells().concat([
    '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
    '/Applications/Chromium.app/Contents/MacOS/Chromium',
  ]);
  return files.find((f) => fs.existsSync(f))
    || ['google-chrome', 'google-chrome-stable', 'chromium', 'chromium-browser'].map(onPath).find(Boolean) || null;
}

// The web folder and xterm's, and nothing else.
function serve() {
  const server = http.createServer((req, res) => {
    const url = new URL(req.url, 'http://localhost').pathname;
    const name = url === '/' ? 'index.html' : url === '/brand.svg' ? 'brand-pink.svg' : url.slice(1);
    const file = name.startsWith('xterm/') ? path.join(XTERM, name.slice(6)) : path.join(WEB, name);
    const inside = file.startsWith(path.resolve(WEB) + path.sep) || file.startsWith(path.resolve(XTERM) + path.sep);
    if (!inside || !fs.existsSync(file) || !fs.statSync(file).isFile()) { res.writeHead(404); res.end(); return; }
    res.writeHead(200, { 'Content-Type': TYPES[path.extname(file)] || 'application/octet-stream' });
    res.end(fs.readFileSync(file));
  });
  return new Promise((resolve) => server.listen(0, '127.0.0.1', () => resolve(server)));
}

// Runs in the page before any of its scripts: `/rpc` answers from
// `window.__server[method]`, a value or a function of the params. One that
// throws answers as a JSON-RPC error. Any other socket stays silent.
function installFakeSocket() {
  window.__calls = [];
  window.__server = {};
  window.WebSocket = class {
    constructor(url) {
      this.readyState = 0;
      this.rpc = /\/rpc$/.test(new URL(url).pathname);
      if (this.rpc) setTimeout(() => { this.readyState = 1; if (this.onopen) this.onopen({}); }, 0);
    }
    async send(text) {
      if (!this.rpc) return;
      const { id, method, params } = JSON.parse(text);
      window.__calls.push({ method, params });
      const answer = window.__server[method];
      let reply;
      try { reply = { result: (typeof answer === 'function' ? await answer(params) : answer) || {} }; }
      catch (e) { reply = { error: { code: -32000, message: e.message } }; }
      if (this.onmessage) this.onmessage({ data: JSON.stringify(Object.assign({ jsonrpc: '2.0', id }, reply)) });
    }
    close() { this.readyState = 3; }
    addEventListener() {}
  };
  Object.assign(window.WebSocket, { CONNECTING: 0, OPEN: 1, CLOSING: 2, CLOSED: 3 });
}

async function launch(chrome) {
  const server = await serve();
  const profile = fs.mkdtempSync(path.join(os.tmpdir(), 'crow-web-chrome-'));
  const child = spawn(chrome, ['--headless', '--remote-debugging-pipe', '--user-data-dir=' + profile, '--no-sandbox',
    '--no-first-run', '--no-default-browser-check', '--disable-gpu', '--disable-dev-shm-usage', '--hide-scrollbars',
    '--disable-background-networking', '--disable-extensions', 'about:blank'],
  // Its own process group, so close() can reach the helpers too.
  { stdio: ['ignore', 'ignore', 'ignore', 'pipe', 'pipe'], detached: true });
  const [, , , toChrome, fromChrome] = child.stdio;
  const waiting = new Map();
  const failAll = (why) => { for (const w of waiting.values()) w.reject(new Error(why)); waiting.clear(); };
  child.on('error', (e) => failAll('Chrome did not start: ' + e.message));
  child.on('exit', (code) => failAll('Chrome exited (' + code + ')'));
  toChrome.on('error', () => {});
  let nextId = 0;
  let buffer = '';
  fromChrome.setEncoding('utf8');
  fromChrome.on('data', (chunk) => {
    buffer += chunk;
    const parts = buffer.split('\0');
    buffer = parts.pop();
    for (const part of parts) {
      const msg = JSON.parse(part);
      const w = waiting.get(msg.id);
      if (!w) continue;
      waiting.delete(msg.id);
      if (msg.error) w.reject(new Error(msg.error.message)); else w.resolve(msg.result);
    }
  });
  const call = (method, params, sessionId) => new Promise((resolve, reject) => {
    const id = ++nextId;
    const timer = setTimeout(() => { waiting.delete(id); reject(new Error(method + ' timed out')); }, CALL_TIMEOUT_MS);
    const done = (fn) => (value) => { clearTimeout(timer); fn(value); };
    waiting.set(id, { resolve: done(resolve), reject: done(reject) });
    toChrome.write(JSON.stringify({ id, method, params: params || {}, sessionId }) + '\0');
  });

  // A fresh page with the client loaded, `width` by `height`. `touch` makes
  // the pointer coarse, as on a phone.
  async function open({ width, height, touch = false }) {
    const { targetId } = await call('Target.createTarget', { url: 'about:blank' });
    const { sessionId } = await call('Target.attachToTarget', { targetId, flatten: true });
    const send = (method, params) => call(method, params, sessionId);
    await send('Page.enable');
    const resize = (w, h) => send('Emulation.setDeviceMetricsOverride', { width: w, height: h, deviceScaleFactor: 2, mobile: touch });
    await resize(width, height);
    if (touch) await send('Emulation.setTouchEmulationEnabled', { enabled: true });
    await send('Page.addScriptToEvaluateOnNewDocument', { source: '(' + installFakeSocket + ')()' });

    // Runs `fn(...args)` in the page (it sees the client's own functions and
    // globals) and returns its JSON value.
    const run = async (fn, ...args) => {
      const expression = '(' + fn + ')(' + args.map((a) => JSON.stringify(a)).join(', ') + ')';
      const out = await send('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true });
      if (out.exceptionDetails) {
        const e = out.exceptionDetails;
        throw new Error((e.exception && e.exception.description) || e.text);
      }
      return out.result.value;
    };
    // Waits until `fn(...args)` is truthy in the page.
    const until = async (what, fn, ...args) => {
      const deadline = Date.now() + 10000;
      for (;;) {
        const value = await run(fn, ...args).catch(() => null);
        if (value) return value;
        if (Date.now() > deadline) throw new Error('timed out waiting for ' + what);
        await new Promise((r) => setTimeout(r, 25));
      }
    };
    const frames = () => run(() => new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(() => r(true)))));
    const screenshot = async (file) => {
      const { data } = await send('Page.captureScreenshot', { format: 'png' });
      fs.writeFileSync(file, Buffer.from(data, 'base64'));
    };
    await send('Page.navigate', { url: 'http://127.0.0.1:' + server.address().port + '/' });
    await until('the client to load', () => document.readyState === 'complete' && typeof selectSession === 'function');
    return { run, until, frames, resize, screenshot, close: () => call('Target.closeTarget', { targetId }) };
  }

  // Chrome's helper processes outlive its main one and still write to the
  // profile, which fails a delete with ENOTEMPTY. So kill the whole group, and
  // delete once all of it is gone.
  async function close() {
    server.close();
    const signal = (name) => { try { process.kill(-child.pid, name); return true; } catch (_) { return false; } };
    signal('SIGKILL');
    for (const end = Date.now() + 5000; signal(0) && Date.now() < end;) await new Promise((r) => setTimeout(r, 20));
    // A folder left in the temp dir says nothing about the page under test.
    try { fs.rmSync(profile, { recursive: true, force: true, maxRetries: 5 }); }
    catch (e) { console.log('note: left ' + profile + ' behind: ' + e.message); }
  }
  return { open, close };
}

module.exports = { findChrome, launch };
