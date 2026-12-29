#!/usr/bin/env node
// A stand-in ACP agent (crow#2041), for the shared client's tests. No real
// agent is behind it: it does what ACP's version 1 says, and what an agent
// that breaks does. Tests run it in their own process (`mockSpawn`), or as
// one of its own, over stdio:
//
//   node mock-agent.mjs '<config as JSON>'
//
// The prompt's last text block says what the turn does, by its first word:
//
//   say <text>      answers with it
//   run             a command that asks first, then runs
//   edit            two files changed in one call, unasked
//   ask             a question, through ACP's elicitation form
//   plan            a plan, then a tool call and text
//   wait            runs until it is cancelled
//   hang            runs, and ignores the cancel too
//   serve           starts a command that goes on after the turn
//   die             exits in the middle of the turn
//   strange         updates and a request nobody knows, then text
//   mode <id>       changes its own mode, then text
//   compact         reports a compaction, then text
//   stop <reason>   ends with that stop reason
//   fail            answers the prompt with an error
//
// `mock.received` holds every message it got.

import { PassThrough } from 'node:stream';
import { pathToFileURL } from 'node:url';

export const MODES = [{ id: 'default', name: 'Default' }, { id: 'planning', name: 'Plan' }, { id: 'edits', name: 'Accept edits' }, { id: 'yolo', name: 'Everything' }];
export const PERMISSION_OPTIONS = [
  { optionId: 'yes', name: 'Yes', kind: 'allow_once' }, { optionId: 'session', name: 'Yes, for this session', kind: 'allow_always' },
  { optionId: 'no', name: 'No', kind: 'reject_once' },
];
const FORM = {
  type: 'object', required: ['color'],
  properties: { color: { type: 'string', title: 'Color', description: 'Which color?', oneOf: [{ const: 'r', title: 'Red' }, { const: 'b', title: 'Blue' }] } },
};
const isRecord = (v) => !!v && typeof v === 'object' && !Array.isArray(v);

/**
 * @param {object} io      `{write(line), exit(code)}`
 * @param {object} config  `{version, protocolVersion, systemPrompt, additionalDirectories, load, resume, image, http, modes, models,
 *   efforts: [levels] or {model: [levels], the first its default}, resetsEffort: a new model starts at its default even when it has the
 *   level, modelMode: the mode a new model goes into, endMode: the one it goes into
 *   as a turn ends, noticeFirst: it names either before its answer, not after, both in one write, ignore: [methods it never answers], errors: {method: {code, message, data}}, answers: {method: result}, replay: [updates], messageIds, askOnLoad,
 *   joins: a prompt sent during a turn goes into it, and the earlier one is answered then ('refused': the later one is), usage: each answer's}`
 */
export function createMockAgent({ write, exit }, config = {}) {
  const c = {
    version: '1.2.3', protocolVersion: 1, load: true, resume: true, image: true, http: true, modes: MODES, models: ['small', 'big'], efforts: ['low', 'high'],
    ignore: [], errors: {}, answers: {}, replay: [], ...config,
  };
  const received = [];
  const waiting = new Map();
  let nextId = 0;
  let calls = 0;
  let made = 0;
  let mode = c.startMode || 'default';
  const efforts = () => (Array.isArray(c.efforts) ? c.efforts : c.efforts[chosen.model] || []);
  const chosen = { model: c.models ? c.models[0] : null, effort: null };
  [chosen.effort] = efforts();
  let running = null; // {id, session, cancelled, ignoreCancel, resolve}

  const line = (message) => `${JSON.stringify({ jsonrpc: '2.0', ...message })}\n`;
  const send = (message) => write(line(message));
  const notify = (method, params) => send({ method, params });
  const update = (sessionId, u) => notify('session/update', { sessionId, update: u });
  const request = (method, params) => new Promise((resolve) => { nextId += 1; waiting.set(nextId, resolve); send({ id: nextId, method, params }); });
  const say = (s, text, more = {}) => update(s, { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text }, ...more });

  const select = (id, category, values, value) => ({ id, name: id, category, type: 'select', currentValue: value, options: values.map((v) => ({ value: v, name: v })) });
  const options = () => (c.models ? [select('the-model', 'model', c.models, chosen.model),
    ...(efforts().length ? [{ ...select('the-effort', 'thought_level', efforts(), chosen.effort), options: [{ group: 'g', name: 'All', options: efforts().map((v) => ({ value: v, name: v })) }] }] : []),
    ...(c.modes ? [] : (c.modeOptions || []).map((ids) => select('the-mode', 'mode', ids, mode)))] : undefined);
  const opened = () => ({ ...(c.modes ? { modes: { currentModeId: mode, availableModes: c.modes } } : {}), ...(c.models ? { configOptions: options() } : {}) });

  /** Answer, and name a mode the agent went into with it. ACP has no rule for which comes first. */
  function answerInMode(answer, sessionId, into) {
    mode = into;
    const both = [line(answer), line({ method: 'session/update', params: { sessionId, update: { sessionUpdate: 'current_mode_update', currentModeId: into } } })];
    write((c.noticeFirst ? both.reverse() : both).join(''));
  }

  async function turn(s, text) {
    const [word, ...rest] = text.split(' ');
    const more = rest.join(' ');
    const call = { toolCallId: `call_${calls += 1}`, title: 'make test', kind: 'execute', rawInput: { command: 'make test', cwd: '/work' } };
    switch (word) {
      case 'run': {
        say(s, 'I will run it.');
        update(s, { sessionUpdate: 'tool_call', ...call, status: 'pending' });
        const answer = await request('session/request_permission', { sessionId: s, toolCall: { toolCallId: call.toolCallId, status: 'pending' }, options: c.permissionOptions || PERMISSION_OPTIONS });
        const picked = isRecord(answer.result) ? answer.result.outcome : { outcome: 'cancelled' };
        if (picked.outcome === 'cancelled') { update(s, { sessionUpdate: 'tool_call_update', toolCallId: call.toolCallId, status: 'failed' }); return 'cancelled'; }
        if (picked.optionId === 'no') { update(s, { sessionUpdate: 'tool_call_update', toolCallId: call.toolCallId, status: 'failed' }); say(s, 'Not run.'); return c.rejectionEndsTurn ? 'cancelled' : 'end_turn'; }
        update(s, { sessionUpdate: 'tool_call_update', toolCallId: call.toolCallId, status: 'in_progress' });
        update(s, { sessionUpdate: 'tool_call_update', toolCallId: call.toolCallId, status: 'completed', content: [{ type: 'content', content: { type: 'text', text: 'ok\n' } }] });
        say(s, 'Done.');
        return 'end_turn';
      }
      case 'edit':
        update(s, { sessionUpdate: 'tool_call', toolCallId: call.toolCallId, title: 'Edit', kind: 'edit', status: 'completed', content: [
          { type: 'diff', path: '/work/a.txt', oldText: 'one\ntwo\n', newText: 'one\n2\n' }, { type: 'diff', path: '/work/new.txt', oldText: null, newText: 'hi\n' }] });
        return 'end_turn';
      case 'ask': {
        const answer = await request('elicitation/create', { sessionId: s, mode: 'form', message: 'Painting the shed.', requestedSchema: FORM });
        say(s, `Answer: ${JSON.stringify(answer.result || answer.error)}`);
        return answer.result && answer.result.action === 'cancel' ? 'cancelled' : 'end_turn';
      }
      case 'plan':
        update(s, { sessionUpdate: 'plan', entries: [{ content: 'Look', priority: 'high', status: 'in_progress' }, { content: 'Fix', priority: 'low', status: 'pending' }] });
        update(s, { sessionUpdate: 'plan', entries: [{ content: 'Look', priority: 'high', status: 'completed' }, { content: 'Fix', priority: 'low', status: 'completed' }] });
        return 'end_turn';
      case 'wait': case 'hang':
        say(s, 'Working');
        return new Promise((resolve) => { running.resolve = resolve; running.ignoreCancel = word === 'hang'; if (running.cancelled && word === 'wait') resolve('cancelled'); });
      case 'serve':
        update(s, { sessionUpdate: 'tool_call', toolCallId: call.toolCallId, title: 'npm run dev', kind: 'execute', rawInput: { CommandLine: 'npm run dev -- --token abc', IsDaemon: true }, status: 'in_progress' });
        say(s, 'Serving.');
        return 'end_turn';
      case 'die':
        say(s, 'About to');
        update(s, { sessionUpdate: 'tool_call', ...call, status: 'in_progress' });
        exit(7, 'agent: out of memory\n');
        return new Promise(() => {});
      case 'strange': {
        update(s, { sessionUpdate: 'telepathy', thought: 'hm' });
        update(s, { sessionUpdate: 'agent_message_chunk', content: 7 });
        notify('_vendor/news', { sessionId: s });
        const answer = await request('_vendor/question', { sessionId: s });
        say(s, `Said: ${answer.error ? answer.error.code : 'nothing'}`);
        return 'end_turn';
      }
      case 'mode': mode = more; update(s, { sessionUpdate: 'current_mode_update', currentModeId: more }); say(s, 'ok'); return 'end_turn';
      case 'compact':
        for (const status of ['in_progress', 'completed', 'completed']) update(s, { sessionUpdate: 'compaction_update', compactionId: 'c1', status });
        say(s, 'ok');
        return 'end_turn';
      case 'stop': return more;
      default: say(s, word === 'say' ? more : text); return 'end_turn';
    }
  }

  const respondTo = (id, result) => send({ id, result: { ...result, ...(c.usage ? { usage: c.usage } : {}) } });

  async function onRequest({ id, method, params = {} }) {
    if (c.ignore.includes(method)) return;
    if (c.errors[method]) { send({ id, error: c.errors[method] }); return; }
    const respond = (result) => send({ id, result });
    if (c.answers[method]) { respond(c.answers[method]); return; }
    switch (method) {
      case 'initialize':
        respond({
          protocolVersion: c.protocolVersion, ...(c.version ? { agentInfo: { name: 'mock', version: c.version }, _meta: { agentVersion: c.version } } : {}),
          agentCapabilities: {
            loadSession: c.load, promptCapabilities: { image: c.image }, mcpCapabilities: { http: c.http },
            sessionCapabilities: { ...(c.resume ? { resume: {} } : {}), ...(c.systemPrompt ? { systemPrompt: {} } : {}), ...(c.additionalDirectories ? { additionalDirectories: {} } : {}) },
          },
        });
        return;
      case 'session/new': made += 1; respond({ sessionId: `s${made}`, ...opened() }); return;
      case 'session/load':
        for (const u of c.replay) notify(u.method || 'session/update', u.method ? u.params : { sessionId: params.sessionId, update: u });
        if (c.askOnLoad) await request('session/request_permission', { sessionId: params.sessionId, toolCall: { toolCallId: 'old' }, options: PERMISSION_OPTIONS });
        respond(opened());
        return;
      case 'session/resume': respond(opened()); return;
      case 'session/set_mode': mode = params.modeId; respond({}); update(params.sessionId, { sessionUpdate: 'current_mode_update', currentModeId: mode }); return;
      case 'session/set_config_option': {
        if (params.configId === 'the-mode') { if (!c.staysInMode) mode = params.value; respond({ configOptions: options() }); return; }
        chosen[params.configId === 'the-model' ? 'model' : 'effort'] = params.value;
        if (params.configId === 'the-model') {
          if (c.resetsEffort || !efforts().includes(chosen.effort)) [chosen.effort] = efforts();
          if (c.modelMode) { answerInMode({ id, result: { configOptions: options() } }, params.sessionId, c.modelMode); return; }
        }
        respond({ configOptions: options() });
        return;
      }
      case '_mock/steer': respond({}); say(params.sessionId, `Heard: ${params.text}`); return;
      case 'session/prompt': {
        const text = params.prompt.filter((b) => b.type === 'text').at(-1).text;
        if (running && c.joins === 'refused') { send({ id, error: { code: -32603, message: 'busy' } }); return; }
        if (running && c.joins) {
          respondTo(running.id, { stopReason: 'end_turn' });
          running.id = id;
          say(params.sessionId, `Heard: ${text}`);
          return;
        }
        const mine = { id, session: params.sessionId, cancelled: false };
        running = mine;
        if (text === 'fail') { send({ id, error: { code: -32603, message: 'Internal error', data: { details: 'the model is overloaded' } } }); running = null; return; }
        const stopReason = await turn(params.sessionId, text);
        running = null;
        const result = { stopReason, ...(c.answerMeta ? { _meta: c.answerMeta } : {}) };
        if (c.endMode && mode !== c.endMode) answerInMode({ id: mine.id, result }, params.sessionId, c.endMode); else respondTo(mine.id, result);
        return;
      }
      default: send({ id, error: { code: -32601, message: 'Method not found' } });
    }
  }

  return {
    received, send, notify, update, request,
    get mode() { return mode; },
    get chosen() { return { ...chosen }; },
    /** What the agent got of one method. */
    got: (method) => received.filter((m) => m.method === method).map((m) => m.params),
    line(text) {
      const m = JSON.parse(text);
      received.push(m);
      if (m.method === 'session/cancel') { if (running) { running.cancelled = true; if (running.resolve && !running.ignoreCancel) running.resolve('cancelled'); } return; }
      if (m.method) { onRequest(m); return; }
      const w = waiting.get(m.id);
      waiting.delete(m.id);
      if (w) w(m);
    },
  };
}

/** A line reader over a stream. */
export function readLines(stream, onLine) {
  let held = '';
  stream.on('data', (chunk) => {
    held += chunk;
    const lines = held.split('\n');
    held = lines.pop();
    for (const line of lines) if (line.trim()) onLine(line);
  });
}

/**
 * `spawnAcpAgent` for a bridge under test: each start is a mock in this
 * process. `spawns` lists them, with what each was started with. `make`
 * replaces the mock (the recordings' replay does).
 */
export function mockSpawn(createAcpClient, configs = {}, { make = createMockAgent } = {}) {
  const spawns = [];
  const spawnAgent = ({ command, args, cwd, env, ...options }) => {
    const stdin = new PassThrough();
    const stdout = new PassThrough();
    let resolveExited;
    let ended = false;
    let stderr = '';
    const signals = [];
    const exited = new Promise((resolve) => { resolveExited = resolve; });
    const end = (code, signal = null) => {
      if (ended) return;
      ended = true;
      resolveExited({ code, signal });
      stdout.end();
    };
    const config = Array.isArray(configs) ? configs[Math.min(spawns.length, configs.length - 1)] : configs;
    const agent = make({ write: (line) => { if (!ended) stdout.write(line); }, exit: (code, text = '', signal = null) => { stderr = text; end(code, signal); } }, config);
    readLines(stdin, (line) => { if (!ended) agent.line(line); });
    if (!config.outlivesStdin) stdin.on('end', () => end(0));
    const client = createAcpClient({
      ...options, stdin, stdout, exited, stderrTail: { read: () => stderr },
      kill: (signal) => { signals.push(signal); if (!config.ignoresSigterm || signal === 'SIGKILL') end(null, signal); },
    });
    spawns.push({ command, args, cwd, env, agent, client, signals, end, get ended() { return ended; } });
    return client;
  };
  return { spawns, spawnAgent, get last() { return spawns.at(-1); } };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const config = JSON.parse(process.argv[2] || '{}');
  const agent = createMockAgent({
    write: (line) => process.stdout.write(line),
    exit: (code, text = '') => process.stderr.write(text, () => process.exit(code)),
  }, config);
  for (const line of config.firstLines || []) process.stdout.write(`${line}\n`);
  readLines(process.stdin.setEncoding('utf8'), agent.line);
  // Some agents go on running when stdin closes.
  if (config.outlivesStdin) setInterval(() => {}, 1000);
  if (config.ignoresSigterm) process.on('SIGTERM', () => {});
}
