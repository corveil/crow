// An ACP agent's profile (crow#2041, ADR 0050 decision 2): everything the
// shared client has to know about one agent. The shared files (acp-client,
// acp-events, acp-requests, acp-bridge, acp-history) name no agent and read
// no vendor field; what an agent does its own way is a field or hook here.
//
// Grok Build's is grok-profile.mjs (crow#2042), and Antigravity's is
// antigravity-profile.mjs (crow#2044). The shared files' own tests bring a
// mock's (fixtures/acp/profiles.mjs).

import { compareVersions } from './codex-app-server.mjs';
import { GATEWAY_KEY_ENV } from './codex-bridge.mjs';
import { oneLine } from './runtime-events.mjs';

const ID_RE = /^[a-z0-9_]+$/;
const SEMVER_RE = /^\d+\.\d+\.\d+/;
const ENV_NAME_RE = /^[A-Za-z_][A-Za-z0-9_]{0,127}$/;
const MCP_NAME_RE = /^[A-Za-z0-9_-]{1,64}$/;
/** What `mcpServersFor` hands on. A server that needs more is refused, not started without it. */
const MCP_FIELDS = new Set(['command', 'args', 'env', 'url', 'http_headers', 'enabled']);
const MAX_WRITABLE_ROOTS = 16;
const HOOKS = ['launch', 'versionOf', 'signInProblem', 'brief', 'optionRequests', 'optionScope', 'requestSession', 'steer', 'read', 'tool', 'usage',
  'failure', 'eventId', 'messageId', 'timeOf', 'currentOptions', 'turnEnd', 'sessionOf', 'leftRunning', 'ownWordsField'];
const FLAGS = ['gateway', 'reviews', 'rejectionEndsTurn', 'promptsJoin', 'startsTurns', 'subagentCallsReturn', 'oneProcess'];

/**
 * @typedef {object} AcpProfile
 *
 * What it is and how it starts:
 * @property {string} id            The harness's name in the contract and in every id: `[a-z0-9_]+`.
 * @property {string} name          What the operator reads.
 * @property {object} capabilities  The contract's capability set (runtime-events.mjs). `supports_active_steering` follows `steer`.
 * @property {Function} launch      `({binary, cwd, env, runnerEnv, options, sessionId, crowVersion, log, timeoutMs}) => {command?, args,
 *   env?, dispose?, modelFor?}`, or a promise. `env` has no gateway key; `runnerEnv` is the runner's own, for a hook that starts a
 *   relay. `dispose` ends what it started. `modelFor(model | null)` is the agent's id for the operator's model, for an agent whose
 *   own default must not be used: it names one for null too, or throws why the operator has to choose.
 * @property {string[]} [versionFloors]  The oldest version of each major Crow drives. A newer major is taken; an older one isn't.
 * @property {Function} [versionOf]      `(initializeAnswer) => string | null`. Default: ACP's `agentInfo.version`.
 * @property {Function} [signInProblem]  `(initializeAnswer) => string | null`: what the operator has to do first. It must not read a credential.
 * @property {string} [signInHelp]       Said after "isn't signed in" when the agent itself refuses with ACP's `auth_required`.
 * @property {number} [loadTimeoutMs]
 * @property {boolean} [gateway]         `launch` can route the agent through the gateway. Without it a gateway is refused.
 * @property {boolean} [reviews]         `launch` keeps a pull request's own files out. Without it a review is refused.
 * @property {boolean} [oneProcess]      Two processes on one conversation damage it, and the agent doesn't stop the second. A process
 *   Crow stopped has to be gone before the next one starts: until then the start fails, and says so.
 *
 * What the session runs with:
 * @property {Record<string, string>} [modes]  Crow's permission mode → the agent's mode id. The profile has it, not the
 *   agent's `availableModes`, since some never list any. A mode that isn't here runs as `default`, which asks more;
 *   `plan` is refused instead, since `default` allows more than it does.
 * @property {Function} [optionRequests]  `({sessionId, kind: 'model' | 'effort', value}) => [method, params] | null`, when that
 *   isn't one of ACP's config options.
 * @property {Function} [currentOptions]  `(answer) => {model?, effort?}`: what a session runs with, when its answer to being
 *   opened doesn't say so in ACP's config options. It also gets the answer to `optionRequests`' change of model, for the new
 *   model's effort. Without that, Crow leaves the effort alone until the operator chooses one.
 * @property {Function} [brief]     `(text, 'new' | 'load' | 'resume') => object | null`: params that carry Crow's brief on the
 *   request that opens the session, as `{_meta: {…}}`. It comes before ACP's `systemPrompt` and the text block (acp-bridge.mjs).
 *
 * What the agent asks:
 * @property {Function} [optionScope]     `(option, params) => 'session' | 'always' | null`: how long an `allow_always` option lasts.
 *   ACP doesn't say. Default `always`; null hides the option.
 * @property {boolean} [rejectionEndsTurn]  A declined approval ends the turn, and the next message reads as the reason.
 *   The request says so.
 * @property {Function} [requestSession]  `(params) => sessionId`: which session asked, when it isn't `params.sessionId`.
 * @property {Function} [ownWordsField]   `(field, fields) => field | null`: the form field that takes an answer to `field` in the operator's own
 *   words, for an agent that puts one beside each question. The two show as one question.
 * @property {Record<string, Function>} [requests]  Vendor requests (finishing a plan, a question of its own) by method:
 *   `(params) => description | null`, in the shape acp-requests.mjs returns. Null, or a method with none, is answered
 *   "Method not found".
 *
 * What the agent says:
 * @property {Function} [read]      `(method, params) => fact[]`, for every notification, ACP's own included. Facts are listed in acp-events.mjs.
 * @property {Function} [tool]      `(call) => {name?, kind?, input?, output?, exitCode?}` over what the shared reading made of a tool call.
 * @property {Function} [usage]     `(promptAnswer) => {input, read, write, output, reasoning} | null`. ACP's version 1 has no counts.
 * @property {Function} [failure]   `(AcpError) => failure | null`, in the contract's shape. Null: the shared reading.
 * @property {Function} [eventId]   `(params) => string | null`: an update's own id. One that comes twice is dropped.
 * @property {Function} [messageId] `(update) => string | null`, when it isn't ACP's `messageId`.
 * @property {Function} [timeOf]    `(params) => ms | null`: when a replayed update happened.
 * @property {Function} [sessionOf] `(params) => sessionId | null`: whose update it is, for an agent that sends a subagent's under the main session.
 * @property {boolean} [subagentCallsReturn]  The call that starts a subagent ends at once, and the subagent goes on.
 * @property {Function} [turnEnd]   `({lastChunk, declined}) => {failure} | {declined: true} | null`: how a turn that ended with `end_turn` really
 *   ended. `lastChunk` is the last update's text, when that was the main agent's text; `declined`: an approval was turned down, and nothing new came after it.
 * @property {boolean} [startsTurns]  The agent begins turns by itself, with no prompt, and doesn't say when one is over (acp-events.mjs).
 * @property {Function} [leftRunning]  `(call) => boolean`: this call goes on after its turn, and says later how it ended. It is a task until then, so the runner isn't stopped for being idle.
 * @property {Function} [steer]     `({sessionId, commandId, prompt}) => [method, params] | null`: put a message into the running turn. Its
 *   answer means the agent has it. Without one a steer waits its turn.
 * @property {boolean} [promptsJoin]  A prompt sent during a turn goes into it. The agent answers the earlier prompt then, and the work goes on
 *   under the new one. So this is how to steer, and the turn is over with the last answer.
 */

/** Check a profile's shape, and fill in what is left out. A mistake here is a programmer's, so it throws. */
export function defineAcpProfile(p) {
  const wrong = (what) => { throw new TypeError(`ACP profile ${p && p.id}: ${what}`); };
  if (!p || typeof p.id !== 'string' || !ID_RE.test(p.id)) wrong('id must be [a-z0-9_]+');
  if (typeof p.name !== 'string' || !p.name) wrong('name is missing');
  if (!p.capabilities) wrong('capabilities is missing');
  if (typeof p.launch !== 'function') wrong('launch is missing');
  for (const hook of HOOKS) if (p[hook] !== undefined && typeof p[hook] !== 'function') wrong(`${hook} must be a function`);
  for (const flag of FLAGS) if (p[flag] !== undefined && typeof p[flag] !== 'boolean') wrong(`${flag} must be true or false`);
  for (const v of p.versionFloors || []) if (!SEMVER_RE.test(v)) wrong(`${v} is not a version`);
  if (p.modes && !p.modes.default) wrong('modes needs a default');
  return Object.freeze({
    versionFloors: [], modes: null, requests: {}, signInHelp: '', ...Object.fromEntries(FLAGS.map((f) => [f, false])), ...p,
    capabilities: { ...p.capabilities, turns: { ...p.capabilities.turns, supports_active_steering: typeof p.steer === 'function' || p.promptsJoin === true } },
  });
}

/** Why this version of the agent can't be driven, or null. A version nobody can read is let through. */
export function acpVersionProblem(profile, version) {
  if (!version || !SEMVER_RE.test(version) || !profile.versionFloors.length) return null;
  const major = (v) => Number(v.split('.')[0]);
  const floors = [...profile.versionFloors].sort(compareVersions);
  const floor = floors.find((f) => major(f) === major(version));
  if (floor ? compareVersions(version, floor) >= 0 : major(version) > major(floors.at(-1))) return null;
  return `${profile.name} ${version} is older than ${floor || floors[0]}, the oldest version Crow runs on the SDK runtime. Update ${profile.name}.`;
}

/**
 * The mode a session runs in. `auto` runs everything unasked, so it needs
 * the operator's choice for the session's kind (`run_without_asking`), as
 * OpenCode's does. One the agent has no mode for asks instead. Null: `plan`,
 * when the agent has none.
 */
export function acpMode(profile, mode, runWithoutAsking = false) {
  const wanted = !mode || (mode === 'auto' && !runWithoutAsking) ? 'default' : mode;
  if (wanted === 'default' || (profile.modes && profile.modes[wanted])) return wanted;
  return wanted === 'plan' ? null : 'default';
}

function isRecord(v) { return !!v && typeof v === 'object' && !Array.isArray(v); }
function isAbsolutePath(p) { return typeof p === 'string' && p.startsWith('/'); }

/** What is wrong with a `start`'s own options for this agent, or null. */
export function acpStartProblem(profile, o, env = process.env) {
  const { name } = profile;
  if (o.resume != null && o.resume !== '' && (typeof o.resume !== 'string' || !/^\S{1,256}$/.test(o.resume))) return `options.resume must be a ${name} session id`;
  for (const key of ['model', 'effort']) if (o[key] != null && (typeof o[key] !== 'string' || !/^\S{1,256}$/.test(o[key]))) return `options.${key} must be a ${key === 'model' ? 'model id' : 'level'}`;
  if (o.permission_mode === 'plan' && acpMode(profile, 'plan') === null) return `${name} has no plan mode`;
  if (o.gateway != null) {
    if (!profile.gateway) return `Crow can't route ${name} through a gateway yet`;
    if (!isRecord(o.gateway) || typeof o.gateway.base_url !== 'string' || !/^https?:\/\/[^\s"@?#]+$/.test(o.gateway.base_url)) return 'options.gateway.base_url must be an http(s) URL';
    if (!env[GATEWAY_KEY_ENV]) return `the gateway's key isn't in the runner's environment (${GATEWAY_KEY_ENV})`;
  }
  if (o.exclude_env != null && (!Array.isArray(o.exclude_env) || !o.exclude_env.every((n) => typeof n === 'string' && ENV_NAME_RE.test(n)))) {
    return 'options.exclude_env must be a list of variable names';
  }
  if (o.mcp_servers != null) {
    if (!isRecord(o.mcp_servers)) return 'options.mcp_servers must map a name to a server';
    for (const [server, s] of Object.entries(o.mcp_servers)) {
      if (!MCP_NAME_RE.test(server)) return `options.mcp_servers: ${JSON.stringify(server)} isn't a server name`;
      if (!isRecord(s) || (typeof s.command !== 'string' && typeof s.url !== 'string')) return `options.mcp_servers.${server} needs a command or a url`;
      const unknown = Object.keys(s).find((k) => !MCP_FIELDS.has(k));
      if (unknown) return `options.mcp_servers.${server}.${unknown} isn't something Crow can give ${name}`;
    }
  }
  if (o.writable_roots != null && (!Array.isArray(o.writable_roots) || o.writable_roots.length > MAX_WRITABLE_ROOTS
    || !o.writable_roots.every((r) => isAbsolutePath(r) && r !== '/'))) return 'options.writable_roots must be a list of absolute folders';
  for (const key of ['review_isolation', 'run_without_asking']) if (o[key] != null && typeof o[key] !== 'boolean') return `options.${key} must be true or false`;
  if (o.review_isolation === true && !profile.reviews) return `Crow doesn't run reviews on ${name} yet`;
  if (o.review_isolation === true && o.run_without_asking === true) return 'a review never runs without asking';
  if (o.skills_plugin != null && !isAbsolutePath(o.skills_plugin)) return 'options.skills_plugin must be an absolute folder';
  for (const key of ['setting_sources', 'settings', 'additional_directories', 'chrome', 'prompt_suggestions']) {
    if (o[key] != null) return `options.${key} is Claude Code's; ${name} doesn't take it`;
  }
  return null;
}

/** Crow's MCP servers (as config.toml has them for Codex) as ACP's list. Throws for one the agent can't connect to. */
export function mcpServersFor(profile, servers, mcpCapabilities) {
  const pairs = (o) => Object.entries(isRecord(o) ? o : {}).map(([name, value]) => ({ name, value: String(value) }));
  const out = [];
  for (const [name, s] of Object.entries(servers || {})) {
    if (s.enabled === false) continue;
    if (typeof s.url !== 'string') { out.push({ name, command: s.command, args: Array.isArray(s.args) ? s.args : [], env: pairs(s.env) }); continue; }
    if (!isRecord(mcpCapabilities) || mcpCapabilities.http !== true) throw new Error(`${profile.name} can't connect to the MCP server ${oneLine(name, 100)}: it takes no HTTP servers`);
    out.push({ type: 'http', name, url: s.url, headers: pairs(s.http_headers) });
  }
  return out;
}
