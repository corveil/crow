// What an ACP agent asks, as Crow's runtime requests (crow#2041, ADR 0050),
// and what each answer sends back.
//
// - **An approval** (`session/request_permission`): a tool call and the
//   agent's own list of answers, each once or for good, for or against.
//   Crow's decisions are matched to that list; one the agent has no answer
//   for isn't offered. ACP doesn't say how long "always" lasts, so the
//   request names the agent's own words for it, and a profile's `optionScope`
//   says whether it ends with the session.
// - **A question** (`elicitation/create`): a form, from the agent or from an
//   MCP server through it.
// - **What only one agent asks** goes through its profile (`requests`), which
//   returns the same description.
//
// ACP has no field for a reason with a "no", so `supports_feedback` is false
// and a decline sent with words is refused: the operator would think the
// agent read them.

import { commandShown, cwdShown, formContent, formQuestions, argvCommand, lines, picked, requestCommand, sentence } from './codex-requests.mjs';
import { contentText, readToolCall } from './acp-events.mjs';
import { oneLine } from './runtime-events.mjs';

export const PERMISSION_METHOD = 'session/request_permission';
export const ELICITATION_METHOD = 'elicitation/create';

export const ACP_DECISIONS = Object.freeze(['accept', 'accept_for_session', 'accept_always', 'decline', 'cancel']);

const REQUEST_KINDS = { command: 'command', file_read: 'file_read', file_change: 'file_change' };
const CANCELLED = Object.freeze({ outcome: { outcome: 'cancelled' } });

function isRecord(v) { return !!v && typeof v === 'object' && !Array.isArray(v); }
function str(v) { return typeof v === 'string' ? v : ''; }

/** A decision as crowd or a caller spells it, or null. */
export function normalizeAcpDecision(d) {
  if (d === 'acceptForSession') return 'accept_for_session';
  if (d === 'acceptAlways') return 'accept_always';
  return ACP_DECISIONS.includes(d) ? d : null;
}

/**
 * @typedef {object} RequestDescription  What a request opens as, from here or from a profile's `requests`.
 * @property {string} kind                  The contract's request kind.
 * @property {string} [session]             The session that asks. Default: the request's own `sessionId`.
 * @property {string} [callId]              The tool call that waits for the answer.
 * @property {object} [call]                What the request says of that call, as a `tool_call_update` has it.
 * @property {string} [toolName]
 * @property {string} [reason]
 * @property {string} [command]
 * @property {string} [cwd]
 * @property {string[]} [offered]           Decisions offered. Left out for questions, which are answered or declined.
 * @property {object[]} [questions]
 * @property {boolean} [supportsFeedback]   The answer can carry the operator's words. Default false.
 * @property {Function} answer              `(decision, {feedback, answers}) => {result, decision?, answers?, interrupt?} | {error}`.
 *   `result` answers the agent's request. `interrupt`: Crow cancels the turn after it. It is also asked for `cancel` when
 *   nobody can answer any more, so it always has an answer for that.
 */

/** The agent's answers by the decision each is. */
function optionsByDecision(profile, options, params) {
  const by = {};
  const own = (Array.isArray(options) ? options : []).filter((o) => isRecord(o) && str(o.optionId));
  for (const o of own) {
    if (o.kind === 'allow_once') by.accept = by.accept || o;
    else if (o.kind === 'reject_once') by.decline = by.decline || o;
    else if (o.kind === 'allow_always') {
      const scope = profile.optionScope ? profile.optionScope(o, params) : 'always';
      if (scope === 'session') by.accept_for_session = by.accept_for_session || o;
      else if (scope === 'always') by.accept_always = by.accept_always || o;
    }
  }
  // A "no" that lasts is still a "no"; the request says that it lasts.
  if (!by.decline) by.decline = own.find((o) => o.kind === 'reject_always');
  return by;
}

/**
 * An approval, as the request it opens.
 * @param {object} [known]  What earlier updates said of the call.
 * @returns {RequestDescription}
 */
export function describePermission(profile, params, known = null) {
  const update = isRecord(params.toolCall) ? params.toolCall : {};
  const call = { ...known };
  for (const [key, value] of Object.entries(update)) if (value != null) call[key] = key === '_meta' ? { ...(known && known._meta), ...value } : value;
  const read = readToolCall(profile, call);
  const kind = REQUEST_KINDS[read.kind] || 'permission';
  const command = kind !== 'command' ? '' : Array.isArray(read.input.command) ? argvCommand(read.input.command) : str(read.input.command);
  const cwd = kind === 'command' ? str(read.input.cwd) || str(read.input.workdir) : '';
  const by = optionsByDecision(profile, params.options, params);
  const offered = ACP_DECISIONS.filter((d) => d === 'cancel' || by[d]);
  // Before a call runs, its content says what it is for.
  const about = (Array.isArray(call.content) ? call.content : []).filter((c) => isRecord(c) && c.type === 'content').map((c) => contentText(c.content));
  const title = str(call.title);
  const paths = [...new Set([...read.diffs.map((d) => d.path), ...(Array.isArray(call.locations) ? call.locations : []).map((l) => (isRecord(l) ? str(l.path) : ''))])].filter(Boolean);
  const named = (o) => `“${oneLine(str(o.name) || o.optionId, 300)}”`;
  return {
    kind, session: str(params.sessionId), callId: str(update.toolCallId) || undefined, call: update, toolName: read.name,
    reason: lines(
      title && title !== command && title !== read.name ? sentence(title) : '',
      ...about.map((t) => sentence(t)).filter((t) => t && t !== title),
      commandShown(command), cwdShown(cwd),
      kind.startsWith('file_') && paths.length ? sentence(`${paths.length === 1 ? 'File' : 'Files'}: ${paths.join(', ')}`) : '',
      kind === 'permission' && Object.keys(read.input).length ? sentence(`Arguments: ${JSON.stringify(read.input)}`) : '',
      by.accept_for_session ? `For the session: ${named(by.accept_for_session)}.` : '',
      by.accept_always ? `With accept_always, for good: ${named(by.accept_always)}.` : '',
      by.decline && by.decline.kind === 'reject_always' ? `Declining lasts too: ${named(by.decline)}.` : '',
      profile.rejectionEndsTurn ? `Declining ends ${profile.name}'s turn. It reads your next message as the reason.` : '',
    ),
    command: requestCommand(command), cwd: cwd || undefined, offered,
    answer: (decision) => (decision === 'cancel' ? { result: CANCELLED, decision, interrupt: true }
      : { result: { outcome: { outcome: 'selected', optionId: by[decision].optionId } }, decision }),
  };
}

/**
 * The form without the fields that only take the operator's own words
 * (`ownWordsField`), and which field each of those belongs to.
 */
function withoutOwnWords(profile, schema) {
  const props = isRecord(schema.properties) ? schema.properties : {};
  const wordsFor = new Map();
  for (const key of profile.ownWordsField ? Object.keys(props) : []) {
    const own = profile.ownWordsField(key, props);
    if (own && own !== key && isRecord(props[own])) wordsFor.set(key, own);
  }
  if (!wordsFor.size) return { shown: schema, wordsFor };
  const hidden = new Set(wordsFor.values());
  return { shown: { ...schema, properties: Object.fromEntries(Object.entries(props).filter(([key]) => !hidden.has(key))) }, wordsFor };
}

/** The answers with the operator's own words moved to the field that takes them. */
function placeOwnWords(questions, wordsFor, given) {
  const out = { ...given };
  for (const q of questions) {
    const own = wordsFor.get(q.id);
    if (!own) continue;
    // `picked` trims what was answered.
    const labels = q.options.map((o) => o.label.trim());
    const values = picked(given[q.id]);
    const known = values.filter((v) => labels.includes(v));
    const words = values.filter((v) => !labels.includes(v));
    if (!words.length) continue;
    out[own] = words.join('\n');
    if (known.length) out[q.id] = known; else delete out[q.id];
  }
  return out;
}

/** A form to fill in, or null for a kind of question Crow can't ask (a page to open). */
export function describeElicitation(profile, params) {
  const schema = params.requestedSchema;
  if (params.mode !== 'form' || !isRecord(schema)) return null;
  const { shown, wordsFor } = withoutOwnWords(profile, schema);
  const all = formQuestions(shown);
  const required = Array.isArray(schema.required) ? schema.required : [];
  const message = str(params.message).trim() || str(schema.description);
  // A question card wants an answer to each, and a form's card shows which can be left out.
  // A field with one for the operator's own words beside it is a question, whatever the form says it needs.
  const asQuestions = all.length > 0 && (all.length === 1 || all.every((q) => required.includes(q.id) || wordsFor.has(q.id)));
  const base = { session: str(params.sessionId), callId: str(params.toolCallId) || undefined };
  const turnedDown = (decision) => ({ result: { action: decision }, decision, ...(decision === 'cancel' ? { interrupt: true } : {}) });
  if (asQuestions) {
    // The card draws the questions only, so what the form says first goes in the first of them.
    const questions = all.map((q, i) => (i === 0 && message && message !== q.question
      ? { ...q, question: q.question === q.id && all.length === 1 ? message : `${message}\n\n${q.question}` } : q));
    return {
      ...base, kind: 'user_input', toolName: 'question', questions,
      answer: (decision, { answers } = {}) => {
        if (decision === 'decline' || decision === 'cancel') return turnedDown(decision);
        if (!isRecord(answers)) return { error: 'answers must be an object' };
        const given = {};
        for (const q of questions) {
          const v = Object.hasOwn(answers, q.id) ? answers[q.id] : Object.hasOwn(answers, q.question) ? answers[q.question] : undefined;
          if (!picked(v).length) return { error: `unanswered: ${q.question}` };
          given[q.id] = v;
        }
        const out = formContent(schema, placeOwnWords(questions, wordsFor, given));
        if (out.error) return out;
        // What the operator said is under the question they were asked.
        const said = wordsFor.size ? Object.fromEntries(questions.map((q) => [q.id, picked(given[q.id])])) : out.contract;
        return { result: { action: 'accept', content: out.content }, answers: said };
      },
    };
  }
  const oneClick = !formContent(schema, {}).error;
  return {
    ...base, kind: 'mcp_elicitation', toolName: 'question', reason: sentence(message) || `${profile.name} asks.`,
    questions: all.length ? all : undefined, offered: [...(oneClick ? ['accept'] : []), 'decline', 'cancel'],
    answer: (decision, { answers } = {}) => {
      if (decision === 'decline' || decision === 'cancel') return turnedDown(decision);
      const out = formContent(schema, answers);
      if (out.error) return out;
      return { result: { action: 'accept', content: out.content }, decision: 'accept', ...(Object.keys(out.contract).length ? { answers: out.contract } : {}) };
    },
  };
}

/** One of the agent's requests as a description, or null for one Crow doesn't handle. */
export function describeAcpRequest(profile, method, params, { callOf = () => null } = {}) {
  const p = isRecord(params) ? params : {};
  let desc = null;
  const session = (profile.requestSession && str(profile.requestSession(p))) || str(p.sessionId);
  if (method === PERMISSION_METHOD) {
    desc = { ...describePermission(profile, p, isRecord(p.toolCall) ? callOf(session, str(p.toolCall.toolCallId)) : null), session };
  } else if (method === ELICITATION_METHOD) {
    desc = describeElicitation(profile, p);
    if (desc) desc = { ...desc, session };
  }
  else if (Object.hasOwn(profile.requests, method)) desc = profile.requests[method](p);
  return desc && { session: str(p.sessionId), supportsFeedback: false, ...desc };
}

/**
 * The answer to `respond`: `{result, decision, …}`, or `{error}` for one
 * this request doesn't take.
 */
export function answerFor(desc, { decision: raw, feedback, answers }) {
  // A question's answers need no decision.
  const decision = raw == null && desc.questions && isRecord(answers) ? 'accept' : normalizeAcpDecision(raw);
  if (!decision) return { error: `decision must be one of ${ACP_DECISIONS.join(', ')} (got ${JSON.stringify(raw)})` };
  if (desc.offered && !desc.offered.includes(decision) && !(decision === 'accept' && desc.questions)) return { error: `${decision} is not offered for this request` };
  const words = str(feedback).trim();
  // Refused, not dropped: the operator would think the agent had read them.
  if (words && decision !== 'decline') return { error: `words go only with a decline: send the ${decision} without them, then your message` };
  if (words && !desc.supportsFeedback) return { error: 'the agent takes no reason with a decline: decline it, then send your message' };
  const out = desc.answer(decision, { feedback: words || undefined, answers });
  return out.error || !words ? out : { feedback: words, ...out };
}
