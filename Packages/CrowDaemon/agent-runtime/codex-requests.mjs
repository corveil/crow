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
// - `accept`, `decline` and `cancel` are Codex's own (`decline` lets the
//   turn go on without the action, `cancel` interrupts it). Where Codex has
//   no `cancel` (a permission request, a question), `cancel` declines and the
//   bridge interrupts the turn.
// - `accept_for_session` is Codex's `acceptForSession` (a permission
//   request's `session` scope, an MCP tool approval's `persist: "session"`).
//   `accept_always` is the same: ADR 0042 records no rule that outlives the
//   session. Crow never takes an amendment Codex proposes
//   (`acceptWithExecpolicyAmendment`): that writes a rule to the user's config.
// - A decline carries the operator's feedback only where Codex reads a
//   reason: the legacy approvals' `denied.rejection`. `supports_feedback`
//   says which.
// - An MCP elicitation that sends the user to a URL, or asks for a device
//   proof, is answered `cancel` whatever the decision: Crow can't follow it,
//   and Codex's browser plugin keeps a `decline` as a thread-wide denial of
//   the site. A form is accepted with the operator's answers to its fields,
//   else with their defaults.
// - A question (`request_user_input`) is answered per question id, as
//   `{answers: [...]}`. A secret answer goes to Codex but not into the
//   contract's `answers`.
//
// No code is copied from T3 Code; its CodexAdapter.ts (92faad2271) is where
// the URL elicitation's `cancel` and the legacy decision mapping were learned.

import { oneLine } from './runtime-events.mjs';

/** The decisions `respond` takes, as crowd and the contract name them. */
export const CODEX_DECISIONS = Object.freeze(['accept', 'accept_for_session', 'accept_always', 'decline', 'cancel']);
const ALL_OFFERED = Object.freeze(['accept', 'accept_for_session', 'decline', 'cancel']);
const ONCE_OFFERED = Object.freeze(['accept', 'decline', 'cancel']);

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
function picked(v) {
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
    const v = picked(answers[q.id] !== undefined ? answers[q.id] : answers[q.question]);
    if (!v.length) return { error: 'unanswered: ' + q.question };
    codex[q.id] = { answers: v };
    if (!secret.has(q.id)) contract[q.id] = v;
  }
  return { codex, contract };
}

// --- MCP elicitation forms ---------------------------------------------------------

/** A form field's choices: `[{label, value}]`, or null for a free answer. */
function fieldChoices(field) {
  const items = field.type === 'array' && isRecord(field.items) ? field.items : field;
  if (Array.isArray(items.oneOf) || Array.isArray(items.anyOf)) {
    return (items.oneOf || items.anyOf).filter((o) => isRecord(o) && o.const !== undefined)
      .map((o) => ({ label: str(o.title) || String(o.const), value: o.const }));
  }
  if (Array.isArray(items.enum)) {
    const names = Array.isArray(items.enumNames) ? items.enumNames : [];
    return items.enum.map((value, i) => ({ label: str(names[i]) || String(value), value }));
  }
  if (field.type === 'boolean') return [{ label: 'Yes', value: true }, { label: 'No', value: false }];
  return null;
}

/** The form's fields as questions, one per field, named by the field's key. */
export function formQuestions(schema) {
  const props = isRecord(schema) && isRecord(schema.properties) ? schema.properties : {};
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
    return q;
  });
}

/** One field's answer as the value the form takes, or `{error}`. */
function fieldValue(key, field, answer) {
  const choices = fieldChoices(field);
  const pick = (s) => {
    if (!choices) return { value: s };
    const c = choices.find((x) => x.label === s) || choices.find((x) => String(x.value) === s);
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
  if (field.type === 'number' || field.type === 'integer') {
    const n = Number(s);
    if (!Number.isFinite(n) || (field.type === 'integer' && !Number.isInteger(n))) return { error: `${key}: ${JSON.stringify(s)} isn't a${field.type === 'integer' ? 'n integer' : ' number'}` };
    return { value: n };
  }
  return pick(s);
}

/**
 * The form's content: each field the operator answered, else its default.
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
    const answer = picked(given[key] !== undefined ? given[key] : given[str(field.description) || str(field.title) || key]);
    if (answer.length) {
      const v = fieldValue(key, field, answer);
      if (v.error) return v;
      content[key] = v.value;
      contract[key] = answer;
    } else if (field.default !== undefined && field.default !== null) {
      content[key] = field.default;
    }
  }
  const missing = required.filter((k) => typeof k === 'string' && !(k in content));
  if (missing.length) return { error: `answer ${missing.join(', ')}: the form needs ${missing.length === 1 ? 'it' : 'them'}` };
  return { content, contract };
}

/** Whether a form can be accepted with no answers: every required field has a default. */
function fillsItself(schema) {
  return !formContent(schema, {}).error;
}

// --- Descriptions ----------------------------------------------------------------

/** What a permission request asks for, in a sentence. */
function permissionsAsked(p) {
  const fs = isRecord(p) && isRecord(p.fileSystem) ? p.fileSystem : {};
  const parts = [];
  const paths = (list) => (Array.isArray(list) ? list.filter((x) => typeof x === 'string' && x) : []);
  if (paths(fs.write).length) parts.push(`write access to ${paths(fs.write).join(', ')}`);
  if (paths(fs.read).length) parts.push(`read access to ${paths(fs.read).join(', ')}`);
  for (const e of Array.isArray(fs.entries) ? fs.entries : []) {
    if (!isRecord(e) || !isRecord(e.path)) continue;
    const where = str(e.path.path) || str(e.path.pattern) || str(e.path.value);
    if (where) parts.push(`${str(e.access) || 'access'} ${str(e.access) === 'deny' ? 'of' : 'access to'} ${where}`);
  }
  if (isRecord(p) && isRecord(p.network) && p.network.enabled === true) parts.push('network access');
  return parts;
}

function firstPath(p) {
  const fs = isRecord(p) && isRecord(p.fileSystem) ? p.fileSystem : {};
  for (const list of [fs.write, fs.read]) {
    if (Array.isArray(list) && typeof list[0] === 'string' && list[0]) return list[0];
  }
  return '';
}

function sentence(...parts) {
  return oneLine(parts.filter(Boolean).join(' '), 2000);
}

/** The persistence an MCP elicitation's `_meta` allows: `session`, `always`. */
function persistOf(meta) {
  const p = isRecord(meta) ? meta.persist : undefined;
  return new Set((typeof p === 'string' ? [p] : Array.isArray(p) ? p : []).filter((x) => typeof x === 'string'));
}

/** Answer a decision for a kind that has no `cancel`: decline, and the bridge interrupts the turn. */
function cancelInterrupts(decision) {
  return decision === 'cancel' ? { interrupt: true } : {};
}

/**
 * One request Codex sent, as the contract request it opens and the answers
 * Codex takes. Null for a method Crow doesn't answer (the bridge refuses it).
 *
 * Returns `{method, kind, thread, nativeTurnId, nativeItemId, approvalId,
 * mcp, toolName, reason, blockedPath, offered, supportsFeedback, questions,
 * waitItem, answer(decision, {feedback, answers})}`. `answer` returns
 * `{result, decision, feedback, answers, interrupt}` (`result` is Codex's
 * response, the rest what the contract records) or `{error}`.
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
        reason: sentence(str(p.reason), net && str(net.host) ? `Network access to ${net.host} (${str(net.protocol) || 'network'}).` : ''),
        // A human checkpoint starts no item of its own.
        waitItem: kind !== 'humanCommand',
        offered,
        answer: (decision) => ({ result: { decision: v2Decision(decision) }, decision }),
      };
    }
    case 'item/fileChange/requestApproval':
      return {
        ...base, kind: 'file_change', toolName: 'apply_patch', reason: sentence(str(p.reason)),
        blockedPath: str(p.grantRoot), offered: [...ALL_OFFERED],
        answer: (decision) => ({ result: { decision: v2Decision(decision) }, decision }),
      };
    case 'item/permissions/requestApproval': {
      const asked = permissionsAsked(p.permissions);
      const permissions = isRecord(p.permissions) ? p.permissions : {};
      return {
        ...base, kind: 'permission', toolName: 'request_permissions',
        reason: sentence(str(p.reason), asked.length ? `Codex asks for ${asked.join('; ')}.` : ''),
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
      const command = Array.isArray(p.command) ? p.command.filter((x) => typeof x === 'string').join(' ') : '';
      return {
        ...base, kind: 'command', thread: str(p.conversationId), nativeTurnId: null, nativeItemId: str(p.callId) || null,
        toolName: 'shell', reason: sentence(str(p.reason), command ? `Command: ${command}` : ''),
        offered: [...ALL_OFFERED], supportsFeedback: true,
        answer: (decision, { feedback } = {}) => legacyAnswer(decision, feedback),
      };
    }
    case 'applyPatchApproval': {
      const files = isRecord(p.fileChanges) ? Object.keys(p.fileChanges) : [];
      return {
        ...base, kind: 'file_change', thread: str(p.conversationId), nativeTurnId: null, nativeItemId: str(p.callId) || null,
        toolName: 'apply_patch', reason: sentence(str(p.reason), files.length ? `Files: ${files.join(', ')}` : ''),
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
    default: return { result: { decision: 'abort' }, decision: 'cancel' };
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
    // A URL to open, a device proof, or a form Crow can't read: nothing Crow can do but cancel.
    const what = mode === 'url' ? sentence(str(p.message), str(p.url))
      : mode === 'openai/userVerification' ? sentence(str(p.title), str(p.description))
        : sentence(str(p.message));
    return {
      ...out, reason: what, offered: ['cancel'],
      answer: () => ({ result: { action: 'cancel' }, decision: 'cancel' }),
    };
  }
  const questions = formQuestions(schema);
  const persist = persistOf(meta);
  const offered = [];
  if (fillsItself(schema)) {
    offered.push('accept');
    // Only a form with nothing to fill can be allowed for the session: it is a yes or no.
    if (!questions.length && persist.has('session')) offered.push('accept_for_session');
  }
  offered.push('decline', 'cancel');
  return {
    ...out, reason: sentence(str(p.message)), offered, questions: questions.length ? questions : undefined,
    answer: (decision, { answers } = {}) => {
      if (decision === 'decline' || decision === 'cancel') return { result: { action: decision }, decision };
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
