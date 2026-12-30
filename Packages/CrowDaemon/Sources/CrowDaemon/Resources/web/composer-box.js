'use strict';
// Crow web UI — the one message box: New's (quick-spawn.js), the SDK session
// view's (agent-composer.js) and Chat's (chat.js) are the same box (app.css,
// "The message box"). The text is on top. Under it are what adds to the
// message, at the left (attach, dictate, record the screen), and how it goes,
// at the right (the model, then send).
//
// The send button is an icon that says what a press does: send, steer the
// running turn, or queue. A press that isn't sending ("Submit answers", "Open
// session", "Stopping…") is in words.

// { box, bar, end }: the text goes first in `box`, tools in `bar`, and the
// model and send in `end`.
function composerBox(text) {
  const box = el('div', 'compose-box');
  const bar = el('div', 'compose-bar');
  const end = el('div', 'compose-end');
  box.append(text, bar);
  bar.appendChild(end);
  return { box, bar, end };
}

// A tool in the bar: an icon, named by its label.
function composerTool(cls, glyph, label, title) {
  const button = el('button', 'compose-tool ' + cls);
  button.type = 'button';
  button.title = title || label;
  button.setAttribute('aria-label', label);
  button.appendChild(icon(glyph, 17));
  return button;
}

// What a send button shows: `glyph` with `label` as its name, or, with no
// glyph, `label` in words. `title` is its tip.
function composerFace(button, glyph, label, title) {
  const sig = JSON.stringify([glyph, label, title]);
  if (button.__face === sig) return;
  button.__face = sig;
  button.classList.toggle('in-words', !glyph);
  button.replaceChildren(glyph ? icon(glyph, 19) : label);
  if (glyph) button.setAttribute('aria-label', label); else button.removeAttribute('aria-label');
  if (title || glyph) button.title = title || label; else button.removeAttribute('title');
}
