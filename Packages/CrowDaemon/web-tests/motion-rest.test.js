// The switch that stops the page drawing while nobody is using the window
// (motion.js), and the particle marks that follow it (brand-particles.js).
// Runs the REAL classic client under jsdom with a manual clock, timers and
// frames. jsdom has no Web Animations, so `document.getAnimations()` returns
// fakes that record pause() and play(); real browsers were checked by hand.
const vm = require('vm');
const fs = require('fs');
const { JSDOM } = require('jsdom');
const { WEB, loadClientSource } = require('./load-client');

const source = loadClientSource();
let pass = 0, fail = 0;
const check = (name, ok) => { if (ok) pass++; else fail++; console.log((ok ? '  ✓ ' : '  ✗ ') + name); };

function boot({ focused = true, hidden = false } = {}) {
  const dom = new JSDOM(`<!doctype html><html><body><div id="sidebar"></div><div id="dot"></div><div id="other"></div>
    <div id="conn-cover-brand" class="brand-mark" data-brand-mode="pulse"></div>
    <div id="empty-brand" class="brand-mark"><img src="/brand.svg" alt=""></div></body></html>`,
  { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' });
  const { window } = dom;
  const doc = window.document;
  const s = { now: 1000, focused, hidden, anims: [], frames: [], timers: [], uniforms: [], draws: 0 };
  window.performance.now = () => s.now;
  doc.hasFocus = () => s.focused;
  Object.defineProperty(doc, 'visibilityState', { configurable: true, get: () => (s.hidden ? 'hidden' : 'visible') });
  doc.getAnimations = () => s.anims.slice();
  window.Element.prototype.getAnimations = function () { return s.anims.filter((a) => this.contains(a.effect.target)); };
  let id = 0;
  window.setTimeout = (fn, ms) => { s.timers.push({ id: ++id, fn, at: s.now + (ms || 0) }); return id; };
  window.setInterval = (fn, every) => { s.timers.push({ id: ++id, fn, every, at: s.now + every }); return id; };
  window.clearTimeout = window.clearInterval = (n) => { s.timers = s.timers.filter((t) => t.id !== n); };
  window.requestAnimationFrame = (fn) => { s.frames.push(fn); return s.frames.length; };
  window.matchMedia = () => ({ matches: false, addEventListener() {} });
  window.WebSocket = function () { return { send() {}, close() {} }; };
  for (const k of ['clientWidth', 'clientHeight']) Object.defineProperty(window.HTMLElement.prototype, k, { get: () => 120 });
  window.WebGLRenderingContext = function () {};
  const gl = new Proxy({}, { get: (_, k) => {
    if (typeof k !== 'string') return undefined;
    if (/^[A-Z0-9_]+$/.test(k)) return 1;
    if (k === 'getUniformLocation') return (_p, name) => name;
    if (k === 'uniform1f') return (name, v) => s.uniforms.push([name, v]);
    if (k === 'drawArrays') return () => { s.draws++; };
    return () => ({});
  } });
  window.HTMLCanvasElement.prototype.getContext = (type) => (type === 'webgl' ? gl : null);
  const realGet = doc.getElementById.bind(doc);
  doc.getElementById = (n) => realGet(n) || doc.createElement('div');
  const ctx = dom.getInternalVMContext();
  vm.runInContext(source, ctx, { filename: 'client.js' });

  const advance = (ms) => {
    const end = s.now + ms;
    for (;;) {
      const due = s.timers.filter((t) => t.at <= end).sort((a, b) => a.at - b.at)[0];
      if (!due) break;
      s.now = Math.max(s.now, due.at);
      if (due.every) due.at += due.every; else s.timers = s.timers.filter((t) => t !== due);
      due.fn();
    }
    s.now = end;
  };
  const fire = (target, type) => target.dispatchEvent(new window.Event(type, { bubbles: true }));
  const anim = (node, { iterations = Infinity, at = 0, name = 'crow-pulse', pseudo = null } = {}) => {
    const a = {
      animationName: name, playState: 'running', currentTime: at, calls: [],
      effect: { target: node, pseudoElement: pseudo,
        getComputedTiming: () => ({ iterations, delay: 0, duration: 1500, currentIteration: Math.floor(a.currentTime / 1500) }) },
      pause() { a.playState = 'paused'; a.calls.push('pause'); },
      play() { a.playState = 'running'; a.calls.push('play'); },
    };
    s.anims.push(a);
    return a;
  };
  const cycle = (a, type = 'animationiteration') => {
    const e = new window.Event(type, { bubbles: true });
    e.animationName = a.animationName;
    e.pseudoElement = a.effect.pseudoElement || '';
    a.effect.target.dispatchEvent(e);
  };
  // Run one frame, `ms` later.
  const frame = (ms = 16) => { s.now += ms; const fs2 = s.frames.splice(0); fs2.forEach((f) => f(s.now)); return fs2.length; };
  return { window, doc, s, brand: window.crowBrand, advance, fire, anim, cycle, frame,
    blur() { s.focused = false; fire(window, 'blur'); }, focus() { s.focused = true; fire(window, 'focus'); },
    rests: () => window.crowMotion.resting() };
}

console.log('When motion rests and wakes:');
{
  const b = boot();
  check('a freshly loaded page moves', !b.rests());
  b.advance(29000);
  check('still moving after 29 s with no input', !b.rests());
  b.fire(b.window, 'pointermove');
  b.advance(29000);
  check('input restarts the 30 s', !b.rests());
  b.advance(6000);
  check('rests about 30 s after the last input', b.rests() && b.doc.documentElement.classList.contains('motion-rest'));
  for (const type of ['pointermove', 'pointerdown', 'keydown', 'wheel', 'touchstart', 'input']) {
    b.fire(b.doc.body, type);
    const woke = !b.rests() && !b.doc.documentElement.classList.contains('motion-rest');
    b.advance(35000);
    check(`${type} wakes it at once, and it rests again after 30 s`, woke && b.rests());
  }
  b.focus();
  check('focus wakes it', !b.rests());
  b.blur();
  check('losing focus rests it at once', b.rests());
  b.fire(b.window, 'pointermove');
  check('the pointer over an unfocused window wakes it', !b.rests());
  b.fire(b.doc.documentElement, 'pointerleave');
  check('…and leaving rests it again', b.rests());
  b.focus();
  b.fire(b.doc.documentElement, 'pointerleave');
  check('leaving a focused window does not', !b.rests());
  b.fire(b.window, 'blur'); // document.hasFocus() is still true
  check('focus moving into an iframe of the page does not', !b.rests());
  b.s.hidden = true; b.fire(b.doc, 'visibilitychange');
  check('a hidden page rests', b.rests());
  b.fire(b.window, 'pointermove');
  check('…whatever arrives', b.rests());
  b.s.hidden = false; b.fire(b.doc, 'visibilitychange');
  check('…and wakes when shown with focus', !b.rests());
  const idleTimers = () => b.s.timers.filter((t) => /IDLE_MS/.test(t.fn)).length;
  for (let i = 0; i < 500; i++) b.fire(b.window, 'pointermove');
  check('one idle timer, however much input', idleTimers() === 1);
  b.blur();
  check('…and none at rest', idleTimers() === 0);
}
{
  const b = boot({ focused: false });
  check('a page loaded without focus moves for 30 s, then rests', !b.rests() && (b.advance(35000), b.rests()));
}

console.log('\nCSS animations at rest:');
{
  const b = boot();
  const dot = b.doc.getElementById('dot');
  const running = b.anim(dot, { at: 700 });
  const pseudo = b.anim(dot, { at: 700, pseudo: '::after' });
  const modal = b.anim(b.doc.getElementById('other'), { iterations: 1, name: 'modal-slide-in' });
  b.cycle(running);
  check('in use, nothing is held', running.playState === 'running');
  b.blur();
  check('a pulse is not cut off mid-cycle', running.playState === 'running');
  running.currentTime = 1512;
  b.cycle(running);
  check('it is held on the first frame of its next cycle', running.playState === 'paused' && running.currentTime === 1500);
  check('…and only that one, not its ::after', pseudo.playState === 'running');
  pseudo.currentTime = 1505;
  b.cycle(pseudo);
  check('the ::after follows on its own cycle', pseudo.playState === 'paused');
  const late = b.anim(dot, { at: 0, name: 'agent-pulse' });
  b.cycle(late, 'animationstart');
  check('a dot that starts pulsing at rest is held at once, on its first frame', late.playState === 'paused' && late.currentTime === 0);
  b.cycle(modal, 'animationstart');
  const silent = b.anim(dot, { at: 4000, name: undefined });
  b.advance(2500);
  check('an animation that sent no event is held by the sweep, where its cycle began',
    silent.playState === 'paused' && silent.currentTime === 3000);
  check('an animation that ends is never held', modal.calls.length === 0);
  const other = b.anim(dot); other.playState = 'paused'; // paused by someone else
  late.playState = 'idle'; // its element is gone
  b.focus();
  check('waking plays what was held, from the frame it was held on',
    running.playState === 'running' && running.currentTime === 1500 && pseudo.playState === 'running' && silent.playState === 'running');
  check('…and nothing else', other.calls.length === 0 && late.calls.join() === 'pause');
}

console.log('\nThe particle marks at rest:');
{
  const b = boot();
  const values = (name) => b.s.uniforms.filter(([n]) => n === name).map(([, v]) => v);
  b.brand.setColor('gold');
  b.frame();
  b.frame(1000);
  b.blur();
  b.s.uniforms.length = 0;
  for (let i = 0; i < 200; i++) if (!b.frame()) break;
  check('a formation in flight finishes, then the loop stops', b.s.frames.length === 0
    && values('uMorph').filter((v) => v > 0).pop() === 1);
  // One frame past the peak at most: sin >= 0.99.
  const lastBeat = values('uPulse').filter((v) => v !== 0).pop();
  check('the ball stops at the peak of its beat, where it is brightest', Math.sin(lastBeat) > 0.99);
  const heldTime = values('uTime').pop();
  const draws = b.s.draws;
  b.advance(600000);
  check('ten minutes at rest draw nothing', b.s.draws === draws && b.s.frames.length === 0);
  b.brand.setColor('pink');
  b.s.uniforms.length = 0;
  b.frame();
  check('a recolor at rest paints one frame, of the same moment', b.s.frames.length === 0 && values('uTime').pop() === heldTime);
  b.brand.pulse(b.doc.getElementById('conn-cover-brand'));
  let n = 0; while (b.frame() && n < 200) n++;
  check('a ball that appears at rest beats up to its peak, then stops', n > 5 && n < 40
    && Math.sin(values('uPulse').filter((v) => v !== 0).pop()) > 0.99);
  const before = values('uTime').pop();
  b.advance(600000);
  b.s.uniforms.length = 0;
  b.focus();
  b.frame();
  const jump = values('uTime').pop() - before;
  check('waking goes on from the held frame, not ten minutes later', jump >= 0 && jump < 0.05);
  b.frame(); b.frame();
  check('…and the loop runs again', b.s.frames.length === 1);
}

console.log('\nThe stylesheets:');
{
  const css = ['app.css', 'agent-view.css', 'settings.css', 'theme.css'].map((f) => [f, fs.readFileSync(WEB + f, 'utf8').replace(/\/\*[\s\S]*?\*\//g, '')]);
  check('none uses animation-play-state, which a held animation ignores', css.every(([, t]) => !/animation-play-state/.test(t)));
  const app = css[0][1];
  check('the terminal skeleton animates only while it shows', /#terminal-wrap:not\(\.loading\) \.term-skel-bar\s*{\s*animation: none/.test(app));
  // The 0% frame is what a dot shows at rest. A dimmed one would read as "stopped".
  const dim = [];
  for (const [f, t] of css) {
    const loops = [...t.matchAll(/animation:\s*([\w-]+)[^;]*infinite/g)].map((m) => m[1]);
    for (const name of new Set(loops)) {
      const body = (t.match(new RegExp(`@keyframes ${name}\\s*{((?:[^{}]*{[^{}]*})*)`)) || css.map(([, x]) => x.match(new RegExp(`@keyframes ${name}\\s*{((?:[^{}]*{[^{}]*})*)`))).find(Boolean) || [])[1];
      if (!body) { dim.push(`${f} ${name}: no keyframes`); continue; }
      const first = [...body.matchAll(/([^{}]+){([^{}]*)}/g)].filter((m) => /(^|,)\s*(0%|from)\s*(,|$)/.test(m[1].trim())).map((m) => m[2]).join(';');
      const op = first.match(/opacity:\s*([\d.]+)/);
      if ((op && Number(op[1]) < 1) || /visibility:\s*hidden/.test(first)) dim.push(`${f} ${name}`);
    }
  }
  check('every endless animation starts fully visible' + dim.map((d) => ' ' + d).join(','), dim.length === 0);
}

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
