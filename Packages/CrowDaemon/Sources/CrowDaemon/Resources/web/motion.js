'use strict';
// Crow web UI — the one switch that lets the page stop drawing.
//
// A pulsing dot, a shimmer or the particle crow each keep WebKit and Chromium
// drawing 60 frames a second for as long as the window is visible, and one of
// them left running costs nearly as much as all of them. So motion rests when
// nobody is using the window, and picks up where it left off when they come back:
// - rest: the window loses focus, is hidden, has had no input for IDLE_MS, or
//   the pointer leaves a window that has no focus;
// - wake: focus, any input, or the pointer moving over the window.
//
// Only motion stops. Rows, badges, text and timers keep updating, so a window
// on a second monitor still shows a state change at once.
//
// Every endless CSS animation is covered without being listed here. At rest,
// each one runs to the end of its cycle and is held on its first frame, so
// nothing jumps; one that starts at rest is held at once. That makes the 0%
// keyframe the resting look: keep it fully visible. Animations that end (a
// modal sliding in) always play. app.css adds a still ring to the dots that
// only their pulse tells apart from an idle one (:root.motion-rest).
//
// Drawing from script (requestAnimationFrame, a blinking cursor) can't be seen
// from here: check crowMotion.resting() and subscribe with onChange().
//
// Don't use `animation-play-state` in a stylesheet: once this file has held an
// animation, the browser ignores that property for it. Use `animation: none`.
window.crowMotion = (() => {
  const IDLE_MS = 30000;
  const CHECK_MS = 5000; // so an idle window rests 30 to 35 s after its last input
  // Longer than any cycle in the stylesheets. What is still running this long
  // into a rest (a slower cycle, or element.animate(), which sends no events)
  // is held where its cycle began.
  const SWEEP_MS = 2500;

  const now = () => (typeof performance !== 'undefined' ? performance.now() : 0);

  let resting = false;
  let focused = typeof document.hasFocus === 'function' && document.hasFocus();
  // A page load counts as use: a window opened in the background gets IDLE_MS.
  let lastInput = now();
  let idleTimer = 0;
  let sweepTimer = 0;
  let held = new WeakSet();
  const listeners = [];

  const endless = (a) => !!(a.effect && a.effect.getComputedTiming
    && a.effect.getComputedTiming().iterations === Infinity);

  function hold(a) {
    if (held.has(a) || a.playState !== 'running' || !endless(a)) return;
    const t = a.effect.getComputedTiming();
    a.pause();
    a.currentTime = (t.delay || 0) + (t.currentIteration || 0) * t.duration;
    held.add(a);
  }

  // `animationiteration` marks the end of a cycle, `animationstart` a new
  // animation. Both bubble to the document, from pseudo-elements too.
  function onCycle(e) {
    if (!resting || !e.target || typeof e.target.getAnimations !== 'function') return;
    for (const a of e.target.getAnimations({ subtree: true })) {
      if (a.animationName === e.animationName && a.effect && a.effect.target === e.target
        && (a.effect.pseudoElement || '') === (e.pseudoElement || '')) hold(a);
    }
  }

  const all = () => (typeof document.getAnimations === 'function' ? document.getAnimations() : []);

  function set(next) {
    if (next === resting) return;
    resting = next;
    clearInterval(idleTimer);
    clearTimeout(sweepTimer);
    idleTimer = 0;
    document.documentElement.classList.toggle('motion-rest', resting);
    if (resting) {
      sweepTimer = setTimeout(() => { if (resting) all().forEach(hold); }, SWEEP_MS);
    } else {
      for (const a of all()) if (held.has(a) && a.playState === 'paused') a.play();
      held = new WeakSet();
      watchIdle();
    }
    for (const fn of listeners) fn(resting);
  }

  // Runs only while motion does. Input just stamps the time.
  function watchIdle() {
    idleTimer = setInterval(() => { if (now() - lastInput >= IDLE_MS) set(true); }, CHECK_MS);
  }

  function used() {
    lastInput = now();
    if (resting && document.visibilityState !== 'hidden') set(false);
  }

  // `input` covers dictation and paste, which send no key events.
  for (const type of ['pointermove', 'pointerdown', 'keydown', 'wheel', 'touchstart', 'input']) {
    window.addEventListener(type, used, { capture: true, passive: true });
  }
  window.addEventListener('focus', () => { focused = true; used(); });
  window.addEventListener('blur', () => {
    // Focus moving into an iframe of this page blurs the window too.
    if (document.hasFocus()) return;
    focused = false;
    set(true);
  });
  document.documentElement.addEventListener('pointerleave', () => { if (!focused) set(true); });
  document.addEventListener('visibilitychange', () => {
    if (document.visibilityState === 'hidden') set(true);
    else if (document.hasFocus()) used();
  });
  document.addEventListener('animationstart', onCycle, true);
  document.addEventListener('animationiteration', onCycle, true);

  if (document.visibilityState === 'hidden') set(true); else watchIdle();

  return {
    resting: () => resting,
    // fn(resting) on every change.
    onChange(fn) { listeners.push(fn); },
  };
})();
