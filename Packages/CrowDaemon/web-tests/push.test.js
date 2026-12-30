'use strict';
const assert = require('assert');
const fs = require('fs');
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { WEB, loadClientSource, loadSettingsSource } = require('./load-client');

// Push notifications (ADR 0053): push.js and its Settings control through the
// real client scripts, with a fake push service and crowd; and sw.js alone.
const KEY = 'BP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27mlmlMoZIIgDll6e3vCYLocInmYWAmS6TlzAC8wEqKK6PBru3jl7A8';
const settle = async () => { for (let i = 0; i < 30; i++) await new Promise((r) => setImmediate(r)); };

function load({ push = true, ua = 'Mozilla/5.0 (iPhone) Safari', permission = 'default', stored = null } = {}) {
  const dom = new JSDOM('<!doctype html><html><body><div id="host"></div></body></html>',
    { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' });
  const { window } = dom;
  const w = { window, calls: [], order: [], devices: [], sub: null, next: 1, grants: 'granted', listeners: {}, badKey: false };
  window.WebSocket = function () {
    return { send() {}, close() {}, set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
  };
  window.setInterval = () => 0;
  window.setTimeout = () => 1;
  window.requestAnimationFrame = () => 0;
  window.matchMedia = () => ({ matches: false, addListener() {}, addEventListener() {} });
  window.isSecureContext = true;
  Object.defineProperty(window.navigator, 'userAgent', { value: ua });
  const realGet = window.document.getElementById.bind(window.document);
  window.document.getElementById = (id) => realGet(id) || window.document.createElement('div');
  if (stored) window.localStorage.setItem('crow.push.device', stored);
  const newSub = () => {
    const endpoint = 'https://web.push.apple.com/' + w.next++;
    return { endpoint, toJSON: () => ({ endpoint, keys: { p256dh: 'P', auth: 'A' } }), unsubscribe: async () => { w.sub = null; w.badKey = false; } };
  };
  w.newSub = newSub;
  if (push) {
    const reg = { pushManager: {
      getSubscription: async () => w.sub,
      subscribe: async (o) => {
        w.order.push('subscribe');
        assert.strictEqual(o.userVisibleOnly, true);
        assert.strictEqual(o.applicationServerKey.length, 65);
        if (w.badKey) throw new Error('InvalidStateError');
        return (w.sub = w.sub || newSub());
      } } };
    window.PushManager = function () {};
    window.Notification = { permission, requestPermission: async () => { w.order.push('ask'); return (window.Notification.permission = w.grants); } };
    Object.defineProperty(window.navigator, 'serviceWorker', { value: {
      register: async (url) => { w.order.push('register ' + url); return reg; }, ready: Promise.resolve(reg),
      getRegistration: async () => reg, addEventListener(t, f) { w.listeners[t] = f; }, startMessages() {} } });
  }
  w.rpc = async (method, p = {}) => {
    if (!method.startsWith('push-')) return {};
    w.calls.push([method, p]);
    if (method === 'push-device-list') {
      const own = w.devices.find((d) => d.endpoint === p.endpoint);
      return { public_key: KEY, devices: w.devices, this_device: own ? own.id : null };
    }
    if (method === 'push-device-add') {
      const old = w.devices.find((d) => d.id === p.replaces);
      const d = Object.assign(old || { id: 'D' + (w.devices.length + 1), events: 'needs_you' }, { name: p.name, endpoint: p.endpoint });
      if (!old) w.devices.push(d);
      return { device: d };
    }
    if (method === 'push-device-remove') { w.devices = w.devices.filter((d) => d.id !== p.id); return { removed: true }; }
    if (method === 'push-test') return { devices: [{ last_error: w.testError || null }] };
    return {};
  };
  window.__rpc = w.rpc;
  const ctx = dom.getInternalVMContext();
  // app.js runs pushUpkeep() at the end, so the fake crowd goes in before it.
  const source = loadClientSource().replace(/^pushUpkeep\(\)/m, 'rpc = window.__rpc; pushUpkeep()');
  assert(source.includes('rpc = window.__rpc'), 'app.js runs pushUpkeep on load');
  vm.runInContext(source + '\n' + loadSettingsSource() + `
;globalThis.__t = { pushUnavailable, pushDeviceName };`, ctx, { filename: 'client.js' });
  w.t = ctx.__t;
  w.count = (m) => w.calls.filter((c) => c[0] === m).length;
  return w;
}

// The tab's real renderer, on a page of its own.
async function openSettings(w) {
  const host = w.window.document.querySelector('#host');
  w.window.CrowSettings.cfg = { notifications: {} };
  w.window.CrowSettingsTabs.notifications(host);
  await settle();
  return host.querySelector('.st-push');
}

async function main() {
  // --- turning it on, in Settings ---
  let w = load();
  await settle();
  assert.strictEqual(w.calls.length, 0, 'a device without push asks crowd nothing on load');
  const box = await openSettings(w);
  const button = (label) => [...box.querySelectorAll('button')].find((b) => b.textContent === label);
  button('Turn on for this device').click();
  await settle();
  assert.deepStrictEqual(w.order, ['ask', 'register /sw.js', 'subscribe'], 'the prompt comes first: iOS needs the tap');
  assert.strictEqual(w.devices.length, 1);
  assert.strictEqual(w.window.localStorage.getItem('crow.push.device'), 'D1');
  assert(box.textContent.includes('iPhone Safari (this device)'), box.textContent);
  assert(!button('Turn on for this device'));

  const pick = box.querySelector('select');
  assert.strictEqual(pick.value, 'needs_you');
  pick.value = 'all';
  pick.dispatchEvent(new w.window.Event('change'));
  await settle();
  assert.deepStrictEqual({ ...w.calls.find((c) => c[0] === 'push-device-set')[1] }, { id: 'D1', events: 'all' });

  button('Test').click();
  await settle();
  assert(box.textContent.includes('Sent to iPhone Safari.'));
  w.testError = 'the push service answered 403';
  button('Test').click();
  await settle();
  assert(box.textContent.includes('Not sent: the push service answered 403'));

  button('Turn off').click();
  await settle();
  assert.strictEqual(w.devices.length, 0);
  assert.strictEqual(w.sub, null);
  assert.strictEqual(w.window.localStorage.getItem('crow.push.device'), null);
  assert(button('Turn on for this device'));

  // --- refused ---
  w.grants = 'denied';
  w.order.length = 0;
  button('Turn on for this device').click();
  await settle();
  assert.deepStrictEqual(w.order, ['ask']);
  assert(box.textContent.includes('Notifications are blocked for Crow'));

  // --- a subscription made for another key is replaced ---
  w.grants = 'granted';
  w.sub = w.newSub();
  w.badKey = true;
  button('Turn on for this device').click();
  await settle();
  assert.strictEqual(w.devices.length, 1);

  // --- upkeep on load ---
  w = load({ stored: 'D1', permission: 'granted' });
  w.devices = [{ id: 'D1', endpoint: 'gone', events: 'all', name: 'x' }];
  await settle();
  assert.strictEqual(w.count('push-device-add'), 1, 'a dropped subscription is made again');
  assert.strictEqual(w.calls.find((c) => c[0] === 'push-device-add')[1].replaces, 'D1');
  assert.strictEqual(w.devices[0].events, 'all');
  assert(!w.order.includes('ask'), 'and never asks');

  w = load({ stored: 'D1', permission: 'granted' });
  w.sub = w.newSub();
  await settle();
  assert.strictEqual(w.count('push-device-add'), 0, 'a device removed elsewhere stays off');
  assert.strictEqual(w.sub, null);
  assert.strictEqual(w.window.localStorage.getItem('crow.push.device'), null);

  // --- a tapped notification moves the open page ---
  w.listeners.message({ data: { type: 'crow-open', hash: '#/reviews' } });
  assert.strictEqual(w.window.location.hash, '#/reviews');
  w.listeners.message({ data: { type: 'crow-open', hash: 'https://evil.example' } });
  assert.strictEqual(w.window.location.hash, '#/reviews');

  // --- where it can't work, it says what to do ---
  w = load({ push: false });
  assert(/Add to Home Screen/.test(w.t.pushUnavailable()));
  w.window.isSecureContext = false;
  assert(/HTTPS/.test(w.t.pushUnavailable()));
  w = load({ push: false, ua: 'Mozilla/5.0 (X11; Linux)' });
  assert(/no push/.test(w.t.pushUnavailable()));

  await serviceWorker();
  console.log('push: ok');
}

async function serviceWorker() {
  const on = {};
  const shown = [];
  const opened = [];
  let pages = [];
  const self = {
    location: { origin: 'https://crow.example' }, skipWaiting() {},
    addEventListener: (t, f) => { on[t] = f; },
    registration: { showNotification: async (title, o) => { shown.push([title, o]); } },
    clients: { matchAll: async () => pages, openWindow: async (u) => { opened.push(u); } },
  };
  vm.runInNewContext(fs.readFileSync(WEB + 'sw.js', 'utf8'), { self, URL });
  assert(!on.fetch, 'no fetch handler: it must never serve a cached page');
  const fire = async (type, e) => { let p; on[type](Object.assign({ waitUntil: (x) => { p = x; } }, e)); await p; };
  await fire('push', { data: { json: () => ({ title: 'T', body: 'B', tag: 'k|agentWaiting', url: '/#/sessions/1' }) } });
  assert.strictEqual(shown[0][0], 'T');
  assert.strictEqual(shown[0][1].tag, 'k|agentWaiting');
  await fire('push', { data: null });
  assert.strictEqual(shown[1][0], 'Crow', 'an unreadable push still shows');

  const click = (url) => fire('notificationclick', { notification: { close() {}, data: { url } } });
  await click('/#/sessions/1');
  assert.deepStrictEqual(opened, ['https://crow.example/#/sessions/1']);
  const log = [];
  const page = (url, extra) => Object.assign({ url, postMessage: (m) => log.push([url, m.hash]), focus: async () => log.push([url, 'focus']) }, extra);
  pages = [page('https://crow.example/terminal.html', { focused: true }), page('https://crow.example/#/a'), page('https://crow.example/#/b', { visibilityState: 'visible' })];
  await click('/#/reviews');
  assert.deepStrictEqual(log, [['https://crow.example/#/b', '#/reviews'], ['https://crow.example/#/b', 'focus']]);
  await click('https://evil.example/');
  assert.strictEqual(opened.length, 1);
}

main().catch((e) => { console.error(e); process.exit(1); });
