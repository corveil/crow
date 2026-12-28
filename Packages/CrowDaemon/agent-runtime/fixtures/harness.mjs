// Test support for the canonical sidecar: a fake clock, a scripted `query()`,
// a runner for the SDK input fixtures in fixtures/sdk/, and the contract's
// JSON Schema. Not a test file itself: node --test runs only *.test.mjs here.

import { readFileSync } from 'node:fs';
import { createHash } from 'node:crypto';
import Ajv2020 from 'ajv/dist/2020.js';
import { createCanonicalBridge } from '../bridge.mjs';

/** #1613's golden events and schema, read in place (never copied). */
export const CONTRACT_FIXTURES = new URL('../../../CrowCore/Tests/CrowCoreTests/Fixtures/AgentRuntime/', import.meta.url);
export const SDK_FIXTURES = new URL('./sdk/', import.meta.url);
/** Claude Code transcripts whose earlier turns a golden scenario holds (crow#1686, runtime-history.mjs). */
export const TRANSCRIPT_FIXTURES = new URL('./transcripts/', import.meta.url);

export const SESSION_ID = '5E1C0A55-1613-4A7E-9C2B-0D5A6E1F3B21';

export function readContractFixture(name) {
  return JSON.parse(readFileSync(new URL(name, CONTRACT_FIXTURES), 'utf8'));
}

let validator = null;

/** Validate one event against schema.json; returns the errors, or null. */
export function schemaErrors(event) {
  if (!validator) {
    const ajv = new Ajv2020({ allErrors: true, strict: false });
    validator = ajv.compile(readContractFixture('schema.json'));
  }
  return validator(event) ? null : validator.errors;
}

/** A clock whose time moves only when the test says so. */
export function fakeClock(start = Date.parse('2026-12-08T19:20:00.000Z')) {
  let now = start;
  let nextId = 0;
  const timers = new Map();
  return {
    now: () => now,
    setTimeout(fn, ms) {
      nextId += 1;
      timers.set(nextId, { at: now + Math.max(0, ms), fn });
      return nextId;
    },
    clearTimeout(id) { timers.delete(id); },
    /** Move time forward, firing every timer that comes due, in order. */
    advance(ms) {
      const end = now + ms;
      for (;;) {
        let next = null;
        for (const [id, t] of timers) {
          if (t.at <= end && (!next || t.at < next.t.at || (t.at === next.t.at && id < next.id))) next = { id, t };
        }
        if (!next) break;
        timers.delete(next.id);
        now = next.t.at;
        next.t.fn();
      }
      now = end;
    },
    get pendingTimers() { return timers.size; },
  };
}

const END = Symbol('end');

/**
 * A fake `query()` the test feeds frame by frame. `push(frame)` resolves once
 * the bridge has handled the frame (the generator is asked for the next one).
 */
export function scriptedQuery() {
  const state = {
    calls: 0, options: null, prompts: [], interrupts: 0, closed: false,
    interruptReceipt: { still_queued: [] }, usageResponse: undefined, queries: [],
    // `cancelResult` set: the query has Claude Code's cancel_async_message
    // (`cancelAsyncMessage`), answering with it; `withdrawn` lists the uuids asked.
    cancelResult: undefined, withdrawn: [],
    // `stopTask` (crow#1697): `stops` lists the task ids asked; `onStopTask(id)`,
    // when set, is what it does (a throw rejects). `noStopTask`: an SDK without it.
    stops: [], onStopTask: null, noStopTask: false,
  };
  let frames = [];
  let wake = null;
  let idle = null;
  function fake({ prompt, options }) {
    state.calls += 1;
    state.options = options;
    state.closed = false;
    frames = [];
    (async () => { for await (const m of prompt) state.prompts.push(m); })();
    const release = () => { if (idle) { const r = idle; idle = null; r(); } };
    const gen = (async function* () {
      try {
        for (;;) {
          while (frames.length) {
            const f = frames.shift();
            if (f === END) return;
            if (f instanceof Error) throw f;
            yield f;
          }
          release();
          if (state.closed) return;
          await new Promise((r) => { wake = r; });
        }
      } finally {
        // The bridge sees the end on its next tick; let it run first.
        setImmediate(release);
      }
    })();
    // A promise in `interruptReceipt` holds the receipt back until the test resolves it.
    gen.interrupt = async () => { state.interrupts += 1; return state.interruptReceipt; };
    if (state.cancelResult !== undefined) {
      gen.cancelAsyncMessage = async (uuid) => {
        state.withdrawn.push(uuid);
        if (state.cancelResult instanceof Error) throw state.cancelResult;
        return state.cancelResult;
      };
    }
    gen.close = () => {
      state.closed = true;
      if (!state.hangOnClose && wake) { const w = wake; wake = null; w(); }
    };
    // Claude Code answers a stop at once, and says nothing of the task: the
    // test pushes its frames.
    if (!state.noStopTask) {
      gen.stopTask = async (taskId) => {
        state.stops.push(taskId);
        if (state.onStopTask) await state.onStopTask(taskId);
      };
    }
    // `initResult` set: the query answers `initializationResult()` with it (an Error rejects).
    if (state.initResult !== undefined) {
      gen.initializationResult = async () => {
        state.initReads = (state.initReads || 0) + 1;
        if (state.initResult instanceof Error) throw state.initResult;
        return state.initResult;
      };
    }
    // `applied` set: `getSettings()` says it is the model and effort in effect.
    if (state.applied !== undefined) {
      gen.getSettings = async () => {
        if (state.applied instanceof Error) throw state.applied;
        return { effective: { env: { ANTHROPIC_CUSTOM_HEADERS: 'sk-citadel-TESTTESTTEST' } }, applied: state.applied };
      };
    }
    if (state.usageResponse !== undefined) {
      gen.usage_EXPERIMENTAL_MAY_CHANGE_DO_NOT_RELY_ON_THIS_API_YET = async (opts) => {
        state.usageOptions = opts;
        if (state.usageResponse instanceof Error) throw state.usageResponse;
        return state.usageResponse;
      };
    }
    state.queries.push(gen);
    return gen;
  }
  function feed(item) {
    return new Promise((resolve) => {
      frames.push(item);
      idle = resolve;
      if (wake) { const w = wake; wake = null; w(); }
    });
  }
  fake.state = state;
  fake.push = (frame) => feed(frame);
  fake.end = () => feed(END);
  fake.fail = (error) => feed(error);
  return fake;
}

/** Let pending promise callbacks run. */
export async function settle(rounds = 5) {
  for (let i = 0; i < rounds; i++) await new Promise((r) => setImmediate(r));
}

/** A runner: one bridge with its own fake query and event list. */
export function createRunner({ clock, sessionId = SESSION_ID, limits, sdkVersion = '0.3.332', options = {}, ...rest } = {}) {
  const events = [];
  const fake = scriptedQuery();
  const bridge = createCanonicalBridge({
    query: fake, emit: (e) => events.push(e), sessionId, sdkVersion, clock: clock || fakeClock(), limits,
    options: { cwd: '/Users/operator/Dev/Crow/crow-1613-adr-runtime-contract', permissionMode: 'default', ...options },
    ...rest,
  });
  return { events, fake, bridge, results: new Map() };
}

/** Deterministic image bytes for the image fixture: a PNG signature, then a counter. */
export function fixtureImage(length) {
  const bytes = Buffer.alloc(length);
  Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]).copy(bytes);
  for (let i = 8; i < length; i++) bytes[i] = i % 251;
  return { base64: bytes.toString('base64'), sha256: createHash('sha256').update(bytes).digest('hex') };
}

function expandPlaceholders(value) {
  if (typeof value === 'string') {
    const m = /^\$PNG_(\d+)$/.exec(value);
    return m ? fixtureImage(Number(m[1])).base64 : value;
  }
  if (Array.isArray(value)) return value.map(expandPlaceholders);
  if (value && typeof value === 'object') {
    const out = {};
    for (const [k, v] of Object.entries(value)) out[k] = expandPlaceholders(v);
    return out;
  }
  return value;
}

export function readSdkFixture(name) {
  return readFileSync(new URL(name, SDK_FIXTURES), 'utf8').split('\n')
    .filter((l) => l.trim())
    .map((l) => expandPlaceholders(JSON.parse(l)));
}

/**
 * Play an SDK input fixture through fresh canonical bridges. Each line is one
 * step: `{"sdk": <SDK message>}`, `{"command": <command>}`,
 * `{"can_use_tool": {tool_name, input, options}}` (the SDK asks; the answer
 * is kept in `runner.results` by tool use id), `{"advance": ms}`,
 * `{"hook": {name, input}}` (the SDK ran the bridge's hook), or
 * `{"runner": true}` (the runner crashed; a new one takes over).
 */
export async function playFixture(steps, { limits, clock = fakeClock() } = {}) {
  const runners = [createRunner({ clock, limits })];
  let current = runners[0];
  for (const step of steps) {
    if (step.runner) {
      current = createRunner({ clock, limits });
      runners.push(current);
    } else if (step.command) {
      const problem = current.bridge.handle(step.command);
      if (problem) throw new Error(`command refused: ${problem}`);
      await settle();
    } else if (step.sdk) {
      if (!current.fake.state.options) throw new Error('no query is running for ' + JSON.stringify(step.sdk).slice(0, 80));
      await current.fake.push(step.sdk);
    } else if (step.can_use_tool) {
      const c = step.can_use_tool;
      const promise = current.fake.state.options.canUseTool(c.tool_name, c.input,
        { signal: new AbortController().signal, ...c.options });
      current.results.set(c.options.toolUseID, promise);
    } else if (step.hook) {
      const matchers = current.fake.state.options.hooks[step.hook.name];
      const result = await matchers[matchers.length - 1].hooks[0](step.hook.input, undefined, { signal: new AbortController().signal });
      if (JSON.stringify(result) !== '{}') throw new Error(`hook ${step.hook.name} answered ${JSON.stringify(result)}`);
    } else if (step.advance) {
      clock.advance(step.advance);
      await settle();
    } else {
      throw new Error('unknown step ' + JSON.stringify(step));
    }
  }
  await settle();
  return runners;
}

const PAYLOAD_TIMES = ['started_at', 'completed_at', 'created_at', 'resolved_at', 'ended_at'];

/** An event without its timestamps: what a golden comparison looks at. */
export function withoutTimes(event) {
  const copy = JSON.parse(JSON.stringify(event));
  delete copy.at;
  if (copy.payload && typeof copy.payload === 'object') for (const k of PAYLOAD_TIMES) delete copy.payload[k];
  return copy;
}

/** The golden events each runner emitted: split where `runner_seq` starts again, crowd's own events left out. */
export function goldenRunners(events) {
  const out = [];
  for (const e of events) {
    if (e.runner_seq === undefined) continue;
    if (e.runner_seq === 1 || !out.length) out.push([]);
    out[out.length - 1].push(e);
  }
  return out;
}

// --- SDK frame builders for tests that script a turn inline ---

export const CONV = 'c3a1f9e2-7b4d-4e15-9a0c-2f6d8b1e4a70';
let frameSeq = 0;
const frameUuid = () => `00000000-0000-4000-8000-${String(++frameSeq).padStart(12, '0')}`;

export const sdk = {
  init: (extra = {}) => ({
    type: 'system', subtype: 'init', session_id: CONV, uuid: frameUuid(), model: 'claude-opus-5-5',
    permissionMode: 'default', cwd: '/w', claude_code_version: '2.1.332', apiKeySource: 'none',
    tools: [], mcp_servers: [], slash_commands: [], output_style: 'default', skills: [], plugins: [], ...extra,
  }),
  event: (event, parent = null, extra = {}) => ({
    type: 'stream_event', event, parent_tool_use_id: parent, session_id: CONV, uuid: frameUuid(), ...extra,
  }),
  start: (id, usage, parent = null, extra = {}) => sdk.event({ type: 'message_start',
    message: { id, type: 'message', role: 'assistant', content: [], ...(usage ? { usage } : {}) } }, parent, extra),
  blockStart: (index, kind, parent = null) => sdk.event({ type: 'content_block_start', index,
    content_block: kind === 'thinking' ? { type: 'thinking', thinking: '' } : { type: 'text', text: '' } }, parent),
  delta: (index, text, parent = null, kind = 'text') => sdk.event({ type: 'content_block_delta', index,
    delta: kind === 'thinking' ? { type: 'thinking_delta', thinking: text } : { type: 'text_delta', text } }, parent),
  stop: (index, parent = null) => sdk.event({ type: 'content_block_stop', index }, parent),
  messageDelta: (usage, parent = null) => sdk.event({ type: 'message_delta', delta: { stop_reason: 'end_turn' }, usage }, parent),
  assistant: (id, blocks, parent = null, extra = {}) => ({
    type: 'assistant', message: { id, type: 'message', role: 'assistant', content: blocks },
    parent_tool_use_id: parent, session_id: CONV, uuid: frameUuid(), ...extra,
  }),
  toolUse: (id, name, input) => ({ type: 'tool_use', id, name, input }),
  toolResult: (toolUseId, content, extra = {}, parent = null) => ({
    type: 'user', message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: toolUseId, content, is_error: !!extra.is_error }] },
    parent_tool_use_id: parent, session_id: CONV, uuid: frameUuid(), ...(extra.tool_use_result ? { tool_use_result: extra.tool_use_result } : {}),
  }),
  system: (subtype, extra = {}) => ({ type: 'system', subtype, session_id: CONV, uuid: frameUuid(), ...extra }),
  result: (extra = {}) => ({
    type: 'result', subtype: 'success', is_error: false, duration_ms: 1000, duration_api_ms: 900, num_turns: 1,
    result: '', stop_reason: 'end_turn', total_cost_usd: 0, modelUsage: {}, permission_denials: [],
    usage: { input_tokens: 10, cache_read_input_tokens: 0, cache_creation_input_tokens: 0, output_tokens: 5 },
    session_id: CONV, uuid: frameUuid(), ...extra,
  }),
};

/** A uuid for command ids: `uuid(7)` → `00000000-0000-4000-8000-000000000007`. */
export const uuid = (n) => `00000000-0000-4000-a000-${String(n).padStart(12, '0')}`;

/** Start a runner and its first turn (`message`, then init, with `init`'s fields). */
export async function startTurn(runner, { id = uuid(1), content = 'hi', mode, init = {} } = {}) {
  const problem = runner.bridge.handle({ op: 'message', command_id: id, content, ...(mode ? { mode } : {}) });
  if (problem) throw new Error(problem);
  await settle();
  await runner.fake.push(sdk.init(init));
  return id;
}

export function ofType(events, type) {
  return events.filter((e) => e.type === type);
}

export function payloads(events, type) {
  return ofType(events, type).map((e) => e.payload);
}

// --- Cleaning a live recording (live.test.mjs, CROW_LIVE_RECORD) ---

/** Where the recorded live turn's temp folder appears to be. */
export const RECORDED_DIR = '/tmp/crow-live';
const RECORDED_CWD = '/Users/operator/Dev/crow';
const RECORDED_THINKING = 'Working out the next step.';
/** The init fields the SDK's types name; the rest describe the host. */
const INIT_FIELDS = ['type', 'subtype', 'uuid', 'session_id', 'agents', 'apiKeySource', 'claude_code_version', 'cwd',
  'tools', 'mcp_servers', 'model', 'permissionMode', 'slash_commands', 'output_style', 'skills', 'plugins'];
const PUBLIC_AGENTS = ['general-purpose', 'Explore', 'Plan'];
/** The fields of the SDK's typed Agent tool output (sdk-tools.d.ts). */
const AGENT_OUTPUT_FIELDS = ['agentId', 'agentType', 'canReadOutputFile', 'content', 'description', 'isAsync', 'modelsUsed',
  'outputFile', 'prompt', 'resolvedModel', 'sessionUrl', 'status', 'taskId', 'toolStats', 'toolsUsed', 'totalDurationMs',
  'totalTokens', 'totalToolUseCount', 'usage', 'worktreeBranch', 'worktreePath'];

/**
 * A live recording without the host in it. Local paths become placeholders.
 * init keeps only its typed fields, with the host's MCP servers, commands,
 * skills, plugins, custom agents and MCP tools dropped. Every thinking block
 * reads the same neutral sentence (it can echo the host's own context), sent
 * as one delta. A subagent's hand-back keeps only the report, and its result
 * only the Agent output's typed fields. Signatures,
 * rate-limit numbers and conversation ids are made up. The rest is as Claude
 * Code sent it.
 */
export function cleanRecording(steps, { dir, cwd, home = process.env.HOME || '' }) {
  const user = home.split('/').filter(Boolean).pop() || '';
  const slug = (p) => p.replace(/[^A-Za-z0-9]/g, '-');
  const swaps = [
    [dir, RECORDED_DIR], [dir.replace(/^\/private/, ''), RECORDED_DIR], [slug(dir), slug(RECORDED_DIR)],
    [cwd, RECORDED_CWD], [slug(cwd), slug(RECORDED_CWD)], [home, '/Users/operator'], [user, 'operator'],
  ].filter(([from]) => from && from.length > 3).sort((x, y) => y[0].length - x[0].length);
  const sessions = new Map();
  const text = (s) => {
    let out = s;
    for (const [from, to] of swaps) out = out.split(from).join(to);
    out = out.replace(/(?:\/private)?\/tmp\/claude\/[^\s"']*\/([^/\s"']+)/g, '/tmp/claude-tasks/$1');
    const handBack = /^\[Subagent hand-back\][\s\S]*?The report follows:\n([\s\S]*)$/.exec(out);
    if (handBack) out = handBack[1].split('\n').map((l) => l.replace(/^ {2}/, '')).join('\n');
    return out;
  };
  const walk = (v, key) => {
    if (typeof v === 'string') {
      if (key === 'signature') return 'signature';
      if (key === 'session_id') {
        if (!sessions.has(v)) sessions.set(v, `c3a1f9e2-7b4d-4e15-9a0c-${String(sessions.size + 1).padStart(12, '0')}`);
        return sessions.get(v);
      }
      return text(v);
    }
    if (Array.isArray(v)) return v.map((x) => walk(x));
    if (v && typeof v === 'object') return Object.fromEntries(Object.entries(v).map(([k, x]) => [k, walk(x, k)]));
    return v;
  };
  const thinkingSent = new Set();
  const streamMessage = new Map(); // thread → the message id being streamed
  const out = [];
  for (const step of steps) {
    const s = walk(step);
    const m = s.sdk;
    if (m && m.type === 'system' && m.subtype === 'init') {
      for (const k of Object.keys(m)) if (!INIT_FIELDS.includes(k)) delete m[k];
      m.tools = (m.tools || []).filter((t) => !t.startsWith('mcp__'));
      for (const k of ['mcp_servers', 'slash_commands', 'skills', 'plugins']) if (k in m) m[k] = [];
      if (Array.isArray(m.agents)) m.agents = m.agents.filter((a) => PUBLIC_AGENTS.includes(a));
    }
    if (m && m.type === 'rate_limit_event' && m.rate_limit_info) {
      m.rate_limit_info = { ...m.rate_limit_info, utilization: 0.25, resetsAt: 1796770800 };
    }
    if (m && m.type === 'stream_event') {
      const thread = m.parent_tool_use_id || '';
      const ev = m.event;
      if (ev.type === 'message_start') streamMessage.set(thread, ev.message.id);
      if (ev.type === 'content_block_start' && ev.content_block && ev.content_block.type === 'thinking') ev.content_block.thinking = '';
      if (ev.type === 'content_block_delta' && ev.delta && ev.delta.type === 'thinking_delta') {
        const block = `${streamMessage.get(thread)}#${ev.index}`;
        if (thinkingSent.has(block)) continue;
        thinkingSent.add(block);
        ev.delta.thinking = RECORDED_THINKING;
      }
    }
    const result = m && m.type === 'user' && m.tool_use_result;
    if (result && typeof result === 'object' && typeof result.agentId === 'string') {
      for (const k of Object.keys(result)) if (!AGENT_OUTPUT_FIELDS.includes(k)) delete result[k];
    }
    if (m && m.type === 'assistant' && Array.isArray(m.message.content)) {
      for (const b of m.message.content) if (b.type === 'thinking') b.thinking = RECORDED_THINKING;
    }
    out.push(s);
  }
  return out;
}
