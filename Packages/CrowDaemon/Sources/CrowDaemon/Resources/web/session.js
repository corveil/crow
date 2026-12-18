'use strict';
// Crow web UI — Session-detail kernel: artifacts, lightbox, grid-Escape, rename/goal/delete.
// Extracted from app.js (CROW-1155); header / tabs / modals split out (CROW-1257).

// ---------------------------------------------------------------------------
// Artifacts — per-session generated images (diagrams/screenshots) and videos
// (#1592) the agent dropped in the scratch dir, and the decision pages the
// session published (#1715), and its secondary links (#1757): pages it
// produced or pointed at. crowd lists them; the browser GETs each file from
// the sandboxed /artifacts route (videos with byte ranges, so they seek). A
// compact strip under the header; click an image to zoom, a video tile to play
// it, a page or link tile to open it in a new tab.
// ---------------------------------------------------------------------------
const artifactsBySession = {};
let artifactsCollapsed = localStorage.getItem('crow.artifacts.collapsed') === '1';

async function refreshArtifacts(id) {
  try {
    const res = await rpc('list-artifacts', { session_id: id });
    artifactsBySession[id] = artifactEntries(res);
  } catch (_) { artifactsBySession[id] = []; }
  if (id === selectedId) renderArtifactsStrip();
  if (typeof refreshTuiRecordings === 'function') refreshTuiRecordings(id);
}

// Synchronous redraw for a session switch (#1594), called by selectSession
// right after `selectedId` changes and before any RPC: the strip shows the new
// session's cached artifacts, or hides when nothing is cached yet. On an actual
// change of session the Recordings strip is emptied (it has no cache; its own
// refresh repaints it) and an open lightbox closes — its image or video belongs
// to the session being left. Re-selecting the current session leaves both.
function showSelectedSessionStrips(previousId) {
  renderArtifactsStrip();
  if (previousId === selectedId) return;
  const rec = document.getElementById('detail-recordings');
  if (rec) { rec.innerHTML = ''; rec.classList.remove('has-recordings'); }
  if (typeof resetTuiRecordingsStrip === 'function') resetTuiRecordingsStrip();
  const box = document.getElementById('lightbox');
  if (box && !box.hidden) closeLightbox();
}

// `files` (#1592) lists images and videos, each with a `kind`. A daemon from
// before #1592 sends only `images`, so fall back to those as images. `pages`
// (#1715) are the session's decision pages; they lead the strip, since they
// are what waits on a person. A daemon from before #1715 sends none.
// `links` (#1757) are the session's secondary links, pinned first and then
// newest first as crowd orders them; they follow the pages. A daemon from
// before #1757 sends none.
function artifactEntries(res) {
  const pages = (res && Array.isArray(res.pages)) ? res.pages : [];
  const links = (res && Array.isArray(res.links)) ? res.links : [];
  const entries = pages.map((page) => Object.assign({}, page, { kind: 'page' }))
    .concat(links.map((link) => Object.assign({}, link, { kind: 'link' })));
  if (res && Array.isArray(res.files)) return entries.concat(res.files);
  const images = (res && Array.isArray(res.images)) ? res.images : [];
  return entries.concat(images.map((img) => Object.assign({ kind: 'image' }, img)));
}

// The strip is redrawn on every 5s poll, a session switch and each refresh
// that lands, so it must cost nothing when nothing changed (#1772). It used to
// empty itself and make new tiles every time: an <img> made again for the same
// URL is fetched and decoded again, and WebKit (every browser on an iPad) shows
// the tile blank until that finishes, so the strip flickered on the 5s beat.
// Now an unchanged poll touches no DOM at all, and a changed one keeps every
// tile whose entry is unchanged — the same node, so its image is never asked
// for again — and builds only the new ones. An entry's `version` (size and
// millisecond mtime) is part of it, so a quick rewrite of the same file is a
// changed entry even when `mtime`, in whole seconds, reads the same.
let artifactsStripSig = null;
let artifactsStripTiles = new Map(); // tile key → node, for the session on screen

function artifactTileKey(entry) {
  return selectedId + '\n' + JSON.stringify(entry);
}

function buildArtifactTile(entry) {
  if (entry.kind === 'page') return pageTile(entry);
  if (entry.kind === 'link') return linkTile(entry, selectedId);
  if (entry.kind === 'video') return videoTile(entry);
  return imageThumb(entry);
}

function renderArtifactsStrip() {
  const root = document.getElementById('detail-artifacts');
  if (!root) return;
  const entries = artifactsBySession[selectedId] || [];
  const sig = JSON.stringify([selectedId, artifactsCollapsed, entries]);
  let strip = root.querySelector(':scope > .artifacts-strip');
  // Unchanged, and what was drawn is still there (a board switch or an
  // expired login empties the strip behind our back).
  if (sig === artifactsStripSig && (entries.length ? !!strip : !root.firstChild)) return;
  artifactsStripSig = sig;
  if (!entries.length) {
    root.innerHTML = '';
    root.classList.remove('has-artifacts');
    artifactsStripTiles = new Map();
    return;
  }
  root.classList.add('has-artifacts');
  root.classList.toggle('collapsed', artifactsCollapsed);

  // Clickable header — chevron + label + count — toggles the strip.
  let header = root.querySelector(':scope > .artifacts-header');
  if (!header || !strip) {
    root.innerHTML = '';
    header = el('div', 'artifacts-header');
    header.appendChild(el('span', 'artifacts-chevron', '▸')); // ▸ (CSS rotates when open)
    header.appendChild(el('span', 'artifacts-label', 'Artifacts'));
    header.appendChild(el('span', 'artifacts-count', ''));
    header.onclick = () => {
      artifactsCollapsed = !artifactsCollapsed;
      localStorage.setItem('crow.artifacts.collapsed', artifactsCollapsed ? '1' : '0');
      root.classList.toggle('collapsed', artifactsCollapsed);
    };
    root.appendChild(header);
    strip = el('div', 'artifacts-strip');
    root.appendChild(strip);
  }
  const countEl = header.querySelector('.artifacts-count');
  if (countEl && countEl.textContent !== String(entries.length)) countEl.textContent = String(entries.length);

  // Reuse the tile of every unchanged entry, in the new order. A node is moved
  // only when it's out of place, and one already placed this pass (a duplicate
  // entry) gets a fresh tile rather than being moved twice.
  const next = new Map();
  const placed = new Set();
  entries.forEach((entry, i) => {
    const key = artifactTileKey(entry);
    let node = artifactsStripTiles.get(key);
    if (!node || placed.has(node)) node = buildArtifactTile(entry);
    placed.add(node);
    if (!next.has(key)) next.set(key, node);
    if (strip.children[i] !== node) strip.insertBefore(node, strip.children[i] || null);
  });
  while (strip.children.length > entries.length) strip.lastChild.remove();
  artifactsStripTiles = next;
}

// An image's URL with its `version` (size + millisecond mtime) as `?v=`, when
// crowd sends one (#1772). A rewrite of the same file then has a new URL, so
// neither the reused-tile check nor the browser's in-memory image cache (which
// may skip revalidation for a URL already shown in the page) can keep the old
// picture. The serve route reads only the path.
function artifactImageSrc(img) {
  const url = img.url || '';
  if (!img.version) return url;
  return url + (url.includes('?') ? '&' : '?') + 'v=' + encodeURIComponent(img.version);
}

function imageThumb(img) {
  const thumb = el('img', 'artifact-thumb');
  const src = artifactImageSrc(img);
  thumb.src = src;
  thumb.alt = img.name;
  thumb.title = img.name;
  thumb.loading = 'lazy';
  thumb.onclick = () => openLightbox(src, img.name);
  return thumb;
}

// A video gets a glyph tile, not a poster frame: nothing is fetched until it's
// opened, so a strip of films costs nothing to render.
function videoTile(video) {
  const tile = el('button', 'artifact-thumb artifact-video');
  tile.type = 'button';
  tile.title = video.name;
  tile.setAttribute('aria-label', 'Play ' + video.name);
  tile.appendChild(el('span', 'artifact-video-glyph', '▶'));
  tile.appendChild(el('span', 'artifact-video-name', video.name));
  tile.onclick = () => openLightbox(video.url, video.name, 'video');
  return tile;
}

// A decision page the session published (#1715): a tile with its title that
// opens the page's claude.ai URL in a new tab, and a badge with the number of
// items waiting on a person. Nothing is fetched to draw it. It's a plain
// `_blank` link whose click is never stopped, because the desktop app opens
// such links from a click listener on `window`. Only an http(s) URL becomes a
// link; anything else is an inert tile.
function pageTile(page) {
  const url = typeof page.url === 'string' ? page.url : '';
  const safe = /^https?:\/\//i.test(url);
  const tile = el(safe ? 'a' : 'span', 'artifact-thumb artifact-page');
  const name = page.title || page.surface || 'Decision page';
  const waiting = Number.isInteger(page.waiting) && page.waiting > 0 ? page.waiting : 0;
  const status = page.problem ? page.problem
    : waiting ? waiting + ' waiting on a decision'
    : Number.isInteger(page.waiting) ? 'nothing waiting'
    : '';
  if (safe) {
    tile.href = url;
    tile.target = '_blank';
    tile.rel = 'noopener noreferrer';
  }
  tile.title = status ? name + ' · ' + status : name;
  tile.setAttribute('aria-label', (safe ? 'Open ' : '') + name + (status ? ', ' + status : ''));
  tile.appendChild(el('span', 'artifact-page-glyph', '▤'));
  tile.appendChild(el('span', 'artifact-page-name', name));
  if (waiting) tile.appendChild(el('span', 'artifact-page-waiting', String(waiting)));
  return tile;
}

// A secondary link (#1757): a page the session produced or pointed at, such as
// a dashboard or a docs page. A tile with its label that opens the URL in a new
// tab, the same plain `_blank` link as a page tile, and two small buttons: pin
// (keeps it at the front) and remove (hides it; crowd keeps it so the same URL
// isn't captured again). Only an http(s) URL becomes a link.
function linkTile(link, sessionId) {
  const url = typeof link.url === 'string' ? link.url : '';
  const safe = /^https?:\/\//i.test(url);
  const name = link.label || url || 'Link';
  const tile = el('span', 'artifact-thumb artifact-link' + (link.pinned ? ' pinned' : ''));
  const anchor = el(safe ? 'a' : 'span', 'artifact-link-open');
  if (safe) {
    anchor.href = url;
    anchor.target = '_blank';
    anchor.rel = 'noopener noreferrer';
  }
  anchor.title = name === url ? url : name + ' · ' + url;
  anchor.setAttribute('aria-label', (safe ? 'Open ' : '') + name);
  anchor.appendChild(el('span', 'artifact-link-glyph', link.pinned ? '📌' : '↗'));
  anchor.appendChild(el('span', 'artifact-link-name', name));
  tile.appendChild(anchor);
  if (link.id && sessionId) {
    const pin = el('button', 'artifact-link-btn artifact-link-pin', link.pinned ? 'Unpin' : 'Pin');
    pin.type = 'button';
    pin.title = link.pinned ? 'Unpin this link' : 'Pin this link to the front';
    pin.onclick = (ev) => {
      ev.preventDefault();
      ev.stopPropagation();
      editSecondaryLink(sessionId, link.id, { pinned: !link.pinned });
    };
    const remove = el('button', 'artifact-link-btn artifact-link-remove', '×');
    remove.type = 'button';
    remove.title = 'Remove this link';
    remove.setAttribute('aria-label', 'Remove ' + name);
    remove.onclick = (ev) => {
      ev.preventDefault();
      ev.stopPropagation();
      editSecondaryLink(sessionId, link.id, { hidden: true });
    };
    tile.appendChild(pin);
    tile.appendChild(remove);
  }
  return tile;
}

async function editSecondaryLink(sessionId, linkId, fields) {
  try {
    await rpc('edit-link', Object.assign({ session_id: sessionId, link_id: linkId }, fields));
  } catch (e) {
    alertModal('Couldn\'t update the link: ' + ((e && e.message) || e));
  }
  refreshArtifacts(sessionId);
}

function openLightbox(url, alt, kind) {
  const box = document.getElementById('lightbox');
  const img = document.getElementById('lightbox-img');
  const video = document.getElementById('lightbox-video');
  if (kind === 'video' && video) {
    img.hidden = true;
    img.removeAttribute('src');
    video.hidden = false;
    video.src = url;
    video.title = alt || '';
  } else {
    stopLightboxVideo();
    img.hidden = false;
    img.src = url;
    img.alt = alt || '';
  }
  box.hidden = false;
}

// Pause and drop the source, so a closed lightbox neither keeps playing nor
// keeps downloading (#1592). load() after removing `src` aborts the fetch.
function stopLightboxVideo() {
  const video = document.getElementById('lightbox-video');
  if (!video) return;
  try { video.pause(); } catch (_) {}
  video.removeAttribute('src');
  try { video.load(); } catch (_) {}
  video.hidden = true;
}

function closeLightbox() {
  const box = document.getElementById('lightbox');
  if (!box) return;
  box.hidden = true;
  document.getElementById('lightbox-img').src = '';
  stopLightboxVideo();
}

(function wireLightbox() {
  const box = document.getElementById('lightbox');
  // A click on the backdrop (or the zoomed image) closes; a click on the
  // video is the player's own (play, scrub, volume) and must not.
  if (box) {
    box.onclick = (e) => {
      if (e && e.target && e.target.id === 'lightbox-video') return;
      closeLightbox();
    };
  }
  document.addEventListener('keydown', (e) => {
    if (e.key === 'Escape' && box && !box.hidden) closeLightbox();
  });
})();

// Session-expired scrim Log in (#679): reuses the statusbar login handler (~:820).
(function wireSessionScrim() {
  const btn = document.getElementById('scrim-login');
  if (btn) btn.onclick = () => { location.href = '/login' + (location.hash || ''); };
})();

function shorten(path) {
  return path.replace(/^\/Users\/[^/]+/, '~').replace(/^\/home\/[^/]+/, '~');
}

// The review request matching a review session (by review_session_id), from the
// prefetched reviews board — so the session view can show the PR author.
function reviewForSession(id) {
  const rs = (boardData.reviews && boardData.reviews.reviews) || [];
  return rs.find((r) => r.review_session_id === id) || null;
}

// ---------------------------------------------------------------------------
// Back to grid (CROW-1163)
//
// Escape returns to `#/grid` only when this session view was opened from a
// grid cell (`sessionCameFromGrid`) AND the xterm does not have focus.
// Claude Code (and vim, pagers, …) use Escape to cancel; `handleTerminalKey`
// forwards unhandled keys to the PTY, so a global binding would steal it.
// Capture phase so we see the key *before* the lightbox's bubble listener
// hides itself — otherwise the same Escape would close the overlay *and*
// leave the session. Overlays (Settings, prompts, switcher, context menu)
// get first refusal: we no-op and let their own handlers run. An `esc+tab`
// switcher binding also owns Escape as a prefix (see switcherOwnsEscapePrefix).
// ---------------------------------------------------------------------------
function returnToGridFromSession() {
  if (!sessionCameFromGrid || !selectedId || selectedBoard) return false;
  selectBoard('grid');
  return true;
}

function sessionFromGridEscapeBlocked() {
  if (window.settingsIsOpen && window.settingsIsOpen()) return true;
  const box = document.getElementById('lightbox');
  if (box && !box.hidden) return true;
  if (document.querySelector('.text-prompt-backdrop, .modal-dialog-backdrop')) return true;
  const sw = document.getElementById('session-switcher');
  if (sw && !sw.hidden) return true;
  return false;
}

// The session switcher can bind `esc+tab` (a prefix chord). Both handlers are
// capture-phase on document; the switcher registers first and arms on Escape
// without consuming it, so Tab can still follow. If we then navigate, that
// sequence is cut off. Yield whenever the configured binding uses Escape as a
// prefix — the ‹ Grid header control remains the back path. Default is
// `cmd+/`, which does not own Escape.
function switcherOwnsEscapePrefix() {
  if (!uiConfig.switcherEnabled) return false;
  return parseSwitcherBinding(uiConfig.switcherBinding).prefix === 'Escape';
}

function handleSessionFromGridEscape(e) {
  if (e.type !== 'keydown' || e.key !== 'Escape' || e.defaultPrevented) return;
  if (e.altKey || e.ctrlKey || e.metaKey) return;
  if (e.repeat) return;
  if (!sessionCameFromGrid || !selectedId || selectedBoard) return;
  // Load-bearing: never compete with the agent. xterm's textarea lives inside
  // #terminal; isTerminalFocused is the same check the switcher uses.
  if (isTerminalFocused()) return;
  // A chrome <input> (find, rename prompt is a modal and already blocked
  // above) must keep Escape, not navigate.
  const ae = document.activeElement;
  if (ae && (ae.tagName === 'INPUT' || ae.tagName === 'TEXTAREA' || ae.isContentEditable)) return;
  const menu = document.querySelector('.ctx-menu');
  if (menu) {
    closeContextMenu();
    e.preventDefault();
    e.stopPropagation();
    return;
  }
  if (sessionFromGridEscapeBlocked()) return;
  if (switcherOwnsEscapePrefix()) return;
  e.preventDefault();
  e.stopPropagation();
  returnToGridFromSession();
}

document.addEventListener('keydown', handleSessionFromGridEscape, true);

async function renameSession(id, current) {
  const raw = await textPrompt('Rename session', current, { okLabel: 'Rename' });
  const name = raw == null ? null : raw.trim();
  if (!name || name === current) return;
  try {
    await rpc('rename-session', { session_id: id, name });
    const s = sessions.find((x) => x.id === id);
    if (s) { s.name = name; renderSidebar(); if (id === selectedId) renderHeader(s); }
  } catch (e) {
    if (term) term.write('\r\n\x1b[31m[crow] rename failed: ' + (e.message || e) + '\x1b[0m\r\n');
  }
}

// Set or update a session's org-goal tag (#723). Prompts free-text; an empty
// value clears the tag (parity with `crow set-goal --clear`). Updates the local
// session so the sidebar badge + detail header reflect it without a refetch.
async function setSessionGoal(id, current) {
  const raw = await textPrompt(current ? 'Edit org goal' : 'Set org goal', current || '',
    { placeholder: 'e.g. Q3 latency KPI', okLabel: 'Save' });
  if (raw == null) return; // cancelled
  const goal = raw.trim();
  if (goal === (current || '')) return; // unchanged (or empty on an untagged session) — skip the write
  try {
    await applyOrgGoal(id, goal);
  } catch (e) {
    alertModal('Set goal failed: ' + (e.message || e));
  }
}

async function clearSessionGoal(id) {
  try {
    await applyOrgGoal(id, '');
  } catch (e) {
    alertModal('Clear goal failed: ' + (e.message || e));
  }
}

// Shared org-goal mutation: a non-empty `goal` sets it, an empty string clears
// it (RPC gets `{goal}` or `{clear:true}` — never a blank goal, which the
// handler rejects). Reflects the change locally so the sidebar + header update
// without a refetch.
async function applyOrgGoal(id, goal) {
  await rpc('set-goal', goal ? { session_id: id, goal } : { session_id: id, clear: true });
  const s = sessions.find((x) => x.id === id);
  if (s) { s.org_goal = goal || null; renderSidebar(); if (id === selectedId) renderHeader(s); }
}

async function deleteSession(id, name) {
  if (!await confirmModal('Delete session "' + name + '"? This removes its worktree and terminals.', { okLabel: 'Delete', danger: true })) return;
  try {
    await rpc('delete-session', { session_id: id });
    sessions = sessions.filter((x) => x.id !== id);
    if (isGridPinned(id)) {
      gridPinnedIds = gridPinnedIds.filter((x) => x !== id);
      persistGridPins();
    }
    // `replace`: the session is gone, so Back must not offer to return to its
    // not-found card (review).
    if (selectedId === id) { navigate({ view: 'home' }, { replace: true }); showHome(); }
    renderSidebar();
  } catch (e) {
    alertModal('Delete failed: ' + (e.message || e));
  }
}
