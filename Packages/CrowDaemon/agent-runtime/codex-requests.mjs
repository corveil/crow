// Codex's server requests as Crow's runtime requests (crow#1871, epic #1866;
// ADR 0042): what each one asks, as a contract request (ADR 0035), and the
// answer Codex takes for each decision the operator gives.
//
// `describeCodexRequest(method, params)` reads one request Codex sent and
// returns its description, or null for one Crow doesn't answer. The bridge
// (codex-bridge.mjs) opens the contract request from it through the
// translator, waits for crowd's `respond`, and sends Codex what `answer`
// returns. Every request is live: its answer goes back on the JSON-RPC
// request Codex is waiting on, so one the runner no longer holds can't be
// answered (CODEX_CAPABILITIES `approval_callbacks_are_live_only`).
//
// The decisions:
//
// - `accept`, `decline` and `cancel` are Codex's own: `decline` lets the
//   turn go on without the action, and `cancel` also stops the turn that
//   asked (the session's, or a subagent's when a subagent asked). Codex's
//   own `cancel` does that for a command and a file change (`answer` says
//   `codexInterrupts`). A permission request and a question have no
//   `cancel`, and an MCP elicitation's only skips that one request: there
//   the answer declines or cancels the request, and the bridge interrupts
//   the turn (`answer` says `interrupt`).
// - A decision the request doesn't offer (`offered`) is refused by the
//   bridge. A form with fields also takes `accept` with the answers to them.
// - `accept_for_session` is Codex's `acceptForSession` (a permission
//   request's `session` scope, an MCP tool approval's `persist: "session"`).
//   `accept_always` is the same: ADR 0042 records no rule that outlives the
//   session. Crow never takes an amendment Codex proposes
//   (`acceptWithExecpolicyAmendment`): that writes a rule to the user's config.
// - A decline carries the operator's feedback only where Codex reads a
//   reason: the legacy approvals' `denied.rejection`. `supports_feedback`
//   says which.
// - An MCP elicitation that sends the user to a URL, or asks for a device
//   proof, offers `decline` and `cancel`, and Codex gets `cancel` for both:
//   Crow can't follow it, and Codex's browser plugin keeps a `decline` as a
//   thread-wide denial of the site. Only the operator's `cancel` stops the
//   turn. A form is accepted with the operator's answers to its fields, else
//   with their defaults: each question carries its field's default and
//   whether the form requires it, and the request's reason names a default
//   a question can't carry, as it shows the arguments of an MCP tool call
//   Codex asks to approve. A field answered with nothing (`[]`) was emptied
//   on purpose and gets no default (crow#1873 review).
// - Everything an accept grants is in the request: the command (as Codex
//   sends it, which with an `approvalId` may be one of several under one
//   item) and its working directory, the permissions a command or a
//   permission request asks for (special paths by name), and the root a
//   file change asks to write under for the session. What Crow can't
//   describe, the request says it can't.
// - A request holds its call's row `waiting` only when it is about starting
//   it. A stdin approval (`writeStdin`) or a subcommand's (a command with an
//   `approvalId`) is about a process already running, whose row stays
//   `running` whatever the answer, as onReview treats their reviews.
// - A question (`request_user_input`) is answered per question id, as
//   `{answers: [...]}`. A secret answer goes to Codex but not into the
//   contract's `answers`.
//
// No code is copied from T3 Code; its CodexAdapter.ts (92faad2271) is where
// the URL elicitation's `cancel` and the legacy decision mapping were learned.

import { commandLine } from './codex-events.mjs';
import { oneLine, redactSecrets } from './runtime-events.mjs';

/** The decisions `respond` takes, as crowd and the contract name them. */
export const CODEX_DECISIONS = Object.freeze(['accept', 'accept_for_session', 'accept_always', 'decline', 'cancel']);
const ALL_OFFERED = Object.freeze(['accept', 'accept_for_session', 'decline', 'cancel']);
const ONCE_OFFERED = Object.freeze(['accept', 'decline', 'cancel']);
/** A request Crow can only turn down: Codex gets `cancel` either way. */
const REFUSE_OFFERED = Object.freeze(['decline', 'cancel']);

/** The most of a command a request shows: past this it says how much it left out. */
export const REQUEST_COMMAND_MAX = 8000;

/** What Codex reads when a legacy approval is declined without feedback. */
export const LEGACY_DECLINE_REASON = 'The operator declined this.';

function isRecord(v) { return !!v && typeof v === 'object' && !Array.isArray(v); }
function str(v) { return typeof v === 'string' ? v : ''; }

/** A decision as crowd or a caller spells it, or null. */
export function normalizeCodexDecision(d) {
  if (d === 'acceptForSession') return 'accept_for_session';
  if (d === 'acceptAlways') return 'accept_always';
  return CODEX_DECISIONS.includes(d) ? d : null;
}

/**
 * What a command approval offers: Codex's `availableDecisions`, less the
 * amendments Crow never takes. `decline` is always offered (Codex takes it
 * even when it doesn't list it: ADR 0042's probe); with no list, all four.
 */
export function offeredForCommand(available, kind) {
  if (kind === 'humanCommand') return [...ONCE_OFFERED];
  if (!Array.isArray(available)) return [...ALL_OFFERED];
  const has = (d) => available.includes(d);
  return ALL_OFFERED.filter((d) => (d === 'decline' ? true
    : d === 'accept_for_session' ? has('acceptForSession') : has(d)));
}

// --- Questions -----------------------------------------------------------------

function contractQuestion(q, fallbackId) {
  const out = {
    id: str(q.id) || fallbackId,
    question: str(q.question) || str(q.header) || str(q.id) || 'Question',
    multi_select: false,
    options: (Array.isArray(q.options) ? q.options : [])
      .filter((o) => isRecord(o) && str(o.label))
      .map((o) => (str(o.description) ? { label: o.label, description: o.description } : { label: o.label })),
  };
  if (str(q.header) && str(q.header) !== out.question) out.header = q.header;
  return out;
}

/** An answer as the strings it holds: one string, or a list of them. */
export function picked(v) {
  if (typeof v === 'string') v = [v];
  return Array.isArray(v) ? v.filter((x) => typeof x === 'string' && x.trim()).map((x) => x.trim()) : [];
}

/**
 * `answers` (per question id, or per question text) as Codex's
 * `{answers: {<id>: {answers: [...]}}}` and the contract's `{<id>: [...]}`,
 * or `{error}` naming the first question left unanswered.
 */
export function codexAnswers(questions, secret, answers) {
  if (!isRecord(answers)) return { error: 'answers must be an object' };
  const codex = {};
  const contract = {};
  for (const q of questions) {
    const v = picked(own(answers, q.id) !== undefined ? own(answers, q.id) : own(answers, q.question));
    if (!v.length) return { error: 'unanswered: ' + q.question };
    codex[q.id] = { answers: v };
    if (!secret.has(q.id)) contract[q.id] = v;
  }
  return { codex, contract };
}

// --- MCP elicitation forms ---------------------------------------------------------

/** `o[key]` when `o` has it as its own, else undefined: a field named `constructor` isn't the object's. */
function own(o, key) {
  return Object.prototype.hasOwnProperty.call(o, key) ? o[key] : undefined;
}

/**
 * A form field's choices: `[{label, value}]`, or null for a free answer.
 * Each label is its own: an answer names a choice by it.
 */
function fieldChoices(field) {
  const items = field.type === 'array' && isRecord(field.items) ? field.items : field;
  if (Array.isArray(items.oneOf) || Array.isArray(items.anyOf)) {
    return distinctLabels((items.oneOf || items.anyOf).filter((o) => isRecord(o) && o.const !== undefined)
      .map((o) => ({ label: choiceLabel(str(o.title), o.const), value: o.const })));
  }
  if (Array.isArray(items.enum)) {
    const names = Array.isArray(items.enumNames) ? items.enumNames : [];
    return distinctLabels(items.enum.map((value, i) => ({ label: choiceLabel(str(names[i]), value), value })));
  }
  if (field.type === 'boolean') return [{ label: 'Yes', value: true }, { label: 'No', value: false }];
  return null;
}

/**
 * A choice's label: its title, else its value. One that would read blank
 * ("" or spaces) reads "(blank)": an answer arrives trimmed, and a blank one
 * is no answer, so it couldn't be drawn or picked (crow#1873 review).
 */
function choiceLabel(title, value) {
  if (title.trim()) return title;
  const s = String(value);
  return s.trim() ? s : '(blank)';
}

/**
 * Choices whose labels read the same (a server's records that share a name,
 * crow#1873 review) each get their value after the label, "Web (id1)", so
 * the card tells them apart and an answer names the one picked; two that
 * still read the same get their place.
 */
function distinctLabels(choices) {
  const key = (c) => c.label.trim();
  const counts = (list) => list.reduce((m, c) => m.set(key(c), (m.get(key(c)) || 0) + 1), new Map());
  const first = counts(choices);
  const named = choices.map((c) => (first.get(key(c)) > 1
    ? { label: `${key(c)} (${typeof c.value === 'string' ? c.value : JSON.stringify(c.value)})`, value: c.value } : c));
  const second = counts(named);
  return named.map((c, i) => (second.get(key(c)) > 1 ? { label: `${key(c)} #${i + 1}`, value: c.value } : c));
}

/**
 * The form's fields as questions, one per field, named by the field's key,
 * each with its default as an answer reads it, for the card to fill in, and
 * `required` when the form needs it.
 */
export function formQuestions(schema) {
  const props = isRecord(schema) && isRecord(schema.properties) ? schema.properties : {};
  const required = isRecord(schema) && Array.isArray(schema.required) ? schema.required : [];
  return Object.entries(props).filter(([, f]) => isRecord(f)).map(([key, field]) => {
    const choices = fieldChoices(field);
    const title = str(field.title);
    const description = str(field.description);
    const q = {
      id: key,
      question: description || title || key,
      multi_select: field.type === 'array',
      options: (choices || []).map((c) => ({ label: c.label })),
    };
    if (title && description) q.header = title;
    const fill = fillableDefault(field);
    if (fill) q.default = fill;
    if (required.includes(key)) q.required = true;
    return q;
  });
}

/**
 * A field's default as the answers that send it, or null: one a choice or a
 * plain value (a string, number or boolean) reads as, which `fieldValue`
 * turns back into the same value. An object or a value no choice has isn't
 * filled in; the reason still names it. Nor is a free-text list's value with
 * a line break: the card's box takes one value a line, so an edit would
 * split it (crow#1873 review).
 */
function fillableDefault(field) {
  if (field.default === undefined || field.default === null) return null;
  const values = Array.isArray(field.default) ? field.default : [field.default];
  if (!values.length || !values.every((v) => ['string', 'number', 'boolean'].includes(typeof v))) return null;
  if (field.type === 'array' && !fieldChoices(field) && values.some((v) => String(v).includes('\n'))) return null;
  const words = defaultWords(field);
  for (let i = 0; i < values.length; i += 1) {
    const v = fieldValue('', field, [words[i]]);
    const back = field.type === 'array' && !v.error ? v.value[0] : v.value;
    if (v.error || back !== values[i]) return null;
  }
  return words;
}

/** One field's answer as the value the form takes, or `{error}`. */
function fieldValue(key, field, answer) {
  const choices = fieldChoices(field);
  const pick = (s) => {
    if (!choices) return { value: s };
    // The card sends a label: matched as it is, then trimmed, since an answer
    // arrives trimmed, and only then a value, which the CLI may give, so a
    // padded label never lands on the choice whose value it reads as
    // (crow#1873 review).
    const c = choices.find((x) => x.label === s)
      || choices.find((x) => typeof s === 'string' && String(x.label).trim() === s.trim())
      || choices.find((x) => String(x.value) === s);
    return c ? { value: c.value } : { error: `${key}: pick one of ${choices.map((x) => x.label).join(', ')}` };
  };
  if (field.type === 'array') {
    const out = [];
    for (const s of answer) {
      const one = pick(s);
      if (one.error) return one;
      out.push(one.value);
    }
    return { value: out };
  }
  const s = answer[0];
  // A number with choices is picked as any choice is, by its title
  // (crow#1873 review); only a free one is read as a number.
  if (!choices && (field.type === 'number' || field.type === 'integer')) {
    const n = Number(s);
    if (!Number.isFinite(n) || (field.type === 'integer' && !Number.isInteger(n))) return { error: `${key}: ${JSON.stringify(s)} isn't a${field.type === 'integer' ? 'n integer' : ' number'}` };
    return { value: n };
  }
  return pick(s);
}

/**
 * The form's content: each field the operator answered, by the field's key,
 * else its default. Only its own key answers a field: a title or description
 * that reads as another field's key doesn't take that field's answer
 * (crow#1873 review). A field answered with nothing was emptied on purpose:
 * it gets no default, and a check-box field is sent as `[]`.
 * `{content, contract}` or `{error}` naming a required field left empty.
 */
export function formContent(schema, answers) {
  const props = isRecord(schema) && isRecord(schema.properties) ? schema.properties : {};
  const required = isRecord(schema) && Array.isArray(schema.required) ? schema.required : [];
  const given = isRecord(answers) ? answers : {};
  const content = {};
  const contract = {};
  for (const [key, field] of Object.entries(props)) {
    if (!isRecord(field)) continue;
    const raw = own(given, key);
    const answer = picked(raw);
    if (answer.length) {
      const v = fieldValue(key, field, answer);
      if (v.error) return v;
      content[key] = v.value;
      contract[key] = answer;
    } else if (raw !== undefined) {
      if (field.type === 'array') {
        content[key] = [];
        contract[key] = [];
      }
    } else if (field.default !== undefined && field.default !== null) {
      // Recorded too: the resolved request says what was sent.
      content[key] = field.default;
      contract[key] = defaultWords(field);
    }
  }
  const missing = required.filter((k) => typeof k === 'string' && own(content, k) === undefined);
  if (missing.length) return { error: `answer ${missing.join(', ')}: the form needs ${missing.length === 1 ? 'it' : 'them'}` };
  return { content, contract };
}

/** A field's default as answers read: a choice by its label, anything else as it is or as JSON. */
function defaultWords(field) {
  const choices = fieldChoices(field);
  const one = (v) => {
    const c = choices && choices.find((x) => x.value === v);
    if (c) return c.label;
    return typeof v === 'string' ? v : JSON.stringify(v);
  };
  return Array.isArray(field.default) ? field.default.map(one) : [one(field.default)];
}

/**
 * Each field's default as `key = value` (the value as sent, in JSON) that its
 * question can't carry as `default`: a question's own fills in its field.
 */
function formDefaults(schema) {
  const props = isRecord(schema) && isRecord(schema.properties) ? schema.properties : {};
  return Object.entries(props)
    .filter(([, f]) => isRecord(f) && f.default !== undefined && f.default !== null && !fillableDefault(f))
    .map(([key, f]) => `${key} = ${oneLine(JSON.stringify(f.default), 500)}`);
}

/** Whether a form can be accepted with no answers: every required field has a default. */
function fillsItself(schema) {
  return !formContent(schema, {}).error;
}

// --- Descriptions ----------------------------------------------------------------

/** A permission profile's keys Crow reads; any other is named as one it can't describe. */
const PROFILE_KEYS = new Set(['fileSystem', 'network']);
const FILE_SYSTEM_KEYS = new Set(['read', 'write', 'entries', 'globScanMaxDepth']);
const ACCESS_MODES = new Set(['read', 'write', 'deny']);

/** A special path (`FileSystemSpecialPath`) in words, or null for one Crow doesn't know. */
function specialPathWords(v) {
  if (!isRecord(v)) return null;
  const sub = str(v.subpath);
  switch (v.kind) {
    case 'root': return 'the whole filesystem (/)';
    case 'minimal': return 'the minimal system paths';
    case 'project_roots': return sub ? `${sub} in each project root` : 'the project roots';
    case 'tmpdir': return 'the temporary directory ($TMPDIR)';
    case 'slash_tmp': return '/tmp';
    default: return null;
  }
}

/** A `FileSystemPath` in words, or null for one Crow can't read. */
function pathWords(path) {
  if (!isRecord(path)) return null;
  if (path.type === 'path') return str(path.path) || null;
  if (path.type === 'glob_pattern') return str(path.pattern) ? `files matching ${path.pattern}` : null;
  if (path.type === 'special') return specialPathWords(path.value);
  return null;
}

/** What Crow can't describe, shown as it came. */
function raw(v) {
  let json = '';
  try { json = JSON.stringify(v); } catch (_) { json = String(v); }
  return oneLine(json, 300);
}

/**
 * What a permission profile (a permission request's, or a command's
 * `additionalPermissions`) grants: `{granted, unknown}`, each a list of
 * phrases. `unknown` is what Crow can't describe, as it came.
 */
export function permissionsAsked(p) {
  const granted = [];
  const unknown = [];
  if (!isRecord(p)) return { granted, unknown: p == null ? unknown : [raw(p)] };
  for (const [key, v] of Object.entries(p)) {
    if (v != null && !PROFILE_KEYS.has(key)) unknown.push(`${key}: ${raw(v)}`);
  }
  if (p.fileSystem != null && !isRecord(p.fileSystem)) unknown.push(`fileSystem: ${raw(p.fileSystem)}`);
  const fs = isRecord(p.fileSystem) ? p.fileSystem : {};
  for (const [key, v] of Object.entries(fs)) {
    if (v != null && !FILE_SYSTEM_KEYS.has(key)) unknown.push(`fileSystem.${key}: ${raw(v)}`);
  }
  for (const mode of ['write', 'read']) {
    const list = fs[mode];
    if (list == null) continue;
    const items = Array.isArray(list) ? list : [list];
    const paths = items.filter((x) => typeof x === 'string' && x);
    if (paths.length) granted.push(`${mode} access to ${paths.join(', ')}`);
    if (paths.length !== items.length) unknown.push(`fileSystem.${mode}: ${raw(list)}`);
  }
  if (fs.entries != null && !Array.isArray(fs.entries)) unknown.push(`fileSystem.entries: ${raw(fs.entries)}`);
  for (const e of Array.isArray(fs.entries) ? fs.entries : []) {
    const where = isRecord(e) ? pathWords(e.path) : null;
    const access = isRecord(e) ? str(e.access) : '';
    if (!where || !ACCESS_MODES.has(access)) { unknown.push(raw(e)); continue; }
    granted.push(access === 'deny' ? `no access to ${where}` : `${access} access to ${where}`);
  }
  if (p.network != null) {
    if (!isRecord(p.network)) {
      unknown.push(`network: ${raw(p.network)}`);
    } else {
      if (p.network.enabled === true) granted.push('network access');
      for (const [key, v] of Object.entries(p.network)) {
        if (v != null && key !== 'enabled') unknown.push(`network.${key}: ${raw(v)}`);
      }
    }
  }
  return { granted, unknown };
}

/** `permissionsAsked` as sentences: `lead` ("Codex asks for") names what is granted. */
function permissionSentences(lead, p) {
  const { granted, unknown } = permissionsAsked(p);
  const out = [];
  if (granted.length) out.push(`${lead} ${granted.join('; ')}.`);
  if (unknown.length) {
    out.push(`${granted.length ? 'It also asks for' : lead} what Crow can't describe, so read it before you approve: ${unknown.join('; ')}.`);
  }
  return out.join(' ');
}

/** The path a permission profile names first, for `blocked_path`: a write, else a read. */
function firstPath(p) {
  const fs = isRecord(p) && isRecord(p.fileSystem) ? p.fileSystem : {};
  for (const list of [fs.write, fs.read]) {
    if (Array.isArray(list) && typeof list[0] === 'string' && list[0]) return list[0];
  }
  for (const access of ['write', 'read']) {
    for (const e of Array.isArray(fs.entries) ? fs.entries : []) {
      if (!isRecord(e) || e.access !== access || !isRecord(e.path)) continue;
      if (e.path.type === 'path' && str(e.path.path)) return e.path.path;
      const kind = e.path.type === 'special' && isRecord(e.path.value) ? e.path.value.kind : '';
      if (kind === 'root') return '/';
      if (kind === 'slash_tmp') return '/tmp';
    }
  }
  return '';
}

/**
 * A request's `command` field (crow#1873): the command as Codex sent it,
 * secrets redacted, its first REQUEST_COMMAND_MAX characters (the reason's
 * `Command` line says how many it left out), or undefined.
 */
export function requestCommand(command) {
  const text = redactSecrets(command).trim();
  return text ? text.slice(0, REQUEST_COMMAND_MAX) : undefined;
}

/**
 * A command line for a request: `Command: …` with its line breaks kept, the
 * first REQUEST_COMMAND_MAX characters of a longer one saying so.
 */
export function commandShown(command) {
  const text = redactSecrets(command).trim();
  if (!text) return '';
  if (text.length <= REQUEST_COMMAND_MAX) return `Command: ${text}`;
  return `Command (the first ${REQUEST_COMMAND_MAX} of its ${text.length} characters): ${text.slice(0, REQUEST_COMMAND_MAX)}`;
}

/** One argument as a shell would need it written. */
function shellQuote(arg) {
  if (/^[A-Za-z0-9_@%+=:,./-]+$/.test(arg)) return arg;
  return `'${arg.replace(/'/g, "'\\''")}'`;
}

/**
 * A legacy approval's argv as the script it runs: a shell's `-c` script as
 * it is (line breaks kept), else the words quoted as a shell would need them.
 */
export function argvCommand(argv) {
  const words = Array.isArray(argv) ? argv.filter((x) => typeof x === 'string') : [];
  if (words.length === 3 && /^(?:\S*\/)?(?:ba|z|da|k)?sh$/.test(words[0]) && /^-l?c$/.test(words[1])) return words[2];
  return words.map(shellQuote).join(' ');
}

/** The working directory line of a command's request. */
export function cwdShown(cwd) {
  return str(cwd) ? `Working directory: ${oneLine(cwd, 1000)}` : '';
}

/** What a file change's `grantRoot` asks, in a sentence. */
function grantRootShown(root) {
  return str(root) ? sentence(`It asks to write anywhere under ${root} for the rest of the session.`) : '';
}

/** A request's reason: one line per part, each part already in words. */
export function lines(...parts) {
  return parts.filter(Boolean).join('\n');
}

/** Parts of a reason as one line. Its cap is past anything a grant names in practice: a cut one ends in an ellipsis. */
export function sentence(...parts) {
  return oneLine(parts.filter(Boolean).join(' '), 16000);
}

/** The persistence an MCP elicitation's `_meta` allows: `session`, `always`. */
function persistOf(meta) {
  const p = isRecord(meta) ? meta.persist : undefined;
  return new Set((typeof p === 'string' ? [p] : Array.isArray(p) ? p : []).filter((x) => typeof x === 'string'));
}

/** A `cancel` Codex's answer doesn't stop the turn for: the bridge interrupts the turn that asked. */
function cancelInterrupts(decision) {
  return decision === 'cancel' ? { interrupt: true } : {};
}

/** A `cancel` Codex's own answer stops the turn for: the bridge only notes it. */
function cancelByCodex(decision) {
  return decision === 'cancel' ? { codexInterrupts: true } : {};
}

/**
 * One request Codex sent, as the contract request it opens and the answers
 * Codex takes. Null for a method Crow doesn't answer (the bridge refuses it).
 *
 * Returns `{method, kind, thread, nativeTurnId, nativeItemId, approvalId,
 * mcp, toolName, reason, command, cwd, blockedPath, offered, supportsFeedback, questions,
 * waitItem, answer(decision, {feedback, answers})}`. `answer` returns
 * `{result, decision, feedback, answers, interrupt, codexInterrupts}` or
 * `{error}`: `result` is Codex's response, `decision`, `feedback` and
 * `answers` what the contract records, `interrupt` that the bridge must stop
 * the turn that asked, and `codexInterrupts` that Codex's answer stops it.
 */
export function describeCodexRequest(method, params) {
  const p = isRecord(params) ? params : {};
  const base = {
    method, thread: str(p.threadId), nativeTurnId: str(p.turnId) || null, nativeItemId: str(p.itemId) || null,
    approvalId: str(p.approvalId) || null, supportsFeedback: false, waitItem: true,
  };
  switch (method) {
    case 'item/commandExecution/requestApproval': {
      const kind = str(p.kind) || 'command';
      const net = isRecord(p.networkApprovalContext) ? p.networkApprovalContext : null;
      const offered = offeredForCommand(p.availableDecisions, kind);
      return {
        ...base, kind: 'command', toolName: kind === 'writeStdin' ? 'write_stdin' : 'shell',
        reason: lines(
          sentence(str(p.reason), net && str(net.host) ? `Network access to ${net.host} (${str(net.protocol) || 'network'}).` : ''),
          // What this command runs with, beyond the sandbox: an accept grants it too.
          sentence(permissionSentences('It also asks for', p.additionalPermissions)),
          // As Codex sent it (with an `approvalId` it may differ from its item's), the shell left out as on the row.
          commandShown(commandLine({ command: str(p.command) })),
          cwdShown(p.cwd),
        ),
        // The command this approval is about, which the card leads with: with
        // an `approvalId` it isn't its item's, and a stdin approval's is the
        // running process it writes to (crow#1873).
        command: requestCommand(commandLine({ command: str(p.command) })), cwd: str(p.cwd) || undefined,
        blockedPath: firstPath(p.additionalPermissions),
        // Only a command's own approval comes before it runs. A human
        // checkpoint starts no item; a stdin or subcommand approval
        // (`approvalId`) is about a process already running, which an answer
        // or none leaves running.
        waitItem: kind === 'command' && !base.approvalId,
        offered,
        answer: (decision) => ({ result: { decision: v2Decision(decision) }, decision, ...cancelByCodex(decision) }),
      };
    }
    case 'item/fileChange/requestApproval':
      return {
        ...base, kind: 'file_change', toolName: 'apply_patch',
        reason: lines(sentence(str(p.reason)), grantRootShown(p.grantRoot)),
        blockedPath: str(p.grantRoot), offered: [...ALL_OFFERED],
        answer: (decision) => ({ result: { decision: v2Decision(decision) }, decision, ...cancelByCodex(decision) }),
      };
    case 'item/permissions/requestApproval': {
      const permissions = isRecord(p.permissions) ? p.permissions : {};
      return {
        ...base, kind: 'permission', toolName: 'request_permissions',
        reason: sentence(str(p.reason), permissionSentences('Codex asks for', p.permissions)),
        blockedPath: firstPath(p.permissions), offered: [...ALL_OFFERED], waitItem: false,
        answer: (decision) => {
          if (decision === 'accept' || decision === 'accept_for_session') {
            return { result: { permissions, scope: decision === 'accept' ? 'turn' : 'session' }, decision };
          }
          return { result: { permissions: {}, scope: 'turn' }, decision, ...cancelInterrupts(decision) };
        },
      };
    }
    case 'item/tool/requestUserInput': {
      const raw = Array.isArray(p.questions) ? p.questions.filter(isRecord) : [];
      const questions = raw.map((q, i) => contractQuestion(q, `q${i + 1}`));
      const secret = new Set(raw.map((q, i) => (q.isSecret === true ? questions[i].id : null)).filter(Boolean));
      return {
        ...base, kind: 'user_input', toolName: 'request_user_input', questions, offered: undefined, waitItem: false,
        answer: (decision, { answers } = {}) => {
          if (decision === 'decline' || decision === 'cancel') {
            return { result: { answers: {} }, decision, ...cancelInterrupts(decision) };
          }
          const out = codexAnswers(questions, secret, answers);
          if (out.error) return out;
          // An answered question records its answers, not a decision (as Claude's does).
          return { result: { answers: out.codex }, answers: out.contract };
        },
      };
    }
    case 'mcpServer/elicitation/request':
      return elicitation(base, p);
    case 'execCommandApproval': {
      return {
        ...base, kind: 'command', thread: str(p.conversationId), nativeTurnId: null, nativeItemId: str(p.callId) || null,
        toolName: 'shell', reason: lines(sentence(str(p.reason)), commandShown(argvCommand(p.command)), cwdShown(p.cwd)),
        command: requestCommand(argvCommand(p.command)), cwd: str(p.cwd) || undefined,
        offered: [...ALL_OFFERED], supportsFeedback: true,
        answer: (decision, { feedback } = {}) => legacyAnswer(decision, feedback),
      };
    }
    case 'applyPatchApproval': {
      const files = isRecord(p.fileChanges) ? Object.keys(p.fileChanges) : [];
      return {
        ...base, kind: 'file_change', thread: str(p.conversationId), nativeTurnId: null, nativeItemId: str(p.callId) || null,
        toolName: 'apply_patch',
        reason: lines(sentence(str(p.reason), files.length ? `Files: ${files.join(', ')}` : ''), grantRootShown(p.grantRoot)),
        blockedPath: str(p.grantRoot), offered: [...ALL_OFFERED], supportsFeedback: true,
        answer: (decision, { feedback } = {}) => legacyAnswer(decision, feedback),
      };
    }
    default:
      return null;
  }
}

function v2Decision(decision) {
  return decision === 'accept_for_session' ? 'acceptForSession' : decision;
}

function legacyAnswer(decision, feedback) {
  switch (decision) {
    case 'accept': return { result: { decision: 'approved' }, decision };
    case 'accept_for_session': return { result: { decision: 'approved_for_session' }, decision };
    case 'decline': return { result: { decision: { denied: { rejection: feedback || LEGACY_DECLINE_REASON } } }, decision, feedback };
    default: return { result: { decision: 'abort' }, decision: 'cancel', codexInterrupts: true };
  }
}

/** An MCP server's elicitation (`mcpServer/elicitation/request`). */
function elicitation(base, p) {
  const server = str(p.serverName) || 'mcp';
  const meta = isRecord(p._meta) ? p._meta : {};
  const mode = str(p.mode) || 'form';
  const toolApproval = meta.codex_approval_kind === 'mcp_tool_call';
  const tool = toolApproval ? str(meta.tool_name) : '';
  const out = {
    ...base, kind: 'mcp_elicitation', nativeItemId: null, approvalId: null,
    mcp: { server, tool: tool || null }, toolName: tool ? `mcp__${server}__${tool}` : `mcp__${server}`,
  };
  const schema = mode === 'form' || mode === 'openai/form' || mode === 'openaiForm' ? p.requestedSchema : null;
  if (!isRecord(schema) || !isRecord(schema.properties)) {
    // A URL to open, a device proof, or a form Crow can't read: Crow can only
    // turn it down, and Codex gets `cancel` (a `decline` would deny the site
    // for the thread). The operator's `cancel` also stops the turn.
    const what = mode === 'url' ? sentence(str(p.message), str(p.url))
      : mode === 'openai/userVerification' ? sentence(str(p.title), str(p.description))
        : sentence(str(p.message));
    return {
      ...out, reason: what, offered: [...REFUSE_OFFERED],
      answer: (decision) => ({ result: { action: 'cancel' }, decision: decision === 'decline' ? 'decline' : 'cancel', ...cancelInterrupts(decision) }),
    };
  }
  const questions = formQuestions(schema);
  const persist = persistOf(meta);
  const offered = [];
  const oneClick = fillsItself(schema);
  if (oneClick) {
    offered.push('accept');
    // Only a form with nothing to fill can be allowed for the session: it is a yes or no.
    if (!questions.length && persist.has('session')) offered.push('accept_for_session');
  }
  offered.push('decline', 'cancel');
  // What an accept sends that the form doesn't show: a default no question
  // carries (the rest fill in their fields), and a tool call's arguments.
  const defaults = formDefaults(schema);
  const sends = defaults.length ? `A field you leave unanswered gets its default: ${defaults.join(', ')}.` : '';
  const args = toolApproval && meta.tool_params !== undefined && meta.tool_params !== null
    ? `Arguments: ${oneLine(JSON.stringify(meta.tool_params), REQUEST_COMMAND_MAX)}` : '';
  return {
    ...out, reason: lines(sentence(str(p.message)), sentence(sends), args), offered, questions: questions.length ? questions : undefined,
    answer: (decision, { answers } = {}) => {
      // Codex's own `cancel` only skips this request: the bridge stops the turn.
      if (decision === 'decline' || decision === 'cancel') return { result: { action: decision }, decision, ...cancelInterrupts(decision) };
      const filled = formContent(schema, answers);
      if (filled.error) return filled;
      const result = { action: 'accept', content: filled.content };
      if (decision === 'accept_for_session') result._meta = { persist: 'session' };
      const recorded = { result, decision };
      if (Object.keys(filled.contract).length) recorded.answers = filled.contract;
      return recorded;
    },
  };
}
