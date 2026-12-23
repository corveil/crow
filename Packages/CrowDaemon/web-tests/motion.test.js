// Motion rules for touch devices and prefers-reduced-motion (crow#1922). On an
// iPad, running CSS animations made the UI flicker and drop text. jsdom does not
// evaluate these media queries, so this applies the matching @media blocks of
// the real stylesheets by hand, then reads computed styles.
const { JSDOM } = require('jsdom');
const fs = require('fs');
const path = require('path');

let failures = 0;
function check(name, ok) {
  console.log((ok ? '  ✓ ' : '  ✗ ') + name);
  if (!ok) failures += 1;
}

const WEB = path.join(__dirname, '../Sources/CrowDaemon/Resources/web');
const read = (f) => fs.readFileSync(path.join(WEB, f), 'utf8');
// index.html order: agent-view.css and settings.css load after app.css.
const SHEETS = ['app.css', 'agent-view.css', 'settings.css'];

const BODY = `
  <span class="dot glow pulse" id="working"></span><span class="dot glow" id="idle"></span>
  <span class="pill-dot pulse" id="mgr-working"></span><span class="pill-dot" id="mgr-idle"></span>
  <span class="sdk-pill pulse"><span class="sdk-pill-dot"></span></span>
  <span class="child-chip-plain pulse"><span class="sdk-pill-dot"></span></span>
  <span class="background-badge-dot"></span><span class="skel"></span>
  <div class="statusbar disconnected"><span class="conn-dot"></span></div>
  <div class="agent-thinking-live shimmer"><span class="agent-row-label" id="thinking">Thinking</span></div>
  <span class="agent-working-dot"></span><span class="agent-subagent-dot status-running"></span>
  <span class="conn-cover-dot"></span><span class="wizard-spinner"></span><span class="action-spinner"></span>
  <div class="text-prompt-backdrop"><div class="text-prompt-card"></div></div>
  <div class="settings-backdrop"><div class="settings-modal"></div></div>`;

// `on` lists the media features that match. Other @media blocks are dropped.
// jsdom's cascade ignores !important (the last declaration wins), so the
// important declarations are repeated in a final sheet, where they win as they
// do in a browser.
function page(on) {
  const dom = new JSDOM(`<!doctype html><body>${BODY}</body>`);
  const doc = dom.window.document;
  const important = [];
  const keepImportant = (r) => {
    if (!r.style) return;
    const d = Array.from(r.style).filter((k) => r.style.getPropertyPriority(k) === 'important')
      .map((k) => `${k}: ${r.style.getPropertyValue(k)} !important;`);
    if (d.length) important.push(`${r.selectorText} { ${d.join(' ')} }`);
  };
  for (const f of SHEETS) {
    const src = doc.createElement('style');
    src.textContent = read(f);
    doc.head.appendChild(src);
    const css = Array.from(src.sheet.cssRules).map((r) => {
      if (!r.media) { keepImportant(r); return r.cssText; }
      const hit = r.media.mediaText.split(',').some((q) => on.includes(q.trim()));
      if (hit) Array.from(r.cssRules).forEach(keepImportant);
      return hit ? Array.from(r.cssRules).map((x) => x.cssText).join('\n') : '';
    }).join('\n');
    src.textContent = css;
  }
  const last = doc.createElement('style');
  last.textContent = important.join('\n');
  doc.head.appendChild(last);
  const cs = (n) => dom.window.getComputedStyle(n);
  const animated = Array.from(doc.body.querySelectorAll('*'))
    .filter((n) => { const a = cs(n).animation; return a && !/^none\b/.test(a); });
  return { doc, animated, css: (id) => cs(doc.getElementById(id)) };
}

const TOUCH = ['(any-pointer: coarse)', '(pointer: coarse)'];
const REDUCED = ['(prefers-reduced-motion: reduce)'];
const leaves = 17; // every animated element in BODY

console.log('Desktop without reduced motion keeps its animations:');
{
  const p = page([]);
  check(`all ${leaves} sample elements animate (got ${p.animated.length})`, p.animated.length === leaves);
  check('the Thinking label shimmers', /agent-shimmer/.test(p.css('thinking').animation));
  check('no still ring on a working dot', !/3px/.test(p.css('working').boxShadow || ''));
}

for (const [name, on] of [['Touch device', TOUCH], ['prefers-reduced-motion', REDUCED]]) {
  console.log(`\n${name}: nothing animates, states still differ:`);
  const p = page(on);
  check('no element animates' + p.animated.map((n) => ' ' + n.className).join(','), p.animated.length === 0);
  check('the Thinking label is solid text', !/transparent/.test(p.css('thinking').color)
    && !/gradient/.test(p.css('thinking').background + p.css('thinking').backgroundImage)
    && p.css('thinking').getPropertyValue('background-clip') !== 'text'
    && p.css('thinking').getPropertyValue('-webkit-background-clip') !== 'text');
  check('a working row dot has a ring an idle one lacks',
    /3px/.test(p.css('working').boxShadow) && !/3px/.test(p.css('idle').boxShadow));
  check('so does the Manager pill',
    /3px/.test(p.css('mgr-working').boxShadow) && !/3px/.test(p.css('mgr-idle').boxShadow || ''));
}

console.log('\nThe rules cover elements and pseudo-elements this sample does not list:');
{
  const doc = new JSDOM('<!doctype html><style></style>').window.document;
  const style = doc.querySelector('style');
  style.textContent = read('app.css');
  const blocks = Array.from(style.sheet.cssRules).filter((r) => r.media);
  // jsdom 31 serializes `*::before` as `::before`; 24 keeps the star.
  const has = (query, prop) => blocks.some((b) => b.media.mediaText.split(',').some((q) => q.trim() === query)
    && Array.from(b.cssRules).some((r) => r.selectorText.replace(/\s|\*(?=::)/g, '') === '*,::before,::after'
      && r.style.getPropertyValue(prop) === 'none' && r.style.getPropertyPriority(prop) === 'important'));
  check('animations off on touch', has(TOUCH[0], 'animation'));
  check('animations off with reduced motion', has(REDUCED[0], 'animation'));
  check('transitions off on touch', has(TOUCH[0], 'transition'));
  check('no stylesheet has an !important animation that would win',
    SHEETS.every((f) => !/animation(-name)?:(?!\s*none)[^;}]*!important/.test(read(f))));
}

console.log(failures ? `\n${failures} FAILED` : '\nall passed');
process.exit(failures ? 1 : 0);
