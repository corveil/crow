// Playwright harness for the crow-release skill (CROW-1724): read-only checks of public pages (tier 2)
// and, with a saved sign-in, of logged-in pages (tier 6, CROW-1776).
//
//   PLAYWRIGHT_PATH=<clone>/ui/node_modules/playwright node <D>/pw/checks.cjs
//   const H = require('<devRoot>/.claude/skills/crow-release/scripts/pw_harness.cjs');
//   (async () => {
//     const { browser, run, newCtx, gaEvents, noHScroll, finish } = await H.start('<D>/pw');
//     const { ctx, net } = await newCtx({ viewport: { width: 360, height: 800 } });
//     const page = await ctx.newPage();
//     await page.goto('https://docs.example.com/', { waitUntil: 'networkidle' });
//     await run('docs-mobile', 'No sideways scroll at 360px', async () => {
//       const { sw, w } = await noHScroll(page); return { ok: sw <= w, detail: `scrollWidth=${sw} width=${w}` };
//     });
//     await finish();   // writes results.json, closes the browser
//   })();
//
// Signed in (tier 6): start with the run folder, then ask for an identity that `T sign-in` saved:
//
//   const H = await require(harness).start('<D>/pw/ui', { run: '<D>' });
//   const s = await H.newCtx({ identity: 'member' });
//   if (!s.ok) { /* s.waiting = {verdict: 'open', waiting_on: 'operator', next: 'run `T sign-in …`'}:
//                   record that on every case of this identity; it is not a fail */ }
//   else { const page = await s.ctx.newPage(); /* s.me = {email, role, …} from the identity URL */ }
//
// newCtx({identity}) loads <D>/state/auth/{identity}.json and reads the identity URL
// (release.json sign_in.identity_url) before anything else: a missing, expired or swapped sign-in
// comes back as `waiting`, never as a thrown error.
//
// Safety: every non-GET request is answered locally with 204 and never sent (so forms, sign-ups and
// chat endpoints are not hit); Google Analytics collect calls are recorded, then aborted, so nothing
// reaches prod analytics; the clipboard is stubbed and readable via window.__clip.
// The one way past the intercept is newCtx({ allowWrites: { case: '<id>' } }), for a case with a
// `prod-write` check that the operator approved (D/card.json, or D/approvals.md for a release with no
// record); it needs { run } in start().
// Playwright comes from PLAYWRIGHT_PATH: the product profile says where the product repo keeps it
// (for example <clone>/ui/node_modules/playwright). Nothing is installed by this file.
// Needs dangerouslyDisableSandbox (Chromium's mach ports are denied in the sandbox).
// Debounced analytics events can take >10 s to fire; wait for them. Re-check every FAIL by screenshot
// before recording it: the reference pass had 3 selector false fails.
//
// As a command, called by tests.sh (never print a saved state: it is a live session):
//
//   node pw_harness.cjs sign-in --state F --url U --identity-url U --fields JSON [--wait S]
//       open a HEADED Chromium at U, wait until the operator has signed in (the identity URL
//       answers 200 with an email), save the context's storageState to F (mode 600, cookies and
//       storage of the app's host only), read the identity URL again with only that file, and
//       print {status, me}. The agent never types credentials.
//   node pw_harness.cjs loopback-probe --port P --path /rt-probe/NONCE [--windows a,b] --wait S --out F
//       serve 127.0.0.1:P until a browser opens that exact path, or with --windows until each
//       window has opened {path}/{label} (or S seconds pass); write F, print {status, reached,
//       windows: {label: bool}, hits}. No Playwright needed.
const fs = require('fs');
const path = require('path');

const sleep = ms => new Promise(r => setTimeout(r, ms));

let playwright = null;
function pw() {
  if (playwright) return playwright;
  const PW = process.env.PLAYWRIGHT_PATH;
  if (!PW) throw new Error('set PLAYWRIGHT_PATH to the product repo\'s playwright package (see the product profile)');
  playwright = require(PW);
  return playwright;
}

// pick({user: {email: 'a'}}, 'user.email') → 'a'
const pick = (obj, p) => String(p || '').split('.').filter(Boolean).reduce((o, k) => (o == null ? undefined : o[k]), obj);

// Reads the identity URL with the context's cookies. → {ok, me} or {ok: false, reason}
async function whoami(ctx, identityUrl, fields) {
  let res;
  try {
    res = await ctx.request.get(identityUrl, { failOnStatusCode: false, maxRedirects: 0, timeout: 15000 });
  } catch (e) {
    return { ok: false, reason: 'the identity URL could not be read: ' + String(e.message || e).split('\n')[0] };
  }
  const status = res.status();
  if (status !== 200) return { ok: false, reason: `the identity URL answered ${status}` };
  let body;
  try { body = await res.json(); } catch (e) { return { ok: false, reason: 'the identity URL did not answer JSON' }; }
  const me = {};
  for (const [k, p] of Object.entries(fields || {})) {
    const v = pick(body, p);
    if (v !== undefined && v !== null && typeof v !== 'object') me[k] = String(v);
  }
  if (!me.email) return { ok: false, reason: 'the identity URL names no email' };
  return { ok: true, me };
}

function readJSON(file) {
  return JSON.parse(fs.readFileSync(file, 'utf8'));
}

function signInStep(run, identity) {
  return `run \`bash .claude/skills/crow-release/tests.sh sign-in --dir ${run} --identity ${identity}\` and sign in as ${identity} in the window it opens`;
}

// A prod-write opt-out needs the case to have a prod-write check and the operator's prod-write line.
function checkWriteApproval(run, caseId) {
  if (!run) throw new Error('allowWrites needs start(outDir, { run: D })');
  if (!caseId) throw new Error('allowWrites needs { case: <case id> }');
  const casesDir = path.join(run, 'cases');
  let found = null;
  for (const f of fs.existsSync(casesDir) ? fs.readdirSync(casesDir) : []) {
    if (!f.endsWith('.json')) continue;
    let doc;
    try { doc = readJSON(path.join(casesDir, f)); } catch (e) { continue; }
    const list = Array.isArray(doc) ? doc : (doc && Array.isArray(doc.cases) ? doc.cases : []);
    for (const c of list) if (c && c.id === caseId) found = c;
  }
  if (!found) throw new Error(`allowWrites: no case ${caseId} in ${casesDir}`);
  if (!(found.checks || []).some(k => k && k.needs === 'prod-write')) {
    throw new Error(`allowWrites: case ${caseId} has no prod-write check`);
  }
  // What the operator approved on the release's card, as `tests.sh card` last read it.
  let card = null;
  try { card = readJSON(path.join(run, 'card.json')); } catch (e) { /* no card: the chat list below */ }
  if (card) {
    if (!Array.isArray(card.may_run) || !card.may_run.includes(caseId)) {
      throw new Error(`allowWrites: ${caseId} is not approved on the release's card (tests.sh card lists what may run)`);
    }
    return;
  }
  // Crow has a record of this release, so its card is where the approval is given.
  let record = null;
  try { record = readJSON(path.join(run, 'record.json')); } catch (e) { /* a folder from before the card */ }
  if (record && record.planned !== false) throw new Error(`allowWrites: run tests.sh card first: ${caseId} is approved on the release's card`);
  // A release Crow has no record of: the operator's answers in approvals.md.
  const approvals = path.join(run, 'approvals.md');
  const lines = fs.existsSync(approvals) ? fs.readFileSync(approvals, 'utf8').split('\n') : [];
  const ok = lines.some(l => {
    const m = /^\s*(?:[-*]\s*)?prod[- ]?writes?\b[^:]*:\s*(.*)$/i.exec(l);
    return m && m[1].trim() && !/^(no|none|denied|not approved|declined)\b/i.test(m[1].trim());
  });
  if (!ok) throw new Error(`allowWrites: ${approvals} has no approved prod-write line`);
}

async function start(outDir, opts = {}) {
  const { chromium } = pw();
  const runDir = opts.run || '';
  const shots = path.join(outDir, 'shots');
  fs.mkdirSync(shots, { recursive: true });
  const results = {};
  const add = (id, check, ok, detail = '') => {
    (results[id] ||= []).push({ check, ok, detail: String(detail).slice(0, 400) });
    console.log(`${ok ? 'PASS' : 'FAIL'} [${id}] ${check}${detail ? ' :: ' + String(detail).slice(0, 200) : ''}`);
  };
  const run = async (id, check, fn) => {
    try { const r = await fn(); add(id, check, r === undefined ? true : !!r.ok, r && r.detail); }
    catch (e) { add(id, check, false, 'error: ' + e.message.split('\n')[0]); }
  };
  const browser = await chromium.launch();

  function signInConfig() {
    if (!runDir) throw new Error('newCtx({identity}) needs start(outDir, { run: D })');
    const rel = readJSON(path.join(runDir, 'release.json'));
    const si = rel.sign_in || {};
    if (!si.identity_url) throw new Error('release.json has no sign_in.identity_url (the profile\'s identity URL)');
    return { identityUrl: si.identity_url, fields: si.fields || { email: 'email' }, identities: rel.identities || {} };
  }

  async function newCtx(opts = {}) {
    const { identity, allowWrites, ...ctxOpts } = opts;
    let cfg = null;
    const waiting = reason => ({
      ok: false, identity, reason,
      waiting: { verdict: 'open', changed: false, waiting_on: 'operator', next: signInStep(runDir, identity) },
    });
    if (identity) {
      cfg = signInConfig();
      const state = path.join(runDir, 'state', 'auth', identity + '.json');
      if (!fs.existsSync(state)) return waiting(`no saved sign-in for ${identity}`);
      ctxOpts.storageState = state;
    }
    if (allowWrites) checkWriteApproval(runDir, allowWrites.case);
    const ctx = await browser.newContext({ viewport: { width: 1280, height: 900 }, ...ctxOpts });
    let me = null;
    if (identity) {
      // Re-check who this state is before any page is opened: an expired session must not be
      // read as a page that "hides" something.
      const r = await whoami(ctx, cfg.identityUrl, cfg.fields);
      const rec = cfg.identities[identity] || {};
      const want = rec.email;
      // The recorded org too: a still-valid session switched to another org must not be read as
      // this identity's view.
      const wantOrg = rec.org_id;
      let why = '';
      if (!r.ok) why = `the ${identity} sign-in has expired (${r.reason})`;
      else if (want && r.me.email.toLowerCase() !== String(want).toLowerCase()) why = `the saved ${identity} sign-in is ${r.me.email}, not ${want}`;
      else if (wantOrg && r.me.org_id && r.me.org_id !== String(wantOrg)) why = `the saved ${identity} sign-in is in org ${r.me.org_id}, not the recorded ${wantOrg}`;
      if (why) { await ctx.close(); return waiting(why); }
      me = r.me;
    }
    const net = [];
    await ctx.addInitScript(() => {
      window.__clip = [];
      const w = t => { window.__clip.push(String(t)); return Promise.resolve(); };
      try { Object.defineProperty(navigator, 'clipboard', { value: { writeText: w, write: async () => {}, readText: async () => window.__clip.at(-1) || '' }, configurable: true }); } catch (e) {}
    });
    await ctx.route('**/*', async route => {
      const req = route.request();
      const url = req.url();
      const rec = { url, method: req.method(), body: req.postData() || '', t: Date.now() };
      net.push(rec);
      if (/google-analytics\.com\/(g\/)?collect|analytics\.google\.com\/g\/collect|\/collect\?v=2/.test(url)) return route.abort();
      if (!['GET', 'HEAD', 'OPTIONS'].includes(req.method())) {
        if (allowWrites) { rec.sent = true; return route.continue(); }
        rec.intercepted = true; return route.fulfill({ status: 204, body: '' });
      }
      return route.continue();
    });
    return { ok: true, ctx, net, me, identity: identity || '' };
  }
  const gaEvents = net => net.filter(r => /collect/.test(r.url) && /google/.test(r.url)).flatMap(r => {
    const base = new URLSearchParams(r.url.split('?')[1] || '');
    const lines = r.body.split('\n').filter(Boolean);
    if (!lines.length) return [{ en: base.get('en'), raw: r.url }];
    return lines.map(l => { const p = new URLSearchParams(l); return { en: p.get('en') || base.get('en'), raw: l + ' ' + r.url }; });
  });
  const noHScroll = page => page.evaluate(() => ({ sw: document.documentElement.scrollWidth, w: window.innerWidth }));
  const shot = (page, name) => page.screenshot({ path: path.join(shots, name + '.png'), fullPage: false });
  async function finish() {
    fs.writeFileSync(path.join(outDir, 'results.json'), JSON.stringify(results, null, 1));
    await browser.close();
  }
  return { browser, run, add, newCtx, gaEvents, noHScroll, shot, sleep, finish, results };
}

// ---------------------------------------------------------------------------
// Command mode.

function out(obj) { process.stdout.write(JSON.stringify(obj) + '\n'); }
function fail(step, message, code = 1) { out({ status: 'error', step, message }); process.exit(code); }

function args(argv) {
  const a = {};
  for (let i = 0; i < argv.length; i++) {
    if (!argv[i].startsWith('--')) fail('parse_args', `unexpected argument: ${argv[i]}`, 2);
    a[argv[i].slice(2)] = argv[i + 1];
    i++;
  }
  return a;
}

// Keep only the app's own cookies and storage: an SSO provider's session (signed in on the way)
// stays out of the file.
function appOnly(state, url) {
  const host = new URL(url).hostname;
  const ours = d => { d = String(d || '').replace(/^\./, ''); return d === host || host.endsWith('.' + d); };
  return {
    cookies: (state.cookies || []).filter(c => ours(c.domain)),
    origins: (state.origins || []).filter(o => { try { return new URL(o.origin).hostname === host; } catch (e) { return false; } }),
  };
}

function writePrivate(file, text) {
  fs.mkdirSync(path.dirname(file), { recursive: true, mode: 0o700 });
  fs.chmodSync(path.dirname(file), 0o700);
  const tmp = `${file}.tmp-${process.pid}`;
  fs.writeFileSync(tmp, text, { mode: 0o600 });
  fs.chmodSync(tmp, 0o600);
  fs.renameSync(tmp, file);
}

async function signInMain(a) {
  for (const k of ['state', 'url', 'identity-url', 'fields']) if (!a[k]) fail('parse_args', `sign-in needs --${k}`, 2);
  let fields;
  try { fields = JSON.parse(a.fields); } catch (e) { fail('parse_args', '--fields must be a JSON object', 2); }
  if (!fields || typeof fields !== 'object' || !fields.email) fail('parse_args', '--fields must name an email path', 2);
  const wait = Number(a.wait || 600);
  if (!(wait > 0)) fail('parse_args', '--wait must be a positive number of seconds', 2);
  const { chromium } = pw();
  // Headed, on this machine: the operator signs in here, so any loopback callback lands here too.
  const browser = await chromium.launch({ headless: false });
  let closed = false;
  browser.on('disconnected', () => { closed = true; });
  const ctx = await browser.newContext({ viewport: null });
  const page = await ctx.newPage();
  page.on('close', () => { closed = true; });
  await page.goto(a.url).catch(() => {});
  const deadline = Date.now() + wait * 1000;
  let signedIn = false;
  while (Date.now() < deadline && !closed) {
    const r = await whoami(ctx, a['identity-url'], fields);
    if (r.ok) { signedIn = true; break; }
    await sleep(2000);
  }
  if (!signedIn) {
    await browser.close().catch(() => {});
    fail('sign-in', closed ? 'the sign-in window was closed before the sign-in finished' : `nobody signed in within ${wait} s`);
  }
  let state;
  try { state = appOnly(await ctx.storageState(), a['identity-url']); }
  catch (e) { await browser.close().catch(() => {}); fail('sign-in', 'could not read the signed-in state: ' + String(e.message || e).split('\n')[0]); }
  writePrivate(a.state, JSON.stringify(state));
  // Prove the file alone is a working sign-in.
  const check = await browser.newContext({ storageState: a.state });
  const r = await whoami(check, a['identity-url'], fields);
  await browser.close().catch(() => {});
  if (!r.ok) {
    fs.rmSync(a.state, { force: true });
    fail('sign-in', 'the saved sign-in does not reach the identity URL: ' + r.reason);
  }
  out({ status: 'ok', me: r.me });
}

async function loopbackMain(a) {
  const http = require('http');
  const port = Number(a.port);
  const want = a.path || '';
  const wait = Number(a.wait || 300);
  // One label per browser window under test: each opens {path}/{label}, and the probe serves until
  // every label has been seen (or the wait ends), so a second window never finds the port closed.
  const labels = String(a.windows || '').split(',').map(x => x.trim()).filter(Boolean);
  if (!(port > 0 && port < 65536 && port === Math.floor(port))) fail('parse_args', '--port must be a port number', 2);
  if (!/^\/rt-probe\/[A-Za-z0-9]+$/.test(want)) fail('parse_args', '--path must be /rt-probe/{nonce}', 2);
  if (!(wait > 0)) fail('parse_args', '--wait must be a positive number of seconds', 2);
  if (!labels.every(l => /^[a-z0-9-]{1,40}$/.test(l))) fail('parse_args', '--windows must be a comma list of short labels', 2);
  if (!a.out) fail('parse_args', 'loopback-probe needs --out', 2);
  const expected = labels.length ? labels : [''];
  const hits = [];
  const seen = new Set();
  const report = () => {
    const windows = Object.fromEntries(expected.map(l => [l || 'browser', seen.has(l)]));
    return { status: 'ok', reached: expected.every(l => seen.has(l)), windows, hits, at: new Date().toISOString() };
  };
  const finishWith = (obj, code) => {
    fs.writeFileSync(a.out, JSON.stringify(obj, null, 1) + '\n');
    out(obj);
    process.exit(code);
  };
  const server = http.createServer((req, res) => {
    const label = req.url === want ? '' : (req.url.startsWith(want + '/') ? req.url.slice(want.length + 1) : null);
    if (req.method === 'GET' && label !== null && expected.includes(label)) {
      res.writeHead(200, { 'content-type': 'text/html; charset=utf-8', 'cache-control': 'no-store' });
      res.end('<!doctype html><title>release test: loopback reached</title><h1>Reached</h1><p>This browser reached 127.0.0.1 on the lead session\'s machine.</p>');
      if (!seen.has(label)) {
        seen.add(label);
        hits.push({ window: label || 'browser', at: new Date().toISOString(), user_agent: String(req.headers['user-agent'] || '').slice(0, 300) });
      }
      if (expected.every(l => seen.has(l))) { server.close(); finishWith(report(), 0); }
      return;
    }
    res.writeHead(404, { 'content-type': 'text/plain' });
    res.end('not here\n');
  });
  server.on('error', e => fail('loopback-probe', `cannot listen on 127.0.0.1:${port}: ${e.code || e.message}`, 2));
  server.listen(port, '127.0.0.1');
  setTimeout(() => {
    server.close();
    finishWith({ ...report(), waited: wait }, 1);
  }, wait * 1000);
}

if (require.main === module) {
  const [cmd, ...rest] = process.argv.slice(2);
  const a = args(rest);
  const main = { 'sign-in': signInMain, 'loopback-probe': loopbackMain }[cmd];
  if (!main) fail('parse_args', `unknown command: ${cmd || ''} (expected sign-in or loopback-probe)`, 2);
  main(a).catch(e => fail(cmd, String(e && e.message || e).split('\n')[0]));
}

module.exports = { start, sleep, whoami };
