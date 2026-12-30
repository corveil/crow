'use strict';
const assert = require('assert');
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource, loadSettingsSource } = require('./load-client');

// Webhooks for finished sessions (ADR 0054): Settings → Notifications →
// Webhooks and a session's menu, through the real client scripts.
const settle = async () => { for (let i = 0; i < 30; i++) await new Promise((r) => setImmediate(r)); };

function load() {
  const dom = new JSDOM('<!doctype html><html><body><div id="host"></div></body></html>',
    { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' });
  const { window } = dom;
  window.WebSocket = function () {
    return { send() {}, close() {}, set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
  };
  window.setInterval = () => 0;
  window.setTimeout = () => 1;
  window.requestAnimationFrame = () => 0;
  window.matchMedia = () => ({ matches: false, addListener() {}, addEventListener() {} });
  const realGet = window.document.getElementById.bind(window.document);
  window.document.getElementById = (id) => realGet(id) || window.document.createElement('div');
  const w = { window, calls: [], refuse: null, state: {
    enabled: false, webhooks: [], routes: { default: null, workspaces: {}, repos: {}, sessions: {} },
    resolved: { webhook: null, from: null } } };
  window.__rpc = async (method, p = {}) => {
    if (!method.startsWith('webhook-')) return {};
    if (method === 'webhook-list') return JSON.parse(JSON.stringify(w.state));
    w.calls.push([method, JSON.parse(JSON.stringify(p))]);
    if (w.refuse) throw new Error(w.refuse);
    if (method === 'webhook-set') w.state.webhooks.push({ name: p.name, host: 'x.example', format: 'json', last_error: null });
    if (method === 'webhook-route' && p.default) w.state.routes.default = p.to;
    if (method === 'webhook-test') return { sent: false, error: 'the webhook answered 500' };
    return {};
  };
  const ctx = dom.getInternalVMContext();
  vm.runInContext(loadClientSource() + '\n' + loadSettingsSource() + `
;rpc = window.__rpc; globalThis.__t = { webhooksOnFlags, sessionMenuItems };`, ctx, { filename: 'client.js' });
  w.t = ctx.__t;
  return w;
}

async function main() {
  const w = load();
  const doc = w.window.document;
  w.window.CrowSettings.cfg = { notifications: {}, workspaces: [{ name: 'corveil' }] };
  w.window.CrowSettingsTabs.notifications(doc.querySelector('#host'));
  await settle();
  const box = doc.querySelector('.st-webhooks');
  const button = (label) => [...box.querySelectorAll('button')].find((b) => b.textContent === label);
  const field = (label) => box.querySelector('[aria-label="' + label + '"]');
  assert(box.textContent.includes('session.webhooks'), 'says the trial is off');
  assert(!field('Default webhook'), 'nothing to choose from yet');
  assert.strictEqual(field('Webhook address').type, 'password');

  // A refusal keeps what was typed.
  field('Name, such as team-slack').value = 'bot';
  field('Webhook address').value = 'https://x.example/secret';
  field('Header name, if it needs one').value = 'Authorization';
  field('Header value').value = 'Bearer t';
  w.refuse = 'adding or changing a webhook is local-only';
  button('Save webhook').click();
  await settle();
  assert(box.textContent.includes('local-only'));
  assert.strictEqual(field('Webhook address').value, 'https://x.example/secret');
  w.refuse = null;
  button('Save webhook').click();
  await settle();
  assert.deepStrictEqual(w.calls[1], ['webhook-set',
    { name: 'bot', url: 'https://x.example/secret', headers: { Authorization: 'Bearer t' } }]);
  assert.strictEqual(field('Webhook address').value, '', 'the address leaves the page once saved');

  const choose = async (label, value) => {
    const pick = field(label);
    pick.value = value;
    pick.dispatchEvent(new w.window.Event('change'));
    await settle();
  };
  await choose('Default webhook', 'bot');
  assert.deepStrictEqual(w.calls.at(-1), ['webhook-route', { default: true, to: 'bot' }]);
  assert.strictEqual(field('Default webhook').value, 'bot');
  assert(![...field('Default webhook').options].some((o) => o.value === 'off'));
  w.refuse = 'no';
  await choose('Webhook for workspace corveil', 'off');
  assert.deepStrictEqual(w.calls.at(-1), ['webhook-route', { workspace: 'corveil', to: 'off' }]);
  assert.strictEqual(field('Webhook for workspace corveil').value, 'inherit', 'a refused choice goes back');
  w.refuse = null;
  field('owner/repo').value = ' corveil/crow ';
  button('Add repo').click();
  await settle();
  assert.deepStrictEqual(w.calls.at(-1), ['webhook-route', { repo: 'corveil/crow', to: 'bot' }]);
  button('Test').click();
  await settle();
  assert(box.textContent.includes('Not sent: the webhook answered 500'));

  // A session's menu has it only while the trial is on.
  const s = { id: 'abc', name: 'crow-1', kind: 'work', status: 'active', links: [] };
  const item = () => w.t.sessionMenuItems(s).find((i) => i.label === 'Webhook…');
  assert(!item());
  w.t.webhooksOnFlags({ 'session.webhooks': true });
  w.state.routes.sessions = { ABC: 'bot' };
  w.state.resolved = { webhook: 'bot', from: 'session' };
  item().action();
  await settle();
  const dialog = doc.querySelector('.webhook-dialog');
  assert(dialog.textContent.includes('Its replies go to bot, set by this session.'));
  assert.strictEqual(dialog.querySelector('select').value, 'bot');
  dialog.querySelector('select').value = 'inherit';
  doc.querySelector('.modal-dialog-backdrop .primary').click();
  await settle();
  assert.deepStrictEqual(w.calls.at(-1), ['webhook-route', { session_id: 'abc', to: 'inherit' }]);
  console.log('webhooks: ok');
}

main().catch((e) => { console.error(e); process.exit(1); });
