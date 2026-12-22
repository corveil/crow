'use strict';
// Crow web UI — Catch up on an idle work session (crow#1829, trial flag
// `skills.catchUp`).
//
// With the flag on, an open work session's menu has Catch up…, and an active
// or paused work row whose last model call is CATCH_UP_IDLE_DAYS or more ago
// draws a Catch up button. Each press is a fresh check: it opens the New
// Manager dialog, as the board's Cascade does, and starts a Manager seeded with
// `/crow-catch-up --session <id>` and a pointer to the installed SKILL.md for
// a harness that doesn't run `.claude/skills/` (ADR 0015). The Manager reads
// the session through `crow`, `git -C` and `gh`. Nothing is sent into the idle
// session, so a large one isn't made to re-read its context (crow#1499) and a
// stopped runner isn't started (crow#1685). With the flag off none of this
// runs.
//
// Each catch-up Manager carries a custom link to the session it checks,
// `crow://session/<id>`, the way a Scratch item records its Manager's id: a
// session's earlier catch-ups are found by that id, never by name, since two
// sessions can share a name. The header draws only http(s) links, so the
// marker isn't shown. The menu offers the latest live one as Open earlier
// catch-up.

const CATCH_UP_FLAG_KEY = 'skills.catchUp';
let skillsCatchUpOn = false;
// A row offers Catch up once its last model call is this old.
const CATCH_UP_IDLE_DAYS = 3;
// Where the scaffolder installs the skill, relative to the development root.
const CATCH_UP_SKILL_PATH = '.claude/skills/crow-catch-up/SKILL.md';
// The link a catch-up Manager carries to the session it checks.
const CATCH_UP_LINK_PREFIX = 'crow://session/';

// The sessions Catch up reads: open work sessions. The skill stops on a
// Manager, review or job, and has nothing to catch up on a finished one.
function catchUpOffered(s) {
  return skillsCatchUpOn && !!s && s.kind === 'work'
    && (s.status === 'active' || s.status === 'paused' || s.status === 'inReview');
}

// Seconds since the session's last model call, as of `now`, or null when its
// transcript gave none (contextIdleSeconds, session-row.js).
function catchUpIdleSeconds(s, now) {
  const c = s && s.context;
  if (!c || typeof c !== 'object') return null;
  return contextIdleSeconds(c, now);
}

// The row's button: an active or paused work session idle for
// CATCH_UP_IDLE_DAYS or more, the sessions `/crow-catch-up --stale` lists.
// Not on a row the sidebar shows as settled or snoozed: the operator, or a
// catch-up's own DROP, already set it aside. Its menu still has Catch up….
function catchUpRowOffered(s, now) {
  if (!catchUpOffered(s) || s.status === 'inReview') return false;
  if (isSettledRow(s) || snoozedInSidebar(s)) return false;
  const idle = catchUpIdleSeconds(s, now != null ? now : Date.now());
  return idle != null && idle >= CATCH_UP_IDLE_DAYS * 86400;
}

// The link that marks a Manager as a catch-up of `s`.
function catchUpLinkURL(s) {
  return CATCH_UP_LINK_PREFIX + s.id;
}

// The live catch-up Managers of `s`, found by the link to its id, oldest
// first (the order `list-sessions` gives).
function catchUpManagersFor(s) {
  const url = catchUpLinkURL(s);
  return sessions.filter((m) => m.kind === 'manager'
    && m.status !== 'completed' && m.status !== 'archived'
    && (m.links || []).some((l) => l.url === url));
}

// The latest live catch-up Manager of `s`, or null.
function catchUpManagerFor(s) {
  const all = catchUpManagersFor(s);
  return all.length ? all[all.length - 1] : null;
}

// The new Manager's name: `catch up <session>`, with ` (2)`, ` (3)`… when a
// Manager already has it (an earlier catch-up, or another session's of the
// same name), so the sidebar tells them apart.
function catchUpManagerName(s) {
  const base = ('catch up ' + (s.name || s.id)).slice(0, 120);
  const taken = new Set(sessions.filter((m) => m.kind === 'manager').map((m) => m.name));
  if (!taken.has(base)) return base;
  let n = 2;
  while (taken.has(base + ' (' + n + ')')) n += 1;
  return base + ' (' + n + ')';
}

// The workspace the session's worktree is in: a worktree is always
// `{devRoot}/{workspace}/{dir}` (CROW-1396), so it is the parent folder's
// name. The dialog preselects it when it is a configured workspace, so the
// Manager uses the same gateway and transcript upload as the session.
function catchUpWorkspaceHint(s) {
  const parts = String((s && s.worktree_path) || '').replace(/\/+$/, '').split('/');
  return parts.length >= 3 ? parts[parts.length - 2] || null : null;
}

// The Manager's first prompt, built like Scratch's Ticket brief: say what to
// do, the slash command on its own line, and the SKILL.md pointer.
function catchUpBrief(s) {
  return [
    'You are catching up on the Crow work session "' + s.name + '" (' + s.id + ') from this Manager. '
      + 'The operator pressed Catch up: check whether its work still matters. '
      + 'Start now: run the `crow-catch-up` skill on it.',
    '',
    '/crow-catch-up --session ' + s.id,
    '',
    'Read that session through `crow`, `git -C` and `gh` only, and send nothing into it: no `crow send`, '
      + 'no message, nothing typed into its terminal. If this harness does not run `.claude/skills/` skills '
      + 'as slash commands, read `' + CATCH_UP_SKILL_PATH + '` under the Crow development root and follow it '
      + 'with the same arguments.',
  ].join('\n');
}

// Catch up: a fresh check in a new Manager, every time. An earlier catch-up
// read the session and the PRs as they were then, and the point is whether the
// work still matters now; the dialog says when an earlier one is still open.
function catchUpSession(s) {
  s = latestSession(s);
  const name = catchUpManagerName(s);
  const earlier = catchUpManagerFor(s);
  openNewManagerDialog({
    title: 'Catch up on ' + s.name,
    hint: 'Starts a new Manager, “' + name + '”, that checks whether this session’s work still matters:'
      + ' its PR, its ticket, what landed on its base, and teammates’ PRs. It proposes DROP or CONTINUE, and asks'
      + ' you before it closes, comments on or settles anything. Nothing is sent into ' + s.name + '.'
      + (earlier ? ' An earlier catch-up, “' + earlier.name + '”, is still open; this one checks again from now.' : ''),
    okLabel: 'Start catch-up',
    workspace: catchUpWorkspaceHint(s),
    params: { name, prompt: catchUpBrief(s) },
    onCreated: async (result) => {
      if (result && result.session_id) {
        // Mark the Manager as this session's catch-up. If it fails, the
        // Manager runs the same; only Open earlier catch-up won't find it.
        try {
          await rpc('add-link', {
            session_id: result.session_id, label: 'Catch up: ' + s.name,
            url: catchUpLinkURL(s), type: 'custom',
          });
        } catch (_) { /* best effort */ }
      }
      await refreshSessions();
      if (result && result.session_id) selectSession(result.session_id);
    },
  });
}

// The session menu's items, while the flag is on: a fresh Catch up…, and the
// latest earlier catch-up while its Manager is open.
function catchUpMenuItems(s) {
  if (!catchUpOffered(s)) return [];
  const items = [{ label: 'Catch up…', action: () => catchUpSession(s) }];
  const earlier = catchUpManagerFor(s);
  if (earlier) items.push({ label: 'Open earlier catch-up', action: () => selectSession(earlier.id) });
  return items;
}

// The row's button. In the badge line, so a touch screen has it too.
function catchUpRowButton(s) {
  const b = el('button', 'row-catch-up', 'Catch up');
  b.type = 'button';
  b.title = 'Idle for ' + CATCH_UP_IDLE_DAYS + ' days or more. Check in a new Manager whether this work still matters.';
  b.setAttribute('aria-label', 'Catch up on ' + s.name);
  b.onclick = (e) => {
    e.stopPropagation();
    catchUpSession(latestSession(s));
  };
  return b;
}
