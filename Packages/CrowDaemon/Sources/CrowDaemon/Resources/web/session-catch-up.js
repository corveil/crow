'use strict';
// Crow web UI — Catch up on an idle work session (crow#1829, trial flag
// `skills.catchUp`).
//
// With the flag on, an open work session's menu has Catch up, and an active or
// paused work row whose last model call is CATCH_UP_IDLE_DAYS or more ago draws
// a Catch up button. Both open a new Manager through the New Manager dialog,
// as the board's Cascade does, seeded with `/crow-catch-up --session <id>` and
// a pointer to the installed SKILL.md for a harness that doesn't run
// `.claude/skills/` (ADR 0015). The Manager reads the session through `crow`,
// `git -C` and `gh`. Nothing is sent into the idle session, so a large one
// isn't made to re-read its context (crow#1499) and a stopped runner isn't
// started (crow#1685). With the flag off none of this runs.

const CATCH_UP_FLAG_KEY = 'skills.catchUp';
let skillsCatchUpOn = false;
// A row offers Catch up once its last model call is this old.
const CATCH_UP_IDLE_DAYS = 3;
// Where the scaffolder installs the skill, relative to the development root.
const CATCH_UP_SKILL_PATH = '.claude/skills/crow-catch-up/SKILL.md';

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
function catchUpRowOffered(s, now) {
  if (!catchUpOffered(s) || s.status === 'inReview') return false;
  const idle = catchUpIdleSeconds(s, now != null ? now : Date.now());
  return idle != null && idle >= CATCH_UP_IDLE_DAYS * 86400;
}

// The Manager's name: one per session, so a second press finds it.
function catchUpManagerName(s) {
  return ('catch up ' + (s.name || s.id)).slice(0, 120);
}

// A live catch-up Manager for the session, or null.
function catchUpManagerFor(s) {
  const name = catchUpManagerName(s);
  return sessions.find((m) => m.kind === 'manager' && m.name === name
    && m.status !== 'completed' && m.status !== 'archived') || null;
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

// Catch up: go to the session's live catch-up Manager, or start one.
function catchUpSession(s) {
  s = latestSession(s);
  const running = catchUpManagerFor(s);
  if (running) { selectSession(running.id); return; }
  const name = catchUpManagerName(s);
  openNewManagerDialog({
    title: 'Catch up on ' + s.name,
    hint: 'Starts a new Manager, “' + name + '”, that checks whether this session’s work still matters:'
      + ' its PR, its ticket, what landed on its base, and teammates’ PRs. It proposes DROP or CONTINUE, and asks'
      + ' you before it closes, comments on or settles anything. Nothing is sent into ' + s.name + '.',
    okLabel: 'Start catch-up',
    workspace: catchUpWorkspaceHint(s),
    params: { name, prompt: catchUpBrief(s) },
    onCreated: async (result) => {
      await refreshSessions();
      if (result && result.session_id) selectSession(result.session_id);
    },
  });
}

// The session menu's item, while the flag is on.
function catchUpMenuItems(s) {
  if (!catchUpOffered(s)) return [];
  return [{ label: catchUpManagerFor(s) ? 'Go to catch-up' : 'Catch up…', action: () => catchUpSession(s) }];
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
