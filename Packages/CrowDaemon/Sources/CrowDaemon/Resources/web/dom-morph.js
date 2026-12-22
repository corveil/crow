'use strict';
// Crow web UI — update a node in place from a freshly built one (crow#1898).
//
// Replacing a node restarts its animations, and on a phone the swap shows as a
// blink. A renderer that has drawn a node before builds a fresh one as usual,
// then `domMorph(old, fresh)` makes the old one read the same: attributes and
// text are rewritten where they differ, children are matched up and updated
// the same way, and only what is really new or gone is added or removed.
//
// Event handlers are NOT copied. A node kept here keeps the handlers it was
// built with, so they must not close over what can change: read it from the
// latest state, or from the event's own node (a dataset value). A node that
// can't keep that rule opts out with `domMorphMark`:
//   'replace'   swapped whole for the fresh one, unless both draw the same and
//               carry the same `domMorphStamp`
//   'children'  its attributes are updated, its children are someone else's

function domMorphMark(node, mode, stamp) {
  node.__morph = mode;
  if (stamp !== undefined) node.__morphStamp = stamp;
  return node;
}

// What an element is among its siblings: its tag and its first class that
// says what it is. State classes come later in the list (`dot glow pulse`),
// and `badge` leads several different badges (`badge sdk-pill`), so a ticket
// badge is never turned into a status pill.
function domMorphId(node) {
  if (node.nodeType !== 1) return node.nodeName;
  const classes = (node.getAttribute('class') || '').split(/\s+/).filter(Boolean);
  const own = classes.find((c) => c !== 'badge' && c !== 'badge-closed');
  return node.nodeName + '.' + (own || classes[0] || '');
}

function domMorphAttributes(old, fresh) {
  // Whether a <details> is open is the reader's: never written here.
  const skip = (name) => name === 'open' && old.nodeName === 'DETAILS';
  for (const { name } of Array.from(old.attributes)) {
    if (!skip(name) && !fresh.hasAttribute(name)) old.removeAttribute(name);
  }
  for (const { name, value } of Array.from(fresh.attributes)) {
    if (!skip(name) && old.getAttribute(name) !== value) old.setAttribute(name, value);
  }
  if (old.nodeName === 'INPUT' && old.checked !== fresh.checked) old.checked = fresh.checked;
}

// Updates `old` to read as `fresh`. False, with nothing changed, when they
// aren't the same element: the caller uses `fresh` then.
function domMorph(old, fresh) {
  if (!old || old.nodeName !== fresh.nodeName) return false;
  if (old.nodeType !== 1) {
    if (old.nodeValue !== fresh.nodeValue) old.nodeValue = fresh.nodeValue;
    return true;
  }
  if ((old.__morph || null) !== (fresh.__morph || null)) return false;
  if (old.__morph === 'replace') {
    return old.__morphStamp === fresh.__morphStamp && old.isEqualNode(fresh);
  }
  domMorphAttributes(old, fresh);
  if (old.__morph !== 'children') domMorphChildren(old, fresh);
  return true;
}

// Makes `old`'s children read as `fresh`'s, taking what is new from it.
function domMorphChildren(old, fresh) {
  const spare = new Map();
  for (const child of old.childNodes) {
    const id = domMorphId(child);
    if (!spare.has(id)) spare.set(id, []);
    spare.get(id).push(child);
  }
  domPlaceChildren(old, Array.from(fresh.childNodes, (child) => {
    const held = (spare.get(domMorphId(child)) || []).shift();
    return held && domMorph(held, child) ? held : child;
  }));
}

// Makes `nodes` the children of `parent`, in order. The ones leaving go first:
// a node that stays is then already in place, and isn't re-inserted, which
// would restart its animations.
function domPlaceChildren(parent, nodes) {
  const wanted = new Set(nodes);
  for (const child of Array.from(parent.childNodes)) {
    if (!wanted.has(child)) parent.removeChild(child);
  }
  let cursor = parent.firstChild;
  for (const node of nodes) {
    if (node === cursor) cursor = cursor.nextSibling;
    else parent.insertBefore(node, cursor);
  }
}
