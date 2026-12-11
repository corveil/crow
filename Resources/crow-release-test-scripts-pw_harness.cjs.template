// Playwright harness for read-only checks of public pages (marketing site, docs, public app pages).
// Part of /crow-release-test (CROW-1724), tier 2.
//
//   PLAYWRIGHT_PATH=<clone>/ui/node_modules/playwright node <D>/pw/checks.cjs
//   const H = require('<devRoot>/.claude/skills/crow-release-test/scripts/pw_harness.cjs');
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
// Safety: every non-GET request is answered locally with 204 and never sent (so forms, sign-ups and
// chat endpoints are not hit); Google Analytics collect calls are recorded, then aborted, so nothing
// reaches prod analytics; the clipboard is stubbed and readable via window.__clip.
// Playwright comes from PLAYWRIGHT_PATH: the product profile says where the product repo keeps it
// (for example <clone>/ui/node_modules/playwright). Nothing is installed by this file.
// Needs dangerouslyDisableSandbox (Chromium's mach ports are denied in the sandbox).
// Debounced analytics events can take >10 s to fire; wait for them. Re-check every FAIL by screenshot
// before recording it: the reference pass had 3 selector false fails.
const fs = require('fs');
const path = require('path');
const PW = process.env.PLAYWRIGHT_PATH;
if (!PW) throw new Error('set PLAYWRIGHT_PATH to the product repo\'s playwright package (see the product profile)');
const { chromium } = require(PW);

const sleep = ms => new Promise(r => setTimeout(r, ms));

async function start(outDir) {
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
  async function newCtx(opts = {}) {
    const ctx = await browser.newContext({ viewport: { width: 1280, height: 900 }, ...opts });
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
      if (!['GET', 'HEAD', 'OPTIONS'].includes(req.method())) { rec.intercepted = true; return route.fulfill({ status: 204, body: '' }); }
      return route.continue();
    });
    return { ctx, net };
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

module.exports = { start, sleep };
