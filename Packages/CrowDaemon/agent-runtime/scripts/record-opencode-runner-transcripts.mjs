#!/usr/bin/env node
// Record the OpenCode runner's transcripts (crow#2036) from a real OpenCode.
//
//   node scripts/record-opencode-runner-transcripts.mjs --opencode <path> [--scenario <name>]... [--dry]
//
// Each scenario runs the runner's own bridge (opencode-bridge.mjs) on a real
// `opencode serve` and writes what passed between them to
// fixtures/opencode/runner/<name>.ndjson: every request and its answer, every
// event, and what crowd did, each with its time. opencode-runner.test.mjs
// replays them against the opencode-<name>.json goldens, which
// scripts/write-opencode-runner-goldens.mjs writes. The model is not real:
// OpenCode talks to a scripted stand-in on loopback, so there is no account,
// no sign-in and no model usage.
//
// Every scenario gets a scratch home and project (fixtures/opencode/live.mjs)
// and its own database; nothing of the user's is read or changed. An approval
// a scenario gives runs for real, so it only ever approves something harmless
// inside its scratch folder.
//
// Before writing, the scratch folder and the ports are replaced, and a
// transcript that still names this machine isn't written at all. Use the
// release binary of OPENCODE_VERSION_FLOOR.
//
// `--dry` prints the contract events instead, with what fails the schema.

import { writeFileSync } from 'node:fs';
import { homedir, hostname, userInfo } from 'node:os';
import { fileURLToPath } from 'node:url';
import { schemaErrors } from '../fixtures/harness.mjs';
import { liveBridge, liveWorld, resetCommandIds } from '../fixtures/opencode/live.mjs';
import { BRIEF_MARK, TRANSCRIPT_FORMAT } from '../fixtures/opencode/replay.mjs';
import { GATEWAY_KEY_ENV } from '../codex-bridge.mjs';
import { OPENCODE_BRIEF } from '../question-brief.mjs';
import { ensureOpencodeFiles, spawnOpencodeServer } from '../opencode-server.mjs';

const RUNNER = new URL('../fixtures/opencode/runner/', import.meta.url);
const MCP = fileURLToPath(new URL('../fixtures/opencode/mcp-server.mjs', import.meta.url));
const REPLAY_ROOT = '/Users/jane';
const FAKE_KEY = 'sk-citadel-TESTTESTTEST';

const FILES = {
  'README.md': '# acme-api\n\nA small URL shortener.\n\n## Setup\n\n    npm install\n    npm start\n',
  'src/routes.ts': "import { Router } from 'express';\n\nexport const routes = Router();\n// TODO: cache\nroutes.get('/s/:name', (req, res) => res.redirect(`/s/${req.params.name}`));\n",
  'src/slug.ts': "export const slug = (s: string) => s.toLowerCase();\n",
  'NOTES.old': 'Old notes.\nNothing here.\n',
};
const linear = { linear: { command: process.execPath, args: [MCP] } };

const opened = (e) => e.type === 'request.opened';
const closed = 'turn.completed';
/** The part of a script a tool result is answered with: `n`th request → its parts. */
const script = (...steps) => (body, n) => steps[n] || [{ text: 'Done.' }];
/** Send `text` and wait for its turn to end, answering each request with the next of `answers`. */
async function turn(l, text, answers = [], extra = {}) {
  const from = l.events.length;
  l.send(text, extra);
  let since = from;
  for (const [decision, more] of answers) {
    const r = await l.until(opened, { since });
    since = l.events.indexOf(r) + 1;
    l.respond(r, decision, more);
  }
  return l.until(closed, { since: from });
}

/** A summary in the shape OpenCode asks for. */
const SUMMARY = '## Objective\n- Explain the slugs\n\n## Requirements\n- (none)\n\n## Decisions\n- (none)\n\n## Work State\n\n### Completed\n- Explained them\n\n### Active\n- (none)\n\n### Blocked\n- (none)\n\n## Next Move\n1. Wait for the operator\n\n## Relevant Files\n- src/slug.ts\n\n## Important Context\n- (none)\n';
const PNG = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';

/** name → `{respond, options?, config?, env?, drive(l, world)}` */
export const SCENARIOS = {
  'plain-answer': {
    respond: script([{ reasoning: 'They want ' }, { reasoning: 'one line.' }, { text: ['acme-api is a small ', 'URL shortener.'] }]),
    drive: (l) => turn(l, 'What is this project? One line.'),
  },
  command: {
    respond: script([{ text: 'Running the check.' }, { tool: 'shell', input: { command: 'printf "2 passed\\n1 failed\\n"; exit 1', description: 'Run the check' } }], [{ text: 'One check fails.' }]),
    drive: (l) => turn(l, 'Run the check.', [['accept']]),
  },
  'command-approval': {
    respond: script(
      [{ tool: 'shell', input: { command: 'ls src' } }], [{ tool: 'shell', input: { command: 'ls .' } }],
      [{ tool: 'shell', input: { command: 'rm NOTES.old' } }], [{ text: 'I left NOTES.old where it is.' }],
    ),
    // The second `ls` runs unasked: the first was accepted for the session.
    drive: (l) => turn(l, 'List the files, then delete the old notes.', [['accept_for_session'], ['decline', { feedback: 'Keep the old notes: they are linked from the wiki.' }]]),
  },
  'cancel-approval': {
    respond: script([{ tool: 'shell', input: { command: 'rm NOTES.old' } }]),
    drive: (l) => turn(l, 'Delete the old notes.', [['cancel']]),
  },
  'file-changes': {
    respond: script(
      [{ tool: 'edit', input: { path: 'src/slug.ts', oldString: 's.toLowerCase()', newString: "s.toLowerCase().replace(/\\s+/g, '-')" } }],
      [{ tool: 'write', input: { path: 'CHANGELOG.md', content: '# Changelog\n\n- Slugs keep their hyphens.\n' } }],
      [{ text: 'The slugs are fixed; I left the changelog out.' }],
    ),
    drive: (l) => turn(l, 'Fix the slugs and add a changelog.', [['accept'], ['decline']]),
  },
  // OpenCode gives GPT models `patch` in place of `edit` and `write`.
  patch: {
    options: { model: 'mock/gpt-5-mock' },
    respond: script(
      [{ tool: 'patch', input: { patchText: '*** Begin Patch\n*** Update File: README.md\n@@\n-A small URL shortener.\n+A small URL shortener, with slugs.\n*** Delete File: NOTES.old\n*** End Patch' } }],
      [{ text: 'Both are done.' }],
    ),
    drive: (l) => turn(l, 'Tidy up.', [['accept_for_session']]),
  },
  'accept-edits': {
    options: { permissionMode: 'acceptEdits' },
    respond: script(
      [{ tool: 'edit', input: { path: 'src/slug.ts', oldString: 'toLowerCase', newString: 'toLocaleLowerCase' } }],
      [{ tool: 'shell', input: { command: 'git diff --stat' } }], [{ text: 'Changed one line.' }],
    ),
    drive: (l) => turn(l, 'Use the locale.', [['accept']]),
  },
  'plan-mode': {
    options: { permissionMode: 'plan' },
    respond: script([{ tool: 'read', input: { path: 'src/slug.ts' } }], [{ tool: 'edit', input: { path: 'src/slug.ts', oldString: 'toLowerCase', newString: 'x' } }], [{ text: 'The plan: replace spaces with hyphens.' }]),
    drive: (l) => turn(l, 'Plan a fix for the slugs.'),
  },
  'dont-ask': {
    options: { permissionMode: 'dontAsk' },
    respond: script([{ tool: 'shell', input: { command: 'rm NOTES.old' } }], [{ text: 'I may not run that here.' }]),
    drive: (l) => turn(l, 'Delete the old notes.'),
  },
  'file-reads': {
    respond: script(
      [{ tool: 'read', input: { path: 'README.md' } }, { tool: 'grep', input: { pattern: 'TODO', path: 'src' } }, { tool: 'glob', input: { pattern: '**/*.ts' } }],
      [{ tool: 'read', input: { path: '.env' } }], [{ tool: 'read', input: { path: '../outside.txt' } }], [{ text: 'Read them.' }],
    ),
    drive: (l) => turn(l, 'Read the settings.', [['accept'], ['decline', { feedback: 'Stay inside the project.' }]]),
  },
  question: {
    respond: script(
      [{ tool: 'question', input: { questions: [
        { header: 'Storage', question: 'Where should the slugs be kept?', options: [{ label: 'Postgres', description: 'The database we have' }, { label: 'Redis', description: 'Faster, one more service' }] },
        { header: 'Tests', question: 'Which tests should I add?', multiple: true, options: [{ label: 'Unit', description: 'The slug function' }, { label: 'Route', description: 'The redirect' }] },
      ] } }],
      [{ tool: 'question', input: { questions: [{ header: 'Name', question: 'What is the table called?', options: [{ label: 'slugs', description: 'Plain' }] }] } }],
      [{ text: 'Postgres, with unit and route tests.' }],
    ),
    drive: (l) => turn(l, 'Store the slugs.', [['accept', { answers: { q0: 'Postgres', q1: ['Unit', 'Route'] } }], ['decline', { feedback: 'You choose.' }]]),
  },
  'mcp-call': {
    options: { mcpServers: linear },
    respond: script([{ tool: 'linear_get_issue', input: { id: 'CROW-12' } }], [{ tool: 'linear_pick_team', input: {} }], [{ text: 'The Web team has it.' }]),
    async drive(l) {
      await turn(l, 'Look at CROW-12 and ask who owns it.', [['accept'], ['accept_for_session'], ['accept', { answers: { team: 'Web' } }]]);
    },
  },
  steer: {
    respond: script([{ tool: 'shell', input: { command: 'sleep 1; echo ok' } }], [{ text: 'Noted: tests too.' }], [{ text: 'And the third.' }]),
    async drive(l) {
      l.send('Check the build.');
      const r = await l.until(opened);
      l.respond(r, 'accept');
      await l.until((e) => e.type === 'item.upserted' && e.payload.tool_kind === 'command' && e.payload.status === 'running', { since: l.events.indexOf(r) });
      l.send('Check the tests too.', { mode: 'steer' });
      l.send('Then tell me what is next.', { mode: 'queue' });
      const first = await l.until(closed);
      await l.until(closed, { since: l.events.indexOf(first) + 1 });
    },
  },
  interrupt: {
    respond: script([{ tool: 'shell', input: { command: 'echo started; sleep 30' } }]),
    async drive(l) {
      l.send('Watch the log.');
      const r = await l.until(opened);
      l.respond(r, 'accept');
      await l.until((e) => e.type === 'item.upserted' && e.payload.status === 'running', { since: l.events.indexOf(r) });
      await new Promise((f) => { setTimeout(f, 500); });
      l.bridge.handle({ op: 'interrupt' });
      await l.until(closed);
    },
  },
  'set-options': {
    respond: (body) => [{ text: `This is ${body.model}.` }],
    async drive(l) {
      await turn(l, 'Which model is this?');
      l.bridge.setOptions({ model: 'mock/m2', permission_mode: 'acceptEdits' });
      await turn(l, 'And now?');
    },
  },
  'image-message': {
    respond: (body) => [{ text: JSON.stringify(body.messages.at(-1)).includes('image_url') ? 'One pixel.' : 'I see no image.' }],
    drive: (l) => turn(l, undefined, [], { content: [{ type: 'text', text: 'What is in this picture?' }, { type: 'image', source: { type: 'base64', media_type: 'image/png', data: PNG } }] }),
  },
  subagent: {
    respond: (body, n) => {
      const text = JSON.stringify(body.messages);
      if (JSON.stringify(body.messages.find((m) => m.role === 'user')).includes('Count the TODO comments')) {
        return text.includes('"tool"') ? [{ text: 'There is 1 TODO comment, in src/routes.ts.' }] : [{ tool: 'grep', input: { pattern: 'TODO', path: 'src' }, id: 'call_child' }];
      }
      return n === 0 ? [{ tool: 'subagent', input: { agent: 'general', description: 'Count the TODOs', prompt: 'Count the TODO comments in src.' }, id: 'call_task' }]
        : text.includes('background-result') || text.includes('There is 1 TODO') ? [{ text: 'One TODO: caching.' }] : [{ text: 'A subagent is counting.' }];
    },
    async drive(l) {
      const end = await turn(l, 'How many TODOs are left?');
      await l.until(closed, { since: l.events.indexOf(end) + 1 });
    },
  },
  'background-command': {
    respond: (body, n) => (n === 0 ? [{ tool: 'shell', input: { command: 'sleep 1; echo built', background: true }, id: 'call_bg' }]
      : JSON.stringify(body.messages).includes('built\\\\n') || n > 1 ? [{ text: 'The build is done.' }] : [{ text: 'It builds in the background.' }]),
    async drive(l) {
      const end = await turn(l, 'Build it in the background.', [['accept']]);
      await l.until(closed, { since: l.events.indexOf(end) + 1 });
    },
  },
  'usage-limit': {
    respond: () => ({ status: 429, body: { error: { message: 'You have used all of this month\'s credits.', type: 'insufficient_quota', code: 'insufficient_quota' } } }),
    drive: (l) => turn(l, 'Hello?'),
  },
  compaction: {
    respond: (body, n) => [n === 0 ? { text: 'Slugs are lowercased. '.repeat(20) } : /Work State/.test(JSON.stringify(body)) && !/What did we do/.test(JSON.stringify(body)) ? { text: SUMMARY } : { text: 'We looked at slugs.' }],
    async drive(l) {
      await turn(l, 'Tell me about the slugs.');
      const compacted = l.until((e) => e.type === 'notice' && /^compact/.test(e.payload.code));
      // The operator's `/compact` isn't the bridge's to send: not in the transcript, as its events are.
      await l.server.request('POST', `/api/session/${l.bridge.conversationId}/compact`, { body: {} });
      await compacted;
      await turn(l, 'What did we do?');
    },
  },
  resume: {
    respond: (body, n) => (n === 0 ? [{ tool: 'shell', input: { command: 'sleep 30' } }] : [{ text: 'I was waiting on a command when we stopped.' }]),
    async drive(l) {
      l.send('Wait for the deploy.');
      const r = await l.until(opened);
      l.respond(r, 'accept');
      await l.until((e) => e.type === 'item.upserted' && e.payload.status === 'running', { since: l.events.indexOf(r) });
      await new Promise((f) => { setTimeout(f, 300); });
      l.bridge.forceStop();
      await l.bridge.load();
      // Nothing may run unasked.
      await new Promise((f) => { setTimeout(f, 1500); });
      await turn(l, 'Where were we?');
    },
  },
  gateway: {
    gateway: true,
    options: { model: 'claude-test-1' },
    respond: script([{ text: 'Hello through the gateway.' }]),
    drive: (l) => turn(l, 'Say hello.'),
  },
};

/** What passes between the bridge and its servers, in order. */
function recorder() {
  const entries = [];
  const started = Date.now();
  const add = (e) => entries.push({ t: Date.now() - started, ...e });
  let servers = 0;
  let requests = 0;
  let current = null;
  const spawn = (o) => {
    servers += 1;
    const s = servers;
    const c = spawnOpencodeServer({ ...o, onEvent: (event) => { add({ s, event }); o.onEvent(event); } });
    const request = async (method, path, opts = {}) => {
      requests += 1;
      const n = requests;
      const { query, body } = opts;
      const poll = path === '/api/plugin';
      if (!poll) add({ s, req: n, method, path, ...(query ? { query } : {}), ...(body !== undefined ? { body } : {}) });
      try {
        const data = await c.request(method, path, opts);
        // Asked until the plugin is active; the replay answers that at once.
        if (poll) {
          const mine = (data.data || []).filter((p) => p.id === 'crow.runtime');
          if (!mine.length || mine[0].state.status !== 'active') return data;
          add({ s, req: n, method, path, query });
          add({ s, res: n, data: { ...data, data: mine } });
        } else add({ s, res: n, data });
        return data;
      } catch (e) {
        if (!poll) add({ s, res: n, error: { kind: e.kind, status: e.status, tag: e.tag, message: e.message } });
        throw e;
      }
    };
    current = c;
    return new Proxy(c, { get: (t, k) => (k === 'request' ? request : t[k]) });
  };
  return { entries, started, add, spawn, get server() { return current; } };
}

function scrub(text, world, ports) {
  let out = text;
  for (const root of new Set([world.root, world.root.replace(/^\/private/, '')])) out = out.replaceAll(root, REPLAY_ROOT);
  out = out.replaceAll(process.execPath, '/usr/local/bin/node').replaceAll(MCP, `${REPLAY_ROOT}/mcp-server.mjs`);
  for (const [port, name] of ports) out = out.replaceAll(`127.0.0.1:${port}`, name);
  for (const mine of [homedir(), hostname(), userInfo().username]) {
    if (mine && out.includes(mine)) throw new Error(`the transcript still names this machine (${mine.length} characters)`);
  }
  return out;
}

async function record(name, binary, dry) {
  const s = SCENARIOS[name];
  resetCommandIds();
  const world = await liveWorld({ respond: s.respond, config: s.config, files: FILES });
  const rec = recorder();
  const gateway = s.gateway ? { base_url: world.model.url } : null;
  const env = s.gateway ? { [GATEWAY_KEY_ENV]: FAKE_KEY } : {};
  const options = { ...s.options, ...(gateway ? { gateway } : {}) };
  const l = liveBridge({ binary, world, options, env, deps: { spawnServer: rec.spawn, ensureFiles: (paths) => ensureOpencodeFiles(paths) } });
  Object.defineProperty(l, 'server', { get: () => rec.server });
  const handle = l.bridge.handle.bind(l.bridge);
  l.bridge.handle = (cmd) => { rec.add({ crowd: cmd }); return handle(cmd); };
  for (const [fn, op] of [['setOptions', 'set_options'], ['forceStop', 'force_stop'], ['load', 'load']]) {
    const real = l.bridge[fn].bind(l.bridge);
    l.bridge[fn] = (arg) => { rec.add({ crowd: { op, ...(arg ? { options: arg } : {}) } }); return real(arg); };
  }
  try {
    await l.bridge.load();
    await s.drive(l, world);
    // What still comes after the last turn (its settings, a title) belongs to it.
    await new Promise((f) => { setTimeout(f, 300); });
    if (l.fatal.length) throw new Error(`the session ended: ${l.fatal.join('; ')}`);
  } catch (e) {
    console.error(`${name}: ${e.message}\n${l.logs.join('\n')}`);
    process.exitCode = 1;
    if (!dry) return;
  } finally {
    await l.bridge.close();
    world.close();
  }
  if (dry) {
    for (const e of l.events) {
      const errors = schemaErrors(e);
      console.log(e.type, JSON.stringify(e.payload), errors ? `SCHEMA ${JSON.stringify(errors)}` : '');
    }
    console.log(l.logs.join('\n'));
    return;
  }
  const { cwd } = world;
  const header = {
    format: TRANSCRIPT_FORMAT, opencode: l.bridge.harnessVersion, scenario: name,
    start: {
      at: new Date(rec.started).toISOString(), options: { cwd, binary: '/usr/local/bin/opencode', ...options, ...(gateway ? { gateway: { base_url: 'https://corveil.example.test/v1' } } : {}) },
      env: { HOME: world.root, ...env },
      ...(gateway ? { gateway_models: [{ id: 'm1' }, { id: 'claude-test-1' }] } : {}),
    },
  };
  const text = `${[header, ...rec.entries].map((e) => JSON.stringify(e, (_key, v) => (v === OPENCODE_BRIEF ? BRIEF_MARK : v))).join('\n')}\n`;
  writeFileSync(new URL(`${name}.ndjson`, RUNNER), scrub(text, world, [[new URL(world.model.url).port, 'model.example.test']]));
  console.log(`${name}: ${rec.entries.length} entries`);
}

const args = process.argv.slice(2);
const names = [];
let binary = null;
let dry = false;
while (args.length) {
  const a = args.shift();
  if (a === '--opencode') binary = args.shift();
  else if (a === '--scenario') names.push(args.shift());
  else if (a === '--dry') dry = true;
  else { console.error(`unknown argument ${a}`); process.exit(2); }
}
if (!binary || names.some((n) => !SCENARIOS[n])) {
  console.error(`usage: record-opencode-runner-transcripts.mjs --opencode <path> [--scenario ${Object.keys(SCENARIOS).join('|')}]... [--dry]`);
  process.exit(2);
}
for (const name of names.length ? names : Object.keys(SCENARIOS)) await record(name, binary, dry);
