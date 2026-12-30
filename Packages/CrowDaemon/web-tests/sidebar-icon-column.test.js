const fs = require('fs');
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource } = require('./load-client');

// The sidebar's far-right icon column holds the gear and "+", nothing else: the
// notifications bell and the Select-sessions toggle are gone. Runs the REAL
// app.js under jsdom.
const epilogue = `
;globalThis.__t = {
  sidebarIconColumn(){ return sidebarIconColumn(); },
};
`;
const appjs = loadClientSource() + epilogue;

const dom = new JSDOM(
  `<!doctype html><html><body>
     <div id="sidebar"></div><div id="board"></div><div id="header"></div>
   </body></html>`,
  { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' }
);
const { window } = dom;
// What a build that still had the bell left behind.
window.localStorage.setItem('crow.notif.history', '[{"ts":1,"title":"secret"}]');
window.WebSocket = function () {
  return { send() {}, close() {},
    set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
};
window.setInterval = () => 0;
window.setTimeout = () => 0;
window.requestAnimationFrame = () => 0;
const realGet = window.document.getElementById.bind(window.document);
window.document.getElementById = (id) => realGet(id) || window.document.createElement('div');

const ctx = dom.getInternalVMContext();
try { vm.runInContext(appjs, ctx, { filename: 'app.js' }); }
catch (e) { console.log('[load warn]', e.message); }
const T = ctx.__t;
if (!T) { console.log('FATAL: epilogue did not run (app.js threw before it)'); process.exit(2); }

let pass = 0, fail = 0;
const check = (name, cond) => { if (cond) { pass++; console.log('  ✓ ' + name); } else { fail++; console.log('  ✗ ' + name); } };

console.log('\nThe icon column:');
const buttons = [...T.sidebarIconColumn().children];
check('is the gear and +', buttons.map((b) => b.getAttribute('aria-label')).join() === 'Settings,New');
check('boot drops the notification history an older build stored',
  window.localStorage.getItem('crow.notif.history') === null);

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
