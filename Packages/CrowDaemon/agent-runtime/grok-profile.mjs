// Grok Build's profile for the shared ACP client (crow#2042, ADR 0050
// decision 2): what `grok agent stdio` does its own way. What each part rests
// on was seen on 1.0.122 and 2.0.31, except where it says "from the public
// source" (docs/agent-harness-matrix.md, "Grok Build over ACP").
//
// - **The brief** goes in `_meta.rules`, each time a session is made or
//   opened. A text block didn't work: Grok joins it to the operator's words.
//   With it go `yoloMode` and `autoMode`, both false:
//   they keep a user's own "always approve" default out of a Crow session.
// - **One process, one session.** `--no-leader` keeps a user's `[cli]
//   use_leader` from handing the session to a process they share, which would
//   have neither this environment nor the relay.
// - **Behind a gateway** Grok holds a loopback token, never the key: it runs
//   commands with its own environment, and on 2.x a command can read a
//   parent's. `launchThroughGateway` says what else keeps it on the relay.
// - **Its secrets stay its own.** `x.ai/auth/getBearerToken` and
//   `x.ai/getApiKey` return them, and Crow never asks either (a test holds
//   every request the runner sends to a list). Nor does it read `auth.json`.

import { homedir } from 'node:os';
import { isAbsolute, join } from 'node:path';
import { readFileSync } from 'node:fs';
import { failureOf } from './acp-events.mjs';
import { defineAcpProfile } from './acp-profile.mjs';
import { describeElicitation } from './acp-requests.mjs';
import { lines, picked } from './codex-requests.mjs';
import { GROK_VERSION_FLOORS } from './grok-versions.mjs';
import { readGatewayModels, relayOptions, relayProxyExemption, startGatewayRelay } from './opencode-relay.mjs';
import { GROK_CAPABILITIES, oneLine } from './runtime-events.mjs';

/** 2.x starts a service of its own for each client: 5 seconds as a rule, and over a minute on a busy Mac. crowd waits longer than this. */
export const GROK_LOAD_TIMEOUT_MS = 120_000;
/** Every model id the relay gives Grok starts with this, so one that does can only be the relay's. */
export const GATEWAY_MODEL_PREFIX = 'crow-corveil/';
/** A question waits for the operator, not for Grok's 30 minutes. A year was accepted. */
const QUESTION_TIMEOUT_SECS = String(365 * 24 * 60 * 60);
export const GROK_SIGN_IN_HELP = 'Run `grok login` in a terminal, or set XAI_API_KEY, then send your message again.';

/** What Grok reads for a key or an address. Behind a gateway each is the relay's or gone. */
const ROUTE_ENV = [
  'XAI_API_KEY', 'GROK_CODE_XAI_API_KEY', 'GROK_DEPLOYMENT_KEY', 'GROK_XAI_API_BASE_URL', 'GROK_CLI_CHAT_PROXY_BASE_URL', 'GROK_MODELS_BASE_URL',
  'GROK_MODELS_LIST_URL',
];
/** A setting that says where models are asked. An MCP server's address is `url`, so it isn't one. */
const OWN_ROUTE_RE = /^(?!\s*#).*?(?<![A-Za-z0-9_-])["']?((?:api_|models_|xai_api_|cli_chat_proxy_)?base_url|models_list_url|models_endpoint)["']?\s*=/m;

const SUBAGENT_STATUS = { completed: 'completed', failed: 'failed' };

function isRecord(v) { return !!v && typeof v === 'object' && !Array.isArray(v); }
function str(v) { return typeof v === 'string' ? v : ''; }
function meta(v) { return isRecord(v) && isRecord(v._meta) ? v._meta : {}; }

/** Grok's own folder. */
export function grokHome(env = process.env) {
  const own = str(env.GROK_HOME).trim();
  return own && isAbsolute(own) ? own : join(env.HOME || homedir(), '.grok');
}

/** Every config file Grok merges, from the public source. */
export function grokConfigFiles(env = process.env) {
  const home = grokHome(env);
  return [
    '/etc/grok/managed_config.toml', join(home, 'managed_config.toml'), join(home, 'config.toml'), join(home, 'requirements.toml'),
    '/etc/grok/requirements.toml',
  ];
}

/**
 * Why Grok's own settings could take a session around the gateway, or null.
 * A `[model.<name>]` entry with an address of its own keeps it and its key
 * whatever Crow passes, and a subagent or `/model` can choose it; an
 * `[endpoints]` address wins over Crow's.
 */
export function ownRouteProblem(env = process.env, readFile = (p) => readFileSync(p, 'utf8')) {
  for (const file of grokConfigFiles(env)) {
    let text;
    try {
      text = readFile(file);
    } catch (e) {
      if (e && (e.code === 'ENOENT' || e.code === 'ENOTDIR')) continue;
      return `Crow can't read ${file} (${oneLine(String((e && e.message) || e), 200)}), so it can't tell that Grok Build stays on the workspace's gateway.`;
    }
    const found = OWN_ROUTE_RE.exec(text);
    if (found) {
      return `${file} sets ${found[1]}, which can send Grok Build's model requests around the workspace's gateway. Remove it, or use a workspace without a gateway.`;
    }
    if (text.includes(GATEWAY_MODEL_PREFIX)) return `${file} names a model that starts with ${GATEWAY_MODEL_PREFIX}, which is Crow's own name for the gateway's models. Rename it.`;
  }
  return null;
}

/**
 * The relay's answer to `GET /v1/models`. Each entry carries its own address
 * and token. A signed-in 1.0.122 sends its sign-in to that address and not the
 * token, so the address is the one that needs none, and the relay drops the
 * sign-in.
 */
export function gatewayModels(models, { openUrl, token }) {
  return models.map((m) => ({
    id: `${GATEWAY_MODEL_PREFIX}${m.id}`, object: 'model', model: m.id, name: str(m.display_name) || str(m.name) || m.id,
    // Without it 2.x asks for the Responses API, which the gateway doesn't have for every model.
    apiBackend: 'chat_completions', baseUrl: openUrl, apiKey: token,
    ...(Number.isInteger(m.context_length) && m.context_length > 0 ? { contextWindow: m.context_length } : {}),
  }));
}

/**
 * The relay's id for the operator's model. Crow always names one: Grok's own
 * default can be a model that isn't the gateway's.
 */
export function gatewayModelFor(models, chosen) {
  const ids = models.map((m) => m.id);
  const has = `It has: ${oneLine(ids.join(', '), 500)}`;
  if (chosen) {
    const id = chosen.startsWith(GATEWAY_MODEL_PREFIX) ? chosen.slice(GATEWAY_MODEL_PREFIX.length) : chosen;
    if (!ids.includes(id)) throw new Error(`the workspace's gateway has no model ${oneLine(id, 100)}. ${has}`);
    return `${GATEWAY_MODEL_PREFIX}${id}`;
  }
  const own = ids.find((id) => /(^|\/)grok-(?!.*(image|video|embed))/i.test(id));
  if (!own) throw new Error(`the workspace's gateway offers no Grok model, so choose the model this session runs on. ${has}`);
  return `${GATEWAY_MODEL_PREFIX}${own}`;
}

function childEnv(env) {
  return { ...env, GROK_ASK_USER_QUESTION_TIMEOUT_SECS: QUESTION_TIMEOUT_SECS };
}

/**
 * Behind a gateway, everything Grok asks a model goes to the runner's relay:
 *
 * - `--xai-api-base-url`, `GROK_XAI_API_BASE_URL` and `XAI_API_KEY` are the
 *   relay's. With the flag alone, 1.0.122 also asked api.x.ai once.
 * - The relay lists the gateway's models itself, each with an address and
 *   the token of the relay's, under ids nothing else gives (GATEWAY_MODEL_PREFIX).
 * - A signed-in Grok asks its vendor's proxy for models, titles and more,
 *   with the operator's sign-in. That address is the relay's closed one: it
 *   lists the same models and answers nothing else.
 * - No proxy of the user's stands between Grok and the relay.
 * - A config that names an address of its own fails the start.
 */
async function launchThroughGateway({ env, runnerEnv, options, sessionId, crowVersion, log, timeoutMs }, { startRelay, readModels, readFile }) {
  const problem = ownRouteProblem(env, readFile);
  if (problem) throw new Error(problem);
  const relay = await startRelay(relayOptions({ gateway: options.gateway, env: runnerEnv, sessionId, crowVersion, log }));
  try {
    const models = await readModels({ url: relay.url, token: relay.token, timeoutMs, name: 'Grok Build' });
    // 2.x asks for a model by its id here, and 1.x by its `model`.
    relay.serveModels(gatewayModels(models, relay), Object.fromEntries(models.map((m) => [`${GATEWAY_MODEL_PREFIX}${m.id}`, m.id])));
    const own = childEnv(env);
    for (const name of ROUTE_ENV) delete own[name];
    // The closed address is a secret, so it goes in the environment and not in the arguments, which every user of the machine can read.
    Object.assign(own, { XAI_API_KEY: relay.token, GROK_XAI_API_BASE_URL: relay.url, GROK_CLI_CHAT_PROXY_BASE_URL: relay.closedUrl }, relayProxyExemption(env));
    return {
      args: ['agent', '--no-leader', '--xai-api-base-url', relay.url, 'stdio'], env: own, modelFor: (m) => gatewayModelFor(models, m), dispose: () => relay.close(),
    };
  } catch (e) {
    relay.close();
    throw e;
  }
}

// --- What Grok asks its own way ----------------------------------------------

function interrupting(decision) { return decision === 'cancel' ? { interrupt: true } : {}; }

/** Finishing a plan. `approved` leaves plan mode and the turn goes on; `cancelled` stays in it, with the words. */
function exitPlanMode(p) {
  // 2.x's plan starts with its name and todo list as YAML, which it wrote for itself.
  const whole = str(p.planContent).trim();
  const plan = whole.replace(/^---\r?\n[\s\S]*?\r?\n---(\r?\n|$)/, '').trim() || whole;
  return {
    kind: 'permission', callId: str(p.toolCallId) || undefined, toolName: 'exit_plan_mode', reason: plan || 'Grok Build wants to leave plan mode. It wrote no plan.',
    offered: ['accept', 'decline', 'cancel'],
    // Without a plan Grok drops the words.
    supportsFeedback: !!plan,
    answer: (decision, { feedback } = {}) => ({
      result: { outcome: decision === 'accept' ? 'approved' : 'cancelled', ...(feedback ? { feedback } : {}) }, decision, ...interrupting(decision),
    }),
  };
}

/** Its questions. An answer in the operator's own words is "Other", with the words in a note. */
function askUserQuestion(p) {
  const asked = (Array.isArray(p.questions) ? p.questions : []).filter((q) => isRecord(q) && str(q.question));
  if (!asked.length) return null;
  const labels = (q) => (Array.isArray(q.options) ? q.options : []).filter((o) => isRecord(o) && str(o.label));
  const questions = asked.map((q, i) => ({
    id: `q${i}`, question: q.question, multi_select: q.multiSelect === true,
    options: labels(q).map((o) => ({ label: o.label, ...(str(o.description) ? { description: o.description } : {}) })),
  }));
  return {
    kind: 'user_input', callId: str(p.toolCallId) || undefined, toolName: 'question', questions,
    answer: (decision, { answers } = {}) => {
      if (decision === 'decline' || decision === 'cancel') return { result: { outcome: 'cancelled' }, decision, ...interrupting(decision) };
      if (!isRecord(answers)) return { error: 'answers must be an object' };
      const given = {};
      const annotations = {};
      const contract = {};
      for (const [i, q] of asked.entries()) {
        const { id } = questions[i];
        const values = picked(Object.hasOwn(answers, id) ? answers[id] : Object.hasOwn(answers, q.question) ? answers[q.question] : undefined);
        if (!values.length) return { error: `unanswered: ${q.question}` };
        const known = values.filter((v) => labels(q).some((o) => o.label === v));
        const words = values.filter((v) => !known.includes(v));
        // Grok keys answers by the question's text, so two that read the same share one.
        given[q.question] = [...new Set([...(given[q.question] || []), ...known, ...(words.length ? ['Other'] : [])])];
        if (words.length) annotations[q.question] = { notes: lines(annotations[q.question] && annotations[q.question].notes, ...words) };
        contract[id] = values;
      }
      return { result: { outcome: 'accepted', answers: given, ...(Object.keys(annotations).length ? { annotations } : {}) }, answers: contract };
    },
  };
}

/** An MCP server's form: ACP's, with the answer under another name. A page to open is refused, as ACP's is. */
function mcpElicit(profile, p) {
  const desc = describeElicitation(profile, p);
  if (!desc) return null;
  const server = oneLine(str(p.serverName), 100);
  return {
    ...desc, ...(server && desc.reason ? { reason: `The MCP server ${server} asks: ${desc.reason}` } : {}),
    answer: (decision, words) => {
      const out = desc.answer(decision, words);
      if (out.error) return out;
      const { action, ...rest } = out.result;
      return { ...out, result: { outcome: action, ...rest } };
    },
  };
}

// --- What Grok says its own way ----------------------------------------------

function read(method, p) {
  const u = isRecord(p.update) ? p.update : {};
  if (method === 'session/update') {
    const facts = [];
    // 2.x names the parent's call with the subagent's first update, and both name the subagent once that call is done.
    if (str(meta(u).taskCallId)) facts.push({ type: 'subagent', session: p.sessionId, call: u._meta.taskCallId });
    if (isRecord(u.rawOutput) && str(u.rawOutput.subagent_id)) facts.push({ type: 'subagent', session: u.rawOutput.subagent_id, parent: p.sessionId, call: u.toolCallId });
    return facts;
  }
  switch (u.sessionUpdate) {
    case 'subagent_spawned': return [{ type: 'subagent', session: u.child_session_id, parent: p.sessionId }];
    case 'subagent_finished': return [{ type: 'subagent_ended', session: u.child_session_id, status: SUBAGENT_STATUS[u.status] || 'cancelled' }];
    case 'auto_compact_completed': return [{ type: 'compacted' }];
    case 'auto_compact_failed': return [{ type: 'notice', level: 'warning', code: 'compaction_failed', text: `Grok Build couldn't compact the conversation: ${str(u.error) || str(u.reason) || str(u.message) || 'it gave no reason'}` }];
    case 'retry_state':
      // The failure that ends the retries fails the turn, which says why.
      return u.type !== 'retrying' ? [] : [{ type: 'notice', level: 'warning', code: 'api_retry', text: `Grok Build is retrying the model request: ${str(u.reason) || 'it failed'}`,
        data: { attempt: u.attempt, max_retries: u.max_retries } }];
    case 'image_dropped':
      return [{ type: 'notice', level: 'warning', code: 'image_dropped', text: (Array.isArray(u.notes) ? u.notes : []).filter(str).join(' ') || 'Grok Build left an image out of the message.' }];
    case 'model_auto_switched':
      return [{ type: 'notice', level: 'warning', code: 'model_switched', text: `Grok Build moved the session from ${str(u.previous_model_id) || 'its model'} to ${str(u.new_model_id) || 'another'}: ${str(u.reason) || 'it gave no reason'}` }];
    // A subagent's own end comes the same way on 1.x. It isn't the operator's turn: acp-history.mjs reads this for the session it replays.
    case 'turn_completed': return u.stop_reason === 'interrupted' ? [{ type: 'turn_ended', status: 'interrupted' }] : [];
    default: return [];
  }
}

function tool(call) {
  const own = isRecord(meta(call)['x.ai/tool']) ? meta(call)['x.ai/tool'] : {};
  const out = {};
  if (str(own.name)) out.name = own.name;
  if (own.name === 'spawn_subagent' || own.name === 'Task') out.kind = 'task';
  if (isRecord(call.rawOutput) && Number.isInteger(call.rawOutput.exit_code)) out.exitCode = call.rawOutput.exit_code;
  return out;
}

function usage(answer) {
  // Not the counts beside it: those leave out earlier calls on 1.x, and subagents on 2.x.
  const u = meta(answer).usage;
  return isRecord(u) ? { input: u.inputTokens, read: u.cachedReadTokens, write: u.cacheCreationTokens, output: u.outputTokens, reasoning: u.reasoningTokens } : null;
}

function failure(e) {
  const status = isRecord(e.data) ? e.data.http_status : null;
  if (Number.isInteger(status)) return failureOf({ status, code: e.code, message: e.rpcText });
  // A rate limit that outlasted the retries has a code of its own.
  return e.code === -32003 ? failureOf({ status: 429, code: e.code, message: e.rpcText }) : null;
}

/** Put a message into the running turn. `content` carries images, and its text wins over `text`. */
function steer({ sessionId, commandId, prompt }) {
  const text = prompt.filter((b) => b.type === 'text').map((b) => b.text).join('\n');
  return ['_x.ai/interject', { sessionId, text, interjectionId: commandId, ...(prompt.some((b) => b.type !== 'text') ? { content: prompt } : {}) }];
}

/** @param {object} [deps]  What a test replaces. */
export function createGrokProfile({ startRelay = startGatewayRelay, readModels = readGatewayModels, readFile = undefined } = {}) {
  const profile = defineAcpProfile({
    id: 'grok', name: 'Grok Build', capabilities: GROK_CAPABILITIES, versionFloors: [...GROK_VERSION_FLOORS],
    versionOf: (answer) => str(meta(answer).agentVersion) || null, signInHelp: GROK_SIGN_IN_HELP, loadTimeoutMs: GROK_LOAD_TIMEOUT_MS, gateway: true,
    launch: (o) => (o.options.gateway ? launchThroughGateway(o, { startRelay, readModels, readFile })
      : { args: ['agent', '--no-leader', 'stdio'], env: childEnv(o.env) }),
    // 1.x takes both and never lists them. Accept edits is a start flag, and 2.x's only.
    modes: { default: 'default', plan: 'plan' },
    brief: (text) => ({ _meta: { rules: text, yoloMode: false, autoMode: false } }),
    rejectionEndsTurn: true,
    // `allow-edits-session` ends with the session. An "always" for a command is saved for the folder, and Crow never saves a rule from an approval.
    optionScope: (o) => (/session/.test(o.optionId) ? 'session' : null),
    requestSession: (p) => str(meta(p.toolCall)['x.ai/requestingSessionId']) || null,
    requests: { '_x.ai/exit_plan_mode': exitPlanMode, '_x.ai/ask_user_question': askUserQuestion, '_x.ai/mcp/elicit': (p) => mcpElicit(profile, p) },
    eventId: (p) => str(meta(p).eventId) || null,
    timeOf: (p) => (Number.isFinite(meta(p).agentTimestampMs) ? meta(p).agentTimestampMs : null),
    messageId: (u) => str(u.messageId) || str(meta(u).messageId) || null,
    read, tool, usage, failure, steer,
  });
  return profile;
}

export const grokProfile = createGrokProfile();
