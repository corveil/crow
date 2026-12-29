'use strict';
// Crow web UI — files attached to New (drop, paste or the paperclip).
//
// No session exists while you type, so each file goes to the artifact folder
// of an id the box makes up (`POST /artifacts/<draft id>`). Start sends that id
// and the stored names as `attachments`, and crowd copies the files into the
// new session's own folder: `spawn-child` puts them in the agent's first
// message, `create-manager` lists them in the Manager's brief.
//
// The files belong to one start. They leave the box with its text, and come
// back with it when the start is refused or put back.

// `items`: { key, name, status: 'recording' | 'uploading' | 'ready', image, src }.
// A video (new-box-record.js) also has { video, seconds, stage, note, extras }:
// its length, what is being made from it, why it has no transcript or stills,
// and their stored names. `draft` is made with the first file.
function newBoxNewFiles() {
  return { draft: null, items: [] };
}

function newBoxFileCount(d) {
  return d.files ? d.files.items.length : 0;
}

function newBoxRecordingNow(d) {
  return !!d.files && d.files.items.some((f) => f.status === 'recording');
}

// Something attached isn't ready to send.
function newBoxFilesUploading(d) {
  return !!d.files && d.files.items.some((f) => f.status !== 'ready');
}

// "the attached file", "the 3 attached files".
function newBoxFilesText(d) {
  const n = newBoxFileCount(d);
  return n === 1 ? 'the attached file' : 'the ' + n + ' attached files';
}

// What Start sends for them: { attachments } or {}.
function newBoxFileParams(d) {
  const names = d.files ? d.files.items.filter((f) => f.status === 'ready').flatMap((f) => [f.name].concat(f.extras || [])) : [];
  return names.length ? { attachments: { draft: d.files.draft, names } } : {};
}

function newBoxFileEntry(name, status) {
  return { key: agentComposerNewId(), name, status, image: false, src: null, video: isVideoFileName(name) };
}

// Upload `files` and show each at once. `changed()` draws the box.
async function newBoxAddFiles(d, files, changed) {
  if (d.busy || !files.length) return;
  // The files of the start being written now: a later one has its own.
  const held = d.files;
  const results = await Promise.all(files.map((picked) => {
    const entry = newBoxFileEntry(picked.name || 'file', 'uploading');
    held.items.push(entry);
    return newBoxUploadFile(held, entry, picked, changed);
  }));
  const failures = results.filter(Boolean);
  if (failures.length) reportUploadFailures(failures);
}

// Upload one file for its chip, `entry`. Answers { name, reason } when it
// failed, and takes the chip away.
async function newBoxUploadFile(held, entry, file, changed) {
  held.draft = held.draft || agentComposerNewId();
  changed();
  const { data, reason } = await uploadArtifact(held.draft, file);
  // Removed while it uploaded.
  if (!held.items.includes(entry)) return null;
  if (!data || !data.name) {
    held.items = held.items.filter((f) => f !== entry);
    changed();
    return { name: entry.name, reason: reason || 'the server returned no name' };
  }
  entry.name = data.name;
  entry.image = /\.(png|jpe?g|gif|webp)$/i.test(data.name);
  entry.src = data.url || null;
  // An agent can't watch a video: it gets what is said in it, and stills.
  if (entry.video) await newBoxReadVideo(held, entry, file, changed);
  entry.status = 'ready';
  changed();
  return null;
}

function newBoxRemoveFile(d, key) {
  if (d.busy) return;
  newBoxRecordDiscard(key);
  d.files.items = d.files.items.filter((f) => f.key !== key);
}

// The stored name without crowd's `drop-<8 hex>-`, as you know the file.
function newBoxFileLabel(f) {
  return f.name.replace(/^drop-[0-9a-f]{8}-/, '');
}

function newBoxRenderFiles(tray, d, changed) {
  const items = d.files.items;
  const busy = !!d.busy;
  const sig = JSON.stringify([busy, items.map((f) => [f.key, f.status, f.name, f.stage, f.note, f.seconds, f.poster])]);
  if (tray.__sig === sig) return;
  tray.__sig = sig;
  tray.replaceChildren();
  tray.hidden = !items.length;
  const notes = tray.parentNode.querySelector('.nb-video-note');
  notes.textContent = items.map((f) => f.note).filter(Boolean).join(' ');
  notes.hidden = !notes.textContent;
  for (const f of items) {
    const label = newBoxFileLabel(f);
    const chip = el('div', 'agent-attachment');
    chip.classList.toggle('uploading', f.status === 'uploading');
    chip.title = f.status === 'uploading' ? 'Uploading ' + label + '…' : label;
    if (f.video) {
      newBoxDrawVideoChip(chip, f, label);
    } else if (f.image && f.src) {
      const img = document.createElement('img');
      img.className = 'agent-attachment-thumb';
      img.src = f.src;
      img.alt = label;
      chip.appendChild(img);
    } else {
      chip.appendChild(el('span', 'agent-attachment-name', label));
    }
    const remove = el('button', 'agent-attachment-remove', '×');
    remove.type = 'button';
    remove.disabled = busy;
    remove.setAttribute('aria-label', 'Remove ' + label);
    remove.onclick = () => { newBoxRemoveFile(d, f.key); changed(); quickSpawnFocus(); };
    chip.appendChild(remove);
    tray.appendChild(chip);
  }
}

// The paperclip and its hidden input: a phone's only way to add a file.
function newBoxAttachControl(add) {
  const wrap = el('span', 'nb-attach-wrap');
  const picker = makeFilePicker('nb-file-input', add);
  const button = el('button', 'text-prompt-btn nb-attach');
  button.type = 'button';
  button.title = 'Attach files. You can also drop or paste them.';
  button.setAttribute('aria-label', 'Attach files');
  button.appendChild(icon('paperclip', 16));
  button.onclick = () => picker.click();
  wrap.append(button, picker);
  return wrap;
}

// A file dropped anywhere on the page while New is open attaches. Left alone, a
// drop beside the box would make the browser open the file in place of Crow.
function newBoxDropMark(on) {
  const box = document.querySelector('#board .qs-box');
  if (box) box.classList.toggle('drop-target', on);
}

function newBoxTakesDrop() {
  return !quickSpawnDraft.busy && !modalDialogOpen();
}

document.addEventListener('dragover', (e) => {
  if (!quickSpawnOnDraft() || !isFileDrag(e)) return;
  e.preventDefault();
  const ok = newBoxTakesDrop();
  e.dataTransfer.dropEffect = ok ? 'copy' : 'none';
  newBoxDropMark(ok);
});
document.addEventListener('dragleave', (e) => {
  // Between two elements of the page `relatedTarget` is the next one.
  if (!e.relatedTarget) newBoxDropMark(false);
});
document.addEventListener('drop', (e) => {
  newBoxDropMark(false);
  if (!quickSpawnOnDraft() || !isFileDrag(e)) return;
  e.preventDefault();
  if (newBoxTakesDrop()) quickSpawnAddFiles(Array.from(e.dataTransfer.files || []));
});
