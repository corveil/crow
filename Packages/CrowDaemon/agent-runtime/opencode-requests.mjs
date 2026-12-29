// What OpenCode asks, as Crow's runtime requests (crow#2036, ADR 0050), and
// what each answer sends back.
//
// Two of OpenCode's things wait for the operator:
//
// - a **permission** (`permission.asked`): an action and what it acts on. It is
//   answered once (`once`), or turned down (`reject`). OpenCode's own `always`
//   writes a rule into its database that outlives the session, so Crow never
//   sends it: "for the session" is a rule of this session's own, which the
//   bridge adds before it answers `once`.
// - a **form** (`form.created`): the agent's `question` tool, or an MCP server's
//   elicitation. It is answered field by field, or cancelled.
//
// A decline always carries words, the operator's or Crow's own: with them the
// agent reads why and the turn goes on, without them OpenCode ends the turn.
// That is what `cancel` is for.

import { cwdShown, formContent, formQuestions, lines, picked, requestCommand, sentence, commandShown } from './codex-requests.mjs';
import { oneLine } from './runtime-events.mjs';

/** The decisions `respond` takes, as crowd and the contract name them. */
export const OPENCODE_DECISIONS = Object.freeze(['accept', 'accept_for_session', 'accept_always', 'decline', 'cancel']);
/** What the agent reads when the operator declines without a word. */
export const DECLINE_MESSAGE = 'The operator declined this. Don\'t try it again another way: go on without it, or ask what they want instead.';
export const QUESTION_DECLINE_MESSAGE = 'The operator didn\'t answer this question. Go on with your best judgment, and say what you assumed.';

const FILE_TOOLS = { read: 'file_read', glob: 'file_read', grep: 'file_read', edit: 'file_change', write: 'file_change', patch: 'file_change', shell: 'command' };

function isRecord(v) { return !!v && typeof v === 'object' && !Array.isArray(v); }
function str(v) { return typeof v === 'string' ? v : ''; }
function strings(v) { return Array.isArray(v) ? v.filter((x) => typeof x === 'string' && x) : []; }

/** A decision as crowd or a caller spells it, or null. */
export function normalizeOpencodeDecision(d) {
  if (d === 'acceptForSession') return 'accept_for_session';
  if (d === 'acceptAlways') return 'accept_always';
  return OPENCODE_DECISIONS.includes(d) ? d : null;
}

/**
 * The rules that allow what was asked for the rest of the session: the
 * patterns OpenCode would save, except a read's, whose pattern is every file:
 * the one it asked about (an `.env`, say) is what the operator allowed.
 */
export function sessionRules(ask) {
  const action = str(ask.action);
  const patterns = action === 'read' ? strings(ask.resources) : strings(ask.save);
  return action ? patterns.map((resource) => ({ action, resource, effect: 'allow' })) : [];
}

/** What "for the session" would allow, in words. */
function sessionShown(ask, rules, name) {
  if (!rules.length) return '';
  const what = rules.map((r) => r.resource);
  const all = what.includes('*');
  const allows = ask.action === 'edit' ? (all ? 'every file edit' : `edits to ${what.join(', ')}`)
    : ask.action === 'external_directory' ? `everything in ${what.map((w) => w.replace(/\/\*$/, '')).join(', ')}`
      : ask.action === 'read' ? `reading ${what.join(', ')}`
        : ask.action === 'shell' ? (all ? 'every command' : `commands like ${what.join(', ')}`)
          : all ? `every use of ${name}` : `${name} for ${what.join(', ')}`;
  return `For the session, it would allow ${allows}.`;
}

/**
 * A permission OpenCode asks for, as the contract request it opens.
 *
 * @param {object} ask    `permission.asked`'s data.
 * @param {object} [call] The tool call that needs it: `{tool, name, input}` (OpenCode's own tool name and input,
 *                        and the name its row has).
 * @returns `{native, kind, session, messageId, callId, toolName, reason, command, cwd, blockedPath, offered,
 *   supportsFeedback, waitItem, answer(decision, {feedback})}`. `answer` returns `{reply, rules, decision, feedback, ends}`.
 */
export function describePermission(ask, call = null) {
  const action = str(ask.action);
  const resources = strings(ask.resources);
  const input = call && isRecord(call.input) ? call.input : {};
  const tool = call ? str(call.tool) : '';
  const source = isRecord(ask.source) ? ask.source : {};
  const rules = sessionRules(ask);
  const outside = action === 'external_directory';
  const kind = action === 'shell' ? 'command' : action === 'read' ? 'file_read' : action === 'edit' ? 'file_change'
    : outside ? FILE_TOOLS[tool] || 'permission' : 'permission';
  // The whole command: OpenCode's resources are its parts, one by one.
  const command = kind === 'command' ? str(input.command) || resources.join(' && ') : '';
  const cwd = kind === 'command' ? str(input.workdir) : '';
  const offered = rules.length ? ['accept', 'accept_for_session', 'decline', 'cancel'] : ['accept', 'decline', 'cancel'];
  let what = '';
  if (outside) what = `It reaches outside the project, into ${resources.map((r) => r.replace(/\/\*$/, '')).join(', ')}`;
  else if (action === 'edit' && resources.length > 1) what = `Files: ${resources.join(', ')}`;
  else if (kind === 'permission' && resources.some((r) => r !== '*')) what = `${action}: ${resources.join(', ')}`;
  else if (kind === 'permission' && Object.keys(input).length) what = `Arguments: ${JSON.stringify(input)}`;
  return {
    native: { type: 'permission', id: str(ask.id), session: str(ask.sessionID) },
    kind, session: str(ask.sessionID), messageId: str(source.messageID) || null, callId: str(source.id) || null,
    toolName: (call && str(call.name)) || action,
    reason: lines(sentence(str(ask.message)), what ? sentence(what) : '', commandShown(command), cwdShown(cwd), sessionShown(ask, rules, (call && str(call.name)) || action)),
    command: requestCommand(command), cwd: cwd || undefined,
    // Only a path outside the project: a file in it is its call's own, and nothing blocked it.
    blockedPath: outside ? (resources[0] || '').replace(/\/\*$/, '') || undefined : undefined,
    offered, supportsFeedback: true, waitItem: true,
    files: isRecord(ask.metadata) && Array.isArray(ask.metadata.files) ? ask.metadata.files : null,
    answer: (decision, { feedback } = {}) => {
      if (decision === 'accept') return { reply: { decision: 'once' }, decision };
      if (decision === 'accept_for_session') return { reply: { decision: 'once' }, rules, decision };
      if (decision === 'decline') return { reply: { decision: 'reject', message: feedback || DECLINE_MESSAGE }, decision, feedback };
      return { reply: { decision: 'reject' }, decision: 'cancel', ends: true };
    },
  };
}

// --- Forms ---------------------------------------------------------------------

/** One of OpenCode's form fields as the JSON schema property codex-requests.mjs reads. */
function fieldSchema(field) {
  const out = { type: field.type === 'multiselect' ? 'array' : field.type };
  if (str(field.title)) out.title = field.title;
  if (str(field.description)) out.description = field.description;
  if (field.default !== undefined) out.default = field.default;
  const options = (Array.isArray(field.options) ? field.options : []).filter((o) => isRecord(o) && typeof o.value === 'string')
    .map((o) => ({ const: o.value, title: str(o.label) }));
  if (options.length && out.type === 'array') out.items = { oneOf: options };
  else if (options.length) out.oneOf = options;
  return out;
}

function fieldAsForm(field) {
  return { type: 'object', properties: { [field.key]: fieldSchema(field) }, required: field.required === true ? [field.key] : [] };
}

/** Whether a field's conditions hold for the answers so far: one that isn't active is neither asked for nor sent. */
function active(field, answer) {
  return (Array.isArray(field.when) ? field.when : []).every((w) => {
    if (!isRecord(w)) return true;
    const v = Object.hasOwn(answer, w.key) ? answer[w.key] : undefined;
    if (v === undefined) return false;
    const same = Array.isArray(v) ? v.includes(w.value) : v === w.value;
    return w.op === 'neq' ? !same : same;
  });
}

/** An answer to a field that takes the operator's own words too: an option by its label, else the words. */
function ownWords(field, given) {
  const options = (Array.isArray(field.options) ? field.options : []).filter(isRecord);
  const values = given.map((s) => {
    const o = options.find((x) => str(x.label).trim() === s) || options.find((x) => x.value === s);
    return o ? o.value : s;
  });
  return field.type === 'multiselect' ? values : values.join(', ');
}

/**
 * `answers` (per field, a string or a list of them) as OpenCode's `answer`
 * and the contract's, or `{error}`.
 */
export function formAnswer(fields, answers) {
  const given = isRecord(answers) ? answers : {};
  const answer = {};
  const contract = {};
  for (const field of fields) {
    if (!active(field, answer)) continue;
    const raw = Object.hasOwn(given, field.key) ? given[field.key] : undefined;
    const words = picked(raw);
    if (field.custom === true && words.length) {
      answer[field.key] = ownWords(field, words);
      contract[field.key] = words;
      continue;
    }
    const one = formContent(fieldAsForm(field), raw === undefined ? {} : { [field.key]: raw });
    if (one.error) return one;
    Object.assign(answer, one.content);
    Object.assign(contract, one.contract);
  }
  return { answer, contract };
}

/**
 * A form OpenCode shows, as the contract request it opens: the agent's own
 * questions (`user_input`), or an MCP server's (`mcp_elicitation`).
 */
export function describeForm(form) {
  const meta = isRecord(form.metadata) ? form.metadata : {};
  const fields = (Array.isArray(form.fields) ? form.fields : []).filter((f) => isRecord(f) && str(f.key));
  const question = meta.kind === 'question';
  const tool = isRecord(meta.tool) ? meta.tool : {};
  const server = str(meta.server);
  const links = fields.filter((f) => f.type === 'external');
  const asked = fields.filter((f) => f.type !== 'external' && f.hidden !== true);
  const questions = asked.map((f) => {
    const q = formQuestions(fieldAsForm(f))[0];
    const options = Array.isArray(f.options) ? f.options : [];
    // An elicitation's schema has no place for what each choice means; OpenCode's form does.
    return { ...q, options: q.options.map((o) => {
      const said = options.find((x) => isRecord(x) && str(x.label).trim() === o.label);
      return said && str(said.description) ? { ...o, description: said.description } : o;
    }) };
  });
  const base = {
    native: { type: 'form', id: str(form.id), session: str(form.sessionID) },
    kind: question ? 'user_input' : 'mcp_elicitation', session: str(form.sessionID),
    messageId: str(tool.messageID) || null, callId: str(tool.id) || null, mcpServer: server || null,
    toolName: question ? 'question' : server ? `mcp__${server}` : 'form', supportsFeedback: question, waitItem: true,
  };
  // OpenCode ends the turn for a question cancelled without words. An MCP server is only told `cancel`, so there the
  // bridge interrupts the turn.
  const turnedDown = (decision, feedback) => (decision === 'cancel' ? { cancel: {}, decision, ends: true, interrupt: !question }
    : { cancel: { message: feedback || QUESTION_DECLINE_MESSAGE }, decision, feedback });
  const reason = question ? '' : lines(sentence(str(meta.message) || str(form.title)), sentence(links.map((f) => str(f.url)).join(' ')));
  // A page to open: Crow can't follow it for the operator, so it can only be turned down.
  if (links.length || !fields.length) {
    return { ...base, reason, offered: ['decline', 'cancel'], answer: (decision, { feedback } = {}) => turnedDown(decision === 'cancel' ? 'cancel' : 'decline', feedback) };
  }
  const oneClick = !question && !formAnswer(fields, {}).error;
  return {
    ...base, reason, questions: questions.length ? questions : undefined,
    offered: question ? undefined : [...(oneClick ? ['accept'] : []), 'decline', 'cancel'],
    answer: (decision, { feedback, answers } = {}) => {
      if (decision === 'decline' || decision === 'cancel') return turnedDown(decision, feedback);
      if (question) {
        if (!isRecord(answers)) return { error: 'answers must be an object' };
        const missing = asked.find((f) => !picked(Object.hasOwn(answers, f.key) ? answers[f.key] : answers[str(f.description)]).length);
        if (missing) return { error: `unanswered: ${str(missing.description) || missing.key}` };
        // By the question's own words too, as the CLI may name it.
        const keyed = Object.fromEntries(asked.map((f) => [f.key, Object.hasOwn(answers, f.key) ? answers[f.key] : answers[str(f.description)]]));
        const out = formAnswer(fields, keyed);
        return out.error ? out : { answer: out.answer, answers: out.contract };
      }
      const out = formAnswer(fields, answers);
      if (out.error) return out;
      return { answer: out.answer, decision: 'accept', ...(Object.keys(out.contract).length ? { answers: out.contract } : {}) };
    },
  };
}

/** A line that names a request in a log or a notice. */
export function requestShown(desc) {
  return oneLine(`${desc.kind} ${desc.toolName || ''}`, 100);
}
