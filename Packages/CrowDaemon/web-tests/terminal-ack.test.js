const fs = require('fs');
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource } = require('./load-client');

// The page tells crowd how much terminal output has arrived (`ack`), so crowd
// can hold back what a slow link can't carry yet and drop it on Ctrl-C. Runs the
// real connectTerminalWs against a fake socket.
const epilogue = `
;globalThis.__t = {
  connectTerminalWs,
  set term(v){ term = v; },
  set activeTerminal(v){ activeTerminal = v; },
  set terminalDetached(v){ terminalDetached = v; },
  TERM_ACK_BYTES,
};
`;
const dom = new JSDOM('<!doctype html><html><body><div id="terminal"></div></body></html>',
  { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' });
const { window } = dom;
const sockets = [];
window.WebSocket = function (url) {
  this.readyState = 1; this.sent = [];
  if (/\/terminal/.test(url)) sockets.push(this);
};
window.WebSocket.OPEN = 1;
window.WebSocket.prototype.send = function (d) { this.sent.push(typeof d === 'string' ? JSON.parse(d) : d); };
window.WebSocket.prototype.close = function () { this.readyState = 3; };
window.TextEncoder = TextEncoder;
window.setInterval = () => 0;
window.setTimeout = () => 0;
window.requestAnimationFrame = () => 0;
const realGet = window.document.getElementById.bind(window.document);
window.document.getElementById = (id) => realGet(id) || window.document.createElement('div');
const ctx = dom.getInternalVMContext();
try { vm.runInContext(loadClientSource() + epilogue, ctx, { filename: 'app.js' }); }
catch (e) { console.log('[load warn]', e.message); }
const T = ctx.__t;
if (!T) { console.log('FATAL: epilogue did not run (app.js threw before it)'); process.exit(2); }

let pass = 0, fail = 0;
const check = (name, cond) => { if (cond) { pass++; console.log('  ✓ ' + name); } else { fail++; console.log('  ✗ ' + name); } };
const ab = (n) => new window.ArrayBuffer(n);
const acks = (ws) => ws.sent.filter((m) => m.type === 'ack').map((m) => m.bytes);

// A terminal that never gets round to drawing, as in a hidden tab.
T.term = { rows: 40, cols: 120, buffer: { active: { baseY: 0, viewportY: 0, cursorY: 0 } }, write() {} };
T.activeTerminal = { id: 't1', window: 1, agent_surface: false };
T.connectTerminalWs();
const first = sockets[0];
first.onopen();
check('the page says that it acks before it asks for the window',
  first.sent[0].type === 'ack' && first.sent[0].bytes === 0 && first.sent.some((m) => m.type === 'select-window'));
first.sent.length = 0;
first.onmessage({ data: ab(T.TERM_ACK_BYTES - 1) });
check('typing is not acked key by key', acks(first).length === 0);
first.onmessage({ data: ab(1) });
check('enough output is, before it is drawn', acks(first).join() === String(T.TERM_ACK_BYTES));
first.onmessage({ data: ab(3000000) });
check('each ack is the total so far', acks(first)[1] === T.TERM_ACK_BYTES + 3000000);
first.onmessage({ data: '[crow] terminal connection limit reached' });
check('a text message counts for nothing', acks(first).length === 2);
T.terminalDetached = true;
first.onmessage({ data: ab(5000) });
check('output for a session without a terminal still counts', acks(first)[2] === T.TERM_ACK_BYTES + 3005000);
T.terminalDetached = false;
T.activeTerminal = { id: 't2', window: 2, agent_surface: true };
first.onmessage({ data: ab(5000) });
check('so does an agent\'s: crowd decides what it means', acks(first).length === 4);

T.connectTerminalWs();
const second = sockets[1];
second.onmessage({ data: ab(5000) });
check('a new socket counts from zero', acks(second).join() === '5000');
second.readyState = 3;
second.onmessage({ data: ab(5000) });
check('a closed socket is not written to', acks(second).length === 1);

// crowd never waits for less than its smallest window, so the page has to ack sooner.
const outbox = fs.readFileSync(require('path').join(__dirname, '../Sources/CrowDaemon/TerminalOutbox.swift'), 'utf8');
const kb = outbox.match(/minWindow = (\d+) \* 1024/);
check('the ack comes well within crowd\'s smallest window', !!kb && T.TERM_ACK_BYTES * 4 <= Number(kb[1]) * 1024);

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
