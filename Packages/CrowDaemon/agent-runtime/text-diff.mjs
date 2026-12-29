// Two versions of a text as the contract's diff hunks (ADR 0035), for a
// harness that gives a file change as its old and new text (ACP, crow#2041)
// and not as a patch.

/** Lines of context around a change, as `diff -u` has. */
const CONTEXT = 3;
/** Past this many comparisons the changed part is shown as one block: all of it out, all of it in. */
const MAX_CELLS = 1_000_000;
/** Texts longer than this together aren't compared. */
export const MAX_DIFF_CHARS = 4 * 1024 * 1024;

function linesOf(text) {
  const out = text.split('\n');
  if (out.at(-1) === '') out.pop();
  return out;
}

/** The edit script between two lists of lines: `[' ' | '-' | '+', line]`, by longest common subsequence. */
function script(a, b) {
  if (a.length * b.length > MAX_CELLS) return [...a.map((l) => ['-', l]), ...b.map((l) => ['+', l])];
  const width = b.length + 1;
  const table = new Uint32Array((a.length + 1) * width);
  for (let i = a.length - 1; i >= 0; i -= 1) {
    for (let j = b.length - 1; j >= 0; j -= 1) {
      table[i * width + j] = a[i] === b[j] ? table[(i + 1) * width + j + 1] + 1 : Math.max(table[(i + 1) * width + j], table[i * width + j + 1]);
    }
  }
  const out = [];
  let i = 0;
  let j = 0;
  while (i < a.length && j < b.length) {
    if (a[i] === b[j]) { out.push([' ', a[i]]); i += 1; j += 1; } else if (table[(i + 1) * width + j] >= table[i * width + j + 1]) { out.push(['-', a[i]]); i += 1; } else { out.push(['+', b[j]]); j += 1; }
  }
  while (i < a.length) { out.push(['-', a[i]]); i += 1; }
  while (j < b.length) { out.push(['+', b[j]]); j += 1; }
  return out;
}

/** The hunks that turn `before` into `after`; `[]` when nothing changed, null when they are too long to compare. */
export function textDiffHunks(before, after) {
  if (before.length + after.length > MAX_DIFF_CHARS) return null;
  const a = linesOf(before);
  const b = linesOf(after);
  let head = 0;
  while (head < a.length && head < b.length && a[head] === b[head]) head += 1;
  let tail = 0;
  while (tail < a.length - head && tail < b.length - head && a[a.length - 1 - tail] === b[b.length - 1 - tail]) tail += 1;
  // The lines around the change, as context.
  const from = Math.max(0, head - CONTEXT);
  const edits = [
    ...a.slice(from, head).map((l) => [' ', l]),
    ...script(a.slice(head, a.length - tail), b.slice(head, b.length - tail)),
    ...a.slice(a.length - tail, a.length - tail + CONTEXT).map((l) => [' ', l]),
  ];
  // Changes closer than their contexts share a hunk.
  const groups = [];
  edits.forEach(([sign], n) => {
    if (sign === ' ') return;
    const last = groups.at(-1);
    if (last && n - last.end <= CONTEXT * 2) last.end = n + 1;
    else groups.push({ start: n, end: n + 1 });
  });
  const lines = (list, other) => list.filter(([sign]) => sign !== other).length;
  return groups.map(({ start, end }) => {
    const first = Math.max(0, start - CONTEXT);
    const above = edits.slice(0, first);
    const own = edits.slice(first, end + CONTEXT);
    const olds = lines(own, '+');
    const news = lines(own, '-');
    // As `diff -u` counts: a side with no lines names the line before it.
    return {
      old_start: from + lines(above, '+') + (olds ? 1 : 0), old_lines: olds,
      new_start: from + lines(above, '-') + (news ? 1 : 0), new_lines: news, lines: own.map(([sign, line]) => `${sign}${line}`),
    };
  });
}
