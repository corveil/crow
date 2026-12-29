// text-diff.mjs: two texts as the contract's hunks, checked by applying them.

import assert from 'node:assert/strict';
import { test } from 'node:test';
import { MAX_DIFF_CHARS, textDiffHunks } from './text-diff.mjs';

/** Apply hunks to `before`: what they say must be there is there. */
function patched(before, hunks) {
  const old = before === '' ? [] : before.replace(/\n$/, '').split('\n');
  const out = [];
  let at = 0;
  for (const h of hunks) {
    const start = h.old_lines ? h.old_start - 1 : h.old_start;
    out.push(...old.slice(at, start));
    at = start;
    assert.equal(out.length + (h.new_lines ? 1 : 0), h.new_start, 'new_start');
    let news = 0;
    let olds = 0;
    for (const line of h.lines) {
      if (line[0] !== '+') { assert.equal(line.slice(1), old[at]); at += 1; olds += 1; }
      if (line[0] !== '-') { out.push(line.slice(1)); news += 1; }
    }
    assert.deepEqual([olds, news], [h.old_lines, h.new_lines]);
  }
  return [...out, ...old.slice(at)].join('\n');
}

const numbered = (n) => Array.from({ length: n }, (_, i) => `line ${i + 1}`);

test('the hunks turn the old text into the new one', () => {
  const lines = numbered(40);
  const edits = {
    'one line': (l) => { l[20] = 'changed'; },
    'the first line': (l) => { l[0] = 'changed'; },
    'the last line': (l) => { l[39] = 'changed'; },
    'two changes far apart': (l) => { l[5] = 'a'; l[30] = 'b'; },
    'two changes close together': (l) => { l[10] = 'a'; l[14] = 'b'; },
    'lines added': (l) => { l.splice(12, 0, 'x', 'y'); },
    'lines removed': (l) => { l.splice(12, 5); },
    'a line moved': (l) => { l.splice(30, 0, ...l.splice(3, 1)); },
    'everything removed': (l) => { l.length = 0; },
  };
  for (const [name, edit] of Object.entries(edits)) {
    const after = [...lines];
    edit(after);
    const hunks = textDiffHunks(`${lines.join('\n')}\n`, after.length ? `${after.join('\n')}\n` : '');
    assert.equal(patched(`${lines.join('\n')}\n`, hunks), after.join('\n'), name);
  }
});

test('changes far apart get a hunk each, and close ones share one', () => {
  const lines = numbered(40);
  const with_ = (...at) => lines.map((l, i) => (at.includes(i) ? 'changed' : l)).join('\n');
  assert.equal(textDiffHunks(lines.join('\n'), with_(5, 30)).length, 2);
  assert.equal(textDiffHunks(lines.join('\n'), with_(10, 14)).length, 1);
});

test('a new file is one hunk of added lines, and an unchanged text has none', () => {
  assert.deepEqual(textDiffHunks('', 'x\ny\n'), [{ old_start: 0, old_lines: 0, new_start: 1, new_lines: 2, lines: ['+x', '+y'] }]);
  assert.deepEqual(textDiffHunks('x\n', 'x\n'), []);
});

test('a long change is one block, and a text over the limit isn\'t compared', () => {
  const a = numbered(1500).map((l) => `a ${l}`).join('\n');
  const b = numbered(1500).map((l) => `b ${l}`).join('\n');
  assert.equal(patched(a, textDiffHunks(a, b)), b);
  assert.equal(textDiffHunks('x'.repeat(MAX_DIFF_CHARS), 'y'), null);
});
