#!/usr/bin/env node
// Record the Codex runner's transcripts (crow#1870) from a real Codex.
//
//   node scripts/record-codex-runner-transcripts.mjs --codex <path> [--scenario <name>]... [--keep]
//
// Each scenario runs the runner's own Codex bridge (codex-bridge.mjs) over a
// real `codex app-server` and writes every frame the client sent and read to
// fixtures/codex/runner/<name>.ndjson, which codex-runner.test.mjs replays
// against the codex-<name>.json golden (scripts/write-codex-runner-goldens.mjs
// writes those). The model is not: Codex talks to a scripted stand-in for the
// Responses API on loopback (MODEL_SCRIPTS), so the frames are the real
// Codex's while what the model says and calls is the script's. No account,
// no sign-in, no model usage.
//
// Every scenario gets a new scratch folder: a git workspace (WORKSPACE), a
// HOME of its own, and a CODEX_HOME holding only the config.toml written here
// (the mock provider, `[tools.update_plan]`, `multi_agent_v2`, a
// `[sandbox_workspace_write]` and a `shell_environment_policy` for the
// runner to read, and a stand-in MCP server, `linear`, with one read-only
// tool). Nothing reads ~/.codex. The resume scenario goes through the
// gateway (`options.gateway`, a fake key) to a second mock, which checks the
// gateway's headers on every request.
//
// Before writing, the scratch paths, the mock's ports, node's path and the
// host name are replaced (REPLAY_PATHS), then the account values the client
// recorder scrubs (record-codex-app-server.mjs); a transcript that still holds
// a path or name of this machine isn't written at all. Use the release binary
// of the floor's tag (CODEX_VERSION_FLOOR), with that release's
// `codex-code-mode-host` beside it as `codex-code-mode-host` (an install has
// it there; without it every thread opens with a warning naming the folder).
// Codex runs as TZ=UTC: its usage-limit message prints the reset time in
// the local zone.
//
// With the code-mode host, Codex runs in code mode: the request carries no
// `tools`, only an `additional_tools` input item, and the model reaches the
// shell, apply_patch, update_plan and MCP tools from `exec`, a JavaScript
// cell (`cell`, `run`, `patchCell`, `planCell` below). A cell makes no item
// of its own; each tool it calls makes its usual item, with an `exec-<uuid>`
// id. The multi-agent tools (`spawn_agent`, `wait_agent`) are still called
// directly, from the `collaboration` namespace (`findTool`).

import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { spawnCodexAppServer } from '../codex-app-server.mjs';
import { createCodexBridge } from '../codex-bridge.mjs';
import { REPLAY_HOME, REPLAY_HOST, sanitizeFrames } from './record-codex-app-server.mjs';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const OUT = path.join(HERE, '..', 'fixtures', 'codex', 'runner');
/** fixtures/harness.mjs's: the bridge names the session with it, as the replay does. */
const SESSION_ID = '5E1C0A55-1613-4A7E-9C2B-0D5A6E1F3B21';
const MODEL = 'gpt-6.2-astra';
const FAKE_GATEWAY_KEY = 'sk-citadel-TESTTESTTEST';
const TURN_TIMEOUT_MS = 120_000;

/** Where the scratch folder's parts are in a transcript. */
const REPLAY_PATHS = {
  workspace: `${REPLAY_HOME}/work/acme-api`,
  codexHome: `${REPLAY_HOME}/.codex`,
  home: REPLAY_HOME,
  tmp: '/tmp/replay',
  node: '/usr/local/bin/node',
  codexBin: '/usr/local/lib/codex',
  mock: 'https://responses.example.test',
  gateway: 'https://corveil.example.test',
};

/** A command id per scenario and message, as crowd would send one. */
const commandId = (scenario, n) => `0c0de000-1870-4000-8000-${String(scenario * 10 + n).padStart(12, '0')}`;

// --- The workspace ------------------------------------------------------------

const WORKSPACE = {
  'README.md': '# acme-api\n\nA small URL shortener.\n\n## Setup\n\n    npm install\n    npm start\n',
  'package.json': `${JSON.stringify({ name: 'acme-api', version: '1.4.0', type: 'module', scripts: { test: 'node --test' } }, null, 2)}\n`,
  'src/routes.ts': [
    "import { Router } from 'express';",
    '',
    "const slug = (s: string) => s.toLowerCase().replace(/\\s+/g, '-');",
    '',
    'export const routes = Router();',
    '// TODO: cache',
    "routes.get('/s/:name', (req, res) => res.redirect(`/s/${slug(req.params.name)}`));",
    '',
  ].join('\n'),
  'src/cli.ts': [
    "import { parseArgs } from 'node:util';",
    '',
    '// TODO: --verbose',
    'const { values } = parseArgs({ options: { name: { type: \'string\' } } });',
    'console.log(`shortened ${values.name}`);',
    '// TODO: exit codes',
    '',
  ].join('\n'),
  'NOTES.old': 'Old notes.\nNothing here.\n',
  'test/slug.test.mjs': [
    "import { test } from 'node:test';",
    "import assert from 'node:assert/strict';",
    '',
    "const slug = (s) => s.toLowerCase().replace(/\\s+/g, '-');",
    '',
    "test('lowercases', () => assert.equal(slug('ABC'), 'abc'));",
    "test('hyphenates spaces', () => assert.equal(slug('a b  c'), 'a-b-c'));",
    "test('keeps hyphens', () => assert.equal(slug('a-b'), 'a-b'));",
    '',
  ].join('\n'),
};

/** The resume scenario's earlier turn finds this test failing. */
const FAILING_TEST = {
  'test/routes.test.mjs': [
    "import { test } from 'node:test';",
    "import assert from 'node:assert/strict';",
    '',
    "test('redirects to /p/:slug', () => assert.equal('/s/my-page', '/p/my-page'));",
    '',
  ].join('\n'),
};

/** The stand-in MCP server: newline-delimited JSON-RPC on stdio, one read-only tool. */
const LINEAR_MCP = `import readline from 'node:readline';
const send = (m) => process.stdout.write(JSON.stringify({ jsonrpc: '2.0', ...m }) + '\\n');
readline.createInterface({ input: process.stdin }).on('line', (line) => {
  let m;
  try { m = JSON.parse(line); } catch { return; }
  if (m.method === 'initialize') {
    send({ id: m.id, result: { protocolVersion: (m.params && m.params.protocolVersion) || '2025-06-18', capabilities: { tools: {} }, serverInfo: { name: 'linear', version: '0.0.0' } } });
  } else if (m.method === 'tools/list') {
    send({ id: m.id, result: { tools: [{ name: 'get_issue', description: 'Read one Linear issue by its key.', inputSchema: { type: 'object', properties: { id: { type: 'string' } }, required: ['id'] }, annotations: { readOnlyHint: true } }] } });
  } else if (m.method === 'tools/call') {
    send({ id: m.id, result: { content: [{ type: 'text', text: 'CROW-12: Sidebar pill stays gray after a session resumes. Status: In Progress. Assignee: unassigned.' }], isError: false } });
  } else if (m.id !== undefined) {
    send({ id: m.id, error: { code: -32601, message: 'method not found' } });
  }
});
`;

function writeFiles(dir, files) {
  for (const [name, text] of Object.entries(files)) {
    fs.mkdirSync(path.dirname(path.join(dir, name)), { recursive: true });
    fs.writeFileSync(path.join(dir, name), text);
  }
}

function git(ws, ...args) {
  execFileSync('git', ['-c', 'user.name=Replay', '-c', 'user.email=replay@example.com', ...args], { cwd: ws, stdio: 'ignore' });
}

// --- The mock Responses API -----------------------------------------------------

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const chunks = (text, size = 14) => text.match(new RegExp(`[\\s\\S]{1,${size}}`, 'g')) || [];

/** One response's SSE events, each with the pause before it. */
function responseEvents(id, parts, usage) {
  const events = [[{ type: 'response.created', response: { id } }, 0]];
  parts.forEach((part, index) => {
    for (const [event, pause] of part(index)) events.push([event, pause]);
  });
  events.push([{
    type: 'response.completed',
    response: {
      id,
      usage: {
        input_tokens: usage.input, input_tokens_details: { cached_tokens: usage.cached || 0 },
        output_tokens: usage.output, output_tokens_details: { reasoning_tokens: usage.reasoning || 0 },
        total_tokens: usage.input + usage.output,
      },
    },
  }, 10]);
  return events;
}

const reasoning = (id, text) => (output) => {
  const out = [
    [{ type: 'response.output_item.added', output_index: output, item: { type: 'reasoning', id, summary: [] } }, 20],
    [{ type: 'response.reasoning_summary_part.added', item_id: id, output_index: output, summary_index: 0, part: { type: 'summary_text', text: '' } }, 5],
  ];
  for (const delta of chunks(text, 18)) {
    out.push([{ type: 'response.reasoning_summary_text.delta', item_id: id, output_index: output, summary_index: 0, delta }, 15]);
  }
  out.push([{ type: 'response.output_item.done', output_index: output, item: { type: 'reasoning', id, summary: [{ type: 'summary_text', text }] } }, 5]);
  return out;
};

const message = (id, text) => (output) => {
  const out = [[{ type: 'response.output_item.added', output_index: output, item: { type: 'message', role: 'assistant', id, content: [] } }, 20]];
  for (const delta of chunks(text)) {
    out.push([{ type: 'response.output_text.delta', item_id: id, output_index: output, content_index: 0, delta }, 18]);
  }
  out.push([{ type: 'response.output_item.done', output_index: output, item: { type: 'message', role: 'assistant', id, content: [{ type: 'output_text', text }] } }, 5]);
  return out;
};

const functionCall = (callId, name, args, namespace) => (output) => [[{
  type: 'response.output_item.done', output_index: output,
  item: { type: 'function_call', id: `fc_${callId}`, call_id: callId, name, arguments: JSON.stringify(args), ...(namespace ? { namespace } : {}) },
}, 30]];

const customCall = (callId, name, input) => (output) => [[{
  type: 'response.output_item.done', output_index: output,
  item: { type: 'custom_tool_call', id: `ctc_${callId}`, call_id: callId, name, input },
}, 30]];

const webSearch = (id, query, urls) => (output) => [
  [{ type: 'response.output_item.added', output_index: output, item: { type: 'web_search_call', id, status: 'in_progress' } }, 20],
  [{ type: 'response.output_item.done', output_index: output, item: { type: 'web_search_call', id, status: 'completed', action: { type: 'search', query, sources: urls.map((url) => ({ type: 'url', url })) } } }, 400],
];

/**
 * A code-mode cell: Codex 0.171 with its code-mode host offers its tools to
 * the model only through `exec`, a JavaScript cell that calls them on
 * `tools` (`exec`'s description). The cell makes no item of its own; each
 * tool it calls makes the item it always does.
 */
const cell = (callId, js) => customCall(callId, 'exec', js);
const run = (callId, cmd) => cell(callId, `text(await tools.exec_command(${JSON.stringify({ cmd, yield_time_ms: 10000 })}));`);
const planCell = (callId, steps) => cell(callId, `await tools.update_plan(${JSON.stringify(plan(steps))});`);
const patchCell = (callId, patch) => cell(callId, `text(await tools.apply_patch(${JSON.stringify(patch)}));`);

/**
 * A tool's name as Codex offers it, and its namespace when it has one. In
 * code mode the request has no `tools`: they ride an `additional_tools`
 * input item, so this looks through both.
 */
function findTool(request, suffix) {
  const seen = [];
  const walk = (node, namespace) => {
    if (Array.isArray(node)) {
      for (const child of node) {
        const found = walk(child, namespace);
        if (found) return found;
      }
      return null;
    }
    if (!node || typeof node !== 'object') return null;
    if (node.type === 'namespace' && Array.isArray(node.tools)) return walk(node.tools, node.name);
    if (typeof node.name === 'string' && (node.type === 'function' || node.type === 'custom')) {
      seen.push(node.name);
      if (node.name.endsWith(suffix)) return namespace ? { name: node.name, namespace } : { name: node.name };
    }
    for (const value of Object.values(node)) {
      if (value && typeof value === 'object') {
        const found = walk(value, namespace);
        if (found) return found;
      }
    }
    return null;
  };
  const found = walk([request.tools || [], request.input || []], null);
  if (found) return found;
  throw new Error(`Codex offered no tool named *${suffix}: ${JSON.stringify(seen)}`);
}

const ROUTES_PATCH = [
  '*** Begin Patch',
  '*** Update File: src/routes.ts',
  '@@',
  " import { Router } from 'express';",
  '-',
  "-const slug = (s: string) => s.toLowerCase().replace(/\\s+/g, '-');",
  "+import { slug } from './slug.js';",
  ' ',
  ' export const routes = Router();',
  '*** Add File: src/slug.ts',
  '+export const slug = (s: string) =>',
  "+  s.toLowerCase().replace(/\\s+/g, '-');",
  '*** Delete File: NOTES.old',
  '*** End Patch',
].join('\n');

const CLI_PATCH = [
  '*** Begin Patch',
  '*** Update File: src/cli.ts',
  '@@',
  "-const { values } = parseArgs({ options: { name: { type: 'string' } } });",
  "-console.log(`shortened ${values.name}`);",
  "+const { values } = parseArgs({ options: { name: { type: 'string' }, json: { type: 'boolean' } } });",
  '+const result = { shortened: values.name };',
  '+console.log(values.json ? JSON.stringify(result) : `shortened ${values.name}`);',
  '*** End Patch',
].join('\n');

const plan = (steps) => ({ plan: steps.map(([step, status]) => ({ step, status })) });

/**
 * What the model does, by scenario: `({step, child, tools, input}) => reply`.
 * `step` counts the requests of this turn of this thread so far (a retry
 * counts), `child` says a subagent's thread asks. A reply is `{events}`,
 * `{disconnect: events}` (the stream breaks after them) or `{status,
 * headers, json}`.
 */
const MODEL_SCRIPTS = {
  'plain-answer': ({ step }) => [
    () => ({ events: responseEvents('resp_plain_1', [
      reasoning('rs_plain_1', 'The helper is a one-liner in src/routes.ts; explain what it does to a name.'),
      message('msg_plain_1', 'It turns a name into a URL slug: lowercase, with each run of whitespace replaced by one hyphen. `/s/My Page` redirects to `/s/my-page`.'),
    ], { input: 5210, cached: 4096, output: 96, reasoning: 32 }) }),
  ][step](),

  command: ({ step }) => [
    () => ({ events: responseEvents('resp_cmd_1', [
      reasoning('rs_cmd_1', 'Run the test suite first.'),
      run('call_cmd_test', 'node --test'),
    ], { input: 5600, cached: 4096, output: 60, reasoning: 20 }) }),
    () => ({ events: responseEvents('resp_cmd_2', [run('call_cmd_dist', 'ls dist/')], { input: 6400, cached: 5120, output: 40 }) }),
    () => ({ events: responseEvents('resp_cmd_3', [
      message('msg_cmd_done', 'All 3 tests pass. There is no `dist/` yet: nothing has been built.'),
    ], { input: 7000, cached: 6144, output: 30 }) }),
  ][step](),

  'multi-file-edit': ({ step }) => [
    () => ({ events: responseEvents('resp_edit_1', [patchCell('call_edit_patch', ROUTES_PATCH)], { input: 5900, cached: 4096, output: 210, reasoning: 40 }) }),
    () => ({ events: responseEvents('resp_edit_2', [
      message('msg_edit_done', 'Moved `slug` to `src/slug.ts`, imported it in `src/routes.ts`, and deleted `NOTES.old`.'),
    ], { input: 6600, cached: 5120, output: 40 }) }),
  ][step](),

  'mcp-call': ({ step }) => [
    () => ({ events: responseEvents('resp_mcp_1', [cell('call_mcp_issue',
      "const issue = await tools.mcp__linear__get_issue({ id: 'CROW-12' });\ntext(issue.content[0].text);")],
    { input: 5400, cached: 4096, output: 30 }) }),
    () => ({ events: responseEvents('resp_mcp_2', [
      message('msg_mcp_done', 'CROW-12 is the sidebar pill that stays gray after a session resumes. It is in progress and unassigned.'),
    ], { input: 5800, cached: 5120, output: 30 }) }),
  ][step](),

  'web-search': ({ step }) => [
    () => ({ events: responseEvents('resp_web_1', [
      webSearch('ws_web_lts', 'Node.js LTS release schedule', ['https://nodejs.org/en/about/previous-releases', 'https://github.com/nodejs/Release']),
      message('msg_web_done', 'Yes: Node 26 entered LTS in October 2026. Node 24 stays in maintenance until April 2028.'),
    ], { input: 6100, cached: 2048, output: 150, reasoning: 40 }) }),
  ][step](),

  'plan-update': ({ step }) => [
    () => ({ events: responseEvents('resp_plan_1', [planCell('call_plan_1', [
      ["Read the CLI's argument parser", 'in_progress'], ['Add --json and print the result as JSON', 'pending'],
    ])], { input: 5500, cached: 4096, output: 50 }) }),
    () => ({ events: responseEvents('resp_plan_2', [run('call_plan_read', 'sed -n 1,40p src/cli.ts')], { input: 5700, cached: 5120, output: 30 }) }),
    () => ({ events: responseEvents('resp_plan_3', [planCell('call_plan_2', [
      ["Read the CLI's argument parser", 'completed'], ['Add --json and print the result as JSON', 'in_progress'],
    ])], { input: 6000, cached: 5120, output: 50 }) }),
    () => ({ events: responseEvents('resp_plan_4', [patchCell('call_plan_patch', CLI_PATCH)], { input: 6200, cached: 5120, output: 120 }) }),
    () => ({ events: responseEvents('resp_plan_5', [planCell('call_plan_3', [
      ["Read the CLI's argument parser", 'completed'], ['Add --json and print the result as JSON', 'completed'],
    ])], { input: 6500, cached: 6144, output: 50 }) }),
    () => ({ events: responseEvents('resp_plan_6', [
      message('msg_plan_done', 'Added `--json`: the CLI now prints its result as one JSON object.'),
    ], { input: 6700, cached: 6144, output: 30 }) }),
  ][step](),

  subagent: ({ step, child, tools, input }) => {
    if (child) {
      return [
        () => ({ events: responseEvents('resp_sub_c1', [run('call_sub_grep', 'grep -rn TODO src/')], { input: 3000, cached: 0, output: 20 }) }),
        () => ({ events: responseEvents('resp_sub_c2', [
          message('msg_sub_child', '3 TODOs: src/routes.ts (1), src/cli.ts (2).'),
        ], { input: 3300, cached: 2048, output: 20 }) }),
      ][step]();
    }
    const spawn = findTool({ tools, input }, 'spawn_agent');
    const wait = findTool({ tools, input }, 'wait_agent');
    return [
      () => ({ events: responseEvents('resp_sub_1', [functionCall('call_sub_spawn', spawn.name, {
        task_name: 'todo_count', message: 'Count the TODO comments under src/ and list the files.', fork_turns: 'none',
      }, spawn.namespace)], { input: 5600, cached: 4096, output: 60 }) }),
      () => ({ events: responseEvents('resp_sub_2', [run('call_sub_readme', 'cat README.md')], { input: 5900, cached: 5120, output: 20 }) }),
      () => ({ events: responseEvents('resp_sub_3', [functionCall('call_sub_wait', wait.name, { timeout_ms: 30000 }, wait.namespace)], { input: 6100, cached: 5120, output: 20 }) }),
      () => ({ events: responseEvents('resp_sub_4', [
        message('msg_sub_done', 'The README covers setup only. The helper found 3 TODOs: one in `src/routes.ts`, two in `src/cli.ts`.'),
      ], { input: 6500, cached: 6144, output: 40 }) }),
    ][step]();
  },

  'usage-limit': ({ step }) => {
    if (step === 0) {
      // The stream breaks: Codex retries (stream_max_retries = 1).
      return { disconnect: responseEvents('resp_limit_1', [], { input: 0, output: 0 }).slice(0, 1) };
    }
    const resetsAt = Math.floor(Date.now() / 1000) + 2 * 3600 + 17 * 60;
    return {
      status: 429,
      headers: {
        'x-codex-primary-used-percent': '100', 'x-codex-primary-window-minutes': '300', 'x-codex-primary-reset-at': String(resetsAt),
        'x-codex-secondary-used-percent': '41', 'x-codex-secondary-window-minutes': '10080', 'x-codex-secondary-reset-at': String(resetsAt + 4 * 86400),
      },
      json: { error: { type: 'usage_limit_reached', message: 'The usage limit has been reached', plan_type: 'plus', resets_at: resetsAt, resets_in_seconds: resetsAt - Math.floor(Date.now() / 1000) } },
    };
  },

  resume: ({ step, input }) => {
    const text = JSON.stringify(input);
    if (text.includes('Run the tests and tell me what fails.') && !text.includes('Pick up where we left off')) {
      // The earlier turn, run before the recording starts.
      return [
        () => ({ events: responseEvents('resp_resume_0a', [run('call_resume_test', 'node --test')], { input: 5600, cached: 4096, output: 30 }) }),
        () => ({ events: responseEvents('resp_resume_0b', [
          message('msg_resume_0', 'One test fails: `test/routes.test.mjs` > "redirects to /p/:slug". The redirect still uses `/s/`.'),
        ], { input: 6900, cached: 5120, output: 40 }) }),
      ][step]();
    }
    // The resumed thread carries the earlier turn, or the resume lost it.
    if (!text.includes('redirects to /p/:slug')) throw new Error('the resumed thread does not hold the earlier turn');
    return { events: responseEvents('resp_resume_1', [
      message('msg_resume_done', 'The last failing test was `test/routes.test.mjs` > "redirects to /p/:slug": the redirect still uses `/s/`.'),
    ], { input: 15200, cached: 14336, output: 60 }) };
  },
};

/**
 * Serve `script` on loopback. `check(req)` may throw to refuse a request
 * (the gateway checks its headers). Returns `{port, close, requests, problems}`.
 */
async function startMock(script, { check = () => {} } = {}) {
  const requests = [];
  const problems = [];
  const steps = new Map();
  const server = http.createServer((req, res) => {
    let body = '';
    req.on('data', (c) => { body += c; });
    req.on('end', async () => {
      try {
        if (req.method !== 'POST' || !req.url.endsWith('/responses')) {
          res.writeHead(404, { 'content-type': 'application/json' });
          res.end('{"error":{"message":"not found"}}');
          return;
        }
        check(req);
        const parsed = JSON.parse(body);
        const meta = JSON.parse(req.headers['x-codex-turn-metadata'] || '{}');
        const key = `${meta.thread_id}:${meta.turn_id}`;
        const step = steps.get(key) || 0;
        steps.set(key, step + 1);
        const child = typeof meta.agent_name === 'string' && meta.agent_name !== '/root';
        requests.push({ url: req.url, meta, step, child, keys: Object.keys(parsed), input: parsed.input, tools: (parsed.tools || []).map((t) => t.name || t.type) });
        const reply = script({ step, child, tools: parsed.tools, input: parsed.input, meta });
        if (!reply) throw new Error(`the script has no step ${step}${child ? ' for the subagent' : ''}`);
        if (reply.status) {
          res.writeHead(reply.status, { 'content-type': 'application/json', ...reply.headers });
          res.end(JSON.stringify(reply.json));
          return;
        }
        res.writeHead(200, { 'content-type': 'text/event-stream' });
        for (const [event, pause] of reply.events || reply.disconnect) {
          if (pause) await sleep(pause);
          res.write(`event: ${event.type}\ndata: ${JSON.stringify(event)}\n\n`);
        }
        if (reply.disconnect) {
          await sleep(30);
          res.destroy();
          return;
        }
        res.end();
      } catch (error) {
        problems.push(error.message);
        if (!res.headersSent) res.writeHead(500, { 'content-type': 'application/json' });
        res.end(JSON.stringify({ error: { message: error.message } }));
      }
    });
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  return {
    port: server.address().port, requests, problems,
    close: () => new Promise((resolve) => { server.closeAllConnections(); server.close(resolve); }),
  };
}

// --- The scenarios -----------------------------------------------------------------

const SCENARIOS = {
  'plain-answer': { n: 1, description: 'One turn that reasons, then answers in streamed text.', messages: ['What does the slug helper in src/routes.ts do?'] },
  command: { n: 2, description: 'Two commands: a test run that passes, then one that fails.', messages: ['Run the tests, then list what the build wrote to dist/.'] },
  'multi-file-edit': { n: 3, description: 'One apply_patch that updates, adds and deletes a file.', messages: ['Move the slug helper into its own module and drop the old notes file.'] },
  'mcp-call': { n: 4, description: 'A call to an MCP server\'s read-only tool.', messages: ['What is CROW-12 about?'] },
  'web-search': { n: 5, description: 'A web search, then the answer.', messages: ['Is there a newer Node LTS than 24?'] },
  'plan-update': { n: 6, description: 'A plan updated three times around a command and an edit.', messages: ['Add a --json flag to the CLI.'] },
  subagent: { n: 7, description: 'A subagent spawned to count TODOs while the main agent reads the README, then waited on.', messages: ['Have a helper count the TODOs under src/ while you read the README.'] },
  'usage-limit': { n: 8, description: 'A stream that breaks and is retried, then a usage limit that fails the turn.', messages: ['Refactor the router.'] },
  resume: {
    n: 9,
    description: 'A new runner resumes a stored thread through the gateway (upstream auto) and runs a turn on it.',
    gateway: true,
    files: FAILING_TEST,
    before: ['Run the tests and tell me what fails.'],
    messages: ['Pick up where we left off: what was the last failing test?'],
  },
};

function configToml({ ws, home, mockPort }) {
  return `check_for_update_on_startup = false
model = "${MODEL}"
model_provider = "mock"
model_reasoning_effort = "medium"

[analytics]
enabled = false

[features]
multi_agent_v2 = true

[tools.update_plan]
enabled = true

[model_providers.mock]
name = "Mock Responses API"
base_url = "http://127.0.0.1:${mockPort}/v1"
wire_api = "responses"
requires_openai_auth = false
request_max_retries = 0
stream_max_retries = 1

[sandbox_workspace_write]
writable_roots = ["${home}/.cache/acme"]
network_access = false

[shell_environment_policy]
inherit = "all"
exclude = ["AWS_*", "NPM_TOKEN"]

[projects."${ws}"]
trust_level = "trusted"

[mcp_servers.linear]
command = "${process.execPath}"
args = ["${home}/.local/bin/linear-mcp.mjs"]
`;
}

/** Run messages on a bridge until each one's turn has completed. */
async function runMessages(bridge, events, texts, ids) {
  for (const [i, text] of texts.entries()) {
    const before = events.filter((e) => e.type === 'turn.completed').length;
    const problem = bridge.handle({ op: 'message', command_id: ids[i], text });
    if (problem) throw new Error(`the bridge refused the message: ${problem}`);
    const deadline = Date.now() + TURN_TIMEOUT_MS;
    while (events.filter((e) => e.type === 'turn.completed').length <= before || bridge.translator.openTurnId) {
      if (Date.now() > deadline) throw new Error(`no turn.completed for "${text}" within ${TURN_TIMEOUT_MS / 1000} s`);
      await sleep(50);
    }
  }
}

function labelOf(frames, { direction, frame }) {
  if (frame.method) return frame.method;
  const request = frames.find((entry) => entry.direction !== direction && entry.frame.method && entry.frame.id === frame.id);
  return request ? request.frame.method : 'response';
}

/** Replace the scratch folder's paths, the ports, node's path and the host name, longest first. */
function scrubText(text, pairs) {
  let out = text;
  for (const [from, to] of pairs) out = out.split(from).join(to);
  return out;
}

function leaks(text, needles) {
  return needles.filter(([needle]) => needle && text.includes(needle)).map(([, what]) => what);
}

export async function recordScenario(name, { codexPath, keep = false, log = () => {} }) {
  const plan = SCENARIOS[name];
  if (!plan) throw new Error(`unknown scenario ${name}; one of: ${Object.keys(SCENARIOS).join(', ')}`);
  const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), `crow-codex-runner-${name}-`)));
  const ws = path.join(root, 'work', 'acme-api');
  const home = path.join(root, 'home');
  const codexHome = path.join(home, '.codex');
  const tmp = path.join(root, 'tmp');
  for (const dir of [ws, codexHome, tmp, path.join(home, '.cache', 'acme'), path.join(home, '.local', 'bin')]) fs.mkdirSync(dir, { recursive: true });
  writeFiles(ws, { ...WORKSPACE, ...(plan.files || {}) });
  git(ws, 'init', '-q');
  git(ws, 'add', '-A');
  git(ws, 'commit', '-q', '-m', 'acme-api');
  fs.writeFileSync(path.join(home, '.local', 'bin', 'linear-mcp.mjs'), LINEAR_MCP);

  const script = MODEL_SCRIPTS[name];
  const mock = await startMock(script);
  const gatewaySeen = [];
  const gateway = await startMock(script, {
    check: (req) => {
      const h = req.headers;
      gatewaySeen.push({ upstream: h['x-corveil-upstream'], session: h['x-crow-session'], version: h['x-crow-version'] });
      if (h['x-corveil-key'] !== FAKE_GATEWAY_KEY) throw new Error('the gateway request has no X-Corveil-Key, or the wrong one');
      if (h['x-crow-session'] !== SESSION_ID) throw new Error('the gateway request has no X-Crow-Session');
      if (!h['x-corveil-upstream']) throw new Error('the gateway request has no X-Corveil-Upstream');
    },
  });
  fs.writeFileSync(path.join(codexHome, 'config.toml'), configToml({ ws, home, mockPort: mock.port }));

  const env = {
    PATH: process.env.PATH, HOME: home, TMPDIR: `${tmp}/`, CODEX_HOME: codexHome, LANG: 'en_US.UTF-8', TZ: 'UTC', RUST_LOG: 'warn',
    ...(plan.gateway ? { CROW_CORVEIL_GATEWAY_KEY: FAKE_GATEWAY_KEY } : {}),
  };
  const gatewayOption = plan.gateway ? { base_url: `http://127.0.0.1:${gateway.port}/v1`, upstream: 'auto' } : null;
  const bridgeFor = ({ resume, events, frames }) => createCodexBridge({
    sessionId: SESSION_ID,
    emit: (e) => events.push(e),
    options: { cwd: ws, binary: codexPath, resume, permissionMode: 'default', model: null, effort: null, gateway: gatewayOption },
    spawnAppServer: (o) => spawnCodexAppServer({
      ...o, tap: frames ? (direction, frame) => frames.push({ direction, frame: JSON.parse(JSON.stringify(frame)) }) : undefined,
    }),
    env,
    crowVersion: '0.0.0',
    log: (m) => log(`${name}: ${m}`),
    onFatal: (why) => log(`${name}: fatal: ${why}`),
  });

  try {
    let resume = null;
    if (plan.before) {
      const events = [];
      const first = bridgeFor({ resume: null, events });
      await first.load();
      await runMessages(first, events, plan.before, plan.before.map((_, i) => commandId(plan.n, 5 + i)));
      resume = first.conversationId;
      await first.close();
    }
    const frames = [];
    const events = [];
    const at = new Date().toISOString();
    const bridge = bridgeFor({ resume, events, frames });
    await bridge.load();
    await runMessages(bridge, events, plan.messages, plan.messages.map((_, i) => commandId(plan.n, i)));
    // What Codex says after the last turn (its thread going idle, a subagent's end).
    await sleep(500);
    const version = bridge.harnessVersion;
    await bridge.close();
    const problems = [...mock.problems, ...gateway.problems];
    if (problems.length) throw new Error(`the mock model refused a request: ${problems.join('; ')}`);
    if (plan.gateway && !gatewaySeen.length) throw new Error('nothing went through the gateway');

    const pairs = [
      [ws, REPLAY_PATHS.workspace], [codexHome, REPLAY_PATHS.codexHome], [tmp, REPLAY_PATHS.tmp], [home, REPLAY_PATHS.home],
      [`http://127.0.0.1:${mock.port}`, REPLAY_PATHS.mock], [`http://127.0.0.1:${gateway.port}`, REPLAY_PATHS.gateway],
      [process.execPath, REPLAY_PATHS.node], [path.dirname(fs.realpathSync(codexPath)), REPLAY_PATHS.codexBin],
      [path.dirname(codexPath), REPLAY_PATHS.codexBin], [os.hostname(), REPLAY_HOST],
    ].sort((a, b) => b[0].length - a[0].length);
    const scrubbed = frames.map(({ direction, frame }) => ({ direction, frame: JSON.parse(scrubText(JSON.stringify(frame), pairs)) }));
    const clean = sanitizeFrames(scrubbed, { workspaces: [], home: os.homedir(), hostname: os.hostname() });
    const start = {
      cwd: REPLAY_PATHS.workspace, resume, permission_mode: 'default',
      ...(gatewayOption ? { gateway: { base_url: `${REPLAY_PATHS.gateway}/v1`, upstream: 'auto' }, env: { CROW_CORVEIL_GATEWAY_KEY: FAKE_GATEWAY_KEY } } : {}),
      at,
    };
    const header = {
      type: 'transcript_start', provider: 'codex', protocol: 'codex.app-server', version: version || 'unknown', scenario: name,
      metadata: {
        source: 'record-codex-runner-transcripts', description: plan.description, recordedAt: at.slice(0, 10), model: MODEL,
        modelScript: 'scripts/record-codex-runner-transcripts.mjs (MODEL_SCRIPTS)', start,
      },
    };
    const records = [header, ...clean.map((entry, index) => ({
      type: entry.direction === 'outbound' ? 'expect_outbound' : 'emit_inbound',
      label: labelOf(frames, frames[index]),
      frame: entry.frame,
    }))];
    const needles = [
      [root, 'the scratch folder'], [os.homedir(), 'the home folder'], [os.tmpdir(), 'the temp folder'],
      ['/private/', 'a /private path'], ['/var/folders', 'a /var/folders path'], [process.execPath, "node's path"],
      [os.userInfo().username.length >= 4 ? os.userInfo().username : null, 'the user name'],
      ['127.0.0.1:', 'a loopback port'],
    ];
    const leaked = records.map((r, i) => [i, r.label || r.type, leaks(JSON.stringify(r), needles)]).filter(([, , found]) => found.length);
    if (leaked.length) {
      if (keep) fs.writeFileSync(path.join(root, 'rejected.ndjson'), records.map((r) => JSON.stringify(r)).join('\n'));
      const where = leaked.slice(0, 8).map(([i, label, found]) => `${i} ${label} (${found.join(', ')})`).join('; ');
      throw new Error(`the transcript still holds this machine's paths or names, so nothing was written: ${where}`);
    }
    return { records, events, requests: mock.requests.concat(gateway.requests), root, gatewaySeen };
  } finally {
    await mock.close();
    await gateway.close();
    if (keep) fs.writeFileSync(path.join(root, 'requests.json'), JSON.stringify(mock.requests.concat(gateway.requests), null, 1));
    else fs.rmSync(root, { recursive: true, force: true });
  }
}

function parseArgs(argv) {
  const args = { scenarios: [] };
  for (let i = 0; i < argv.length; i += 1) {
    const flag = argv[i];
    const value = () => {
      if (i + 1 >= argv.length) throw new Error(`${flag} needs a value`);
      i += 1;
      return argv[i];
    };
    if (flag === '--codex') args.codex = value();
    else if (flag === '--scenario') args.scenarios.push(value());
    else if (flag === '--keep') args.keep = true;
    else if (flag === '--verbose') args.verbose = true;
    else if (flag === '-h' || flag === '--help') args.help = true;
    else throw new Error(`unknown argument ${flag}`);
  }
  return args;
}

async function main() {
  const args = parseArgs(process.argv.slice(2));
  if (args.help || !args.codex) {
    process.stdout.write(`usage: record-codex-runner-transcripts.mjs --codex <path> [--scenario <${Object.keys(SCENARIOS).join('|')}>]... [--keep] [--verbose]\n`);
    process.exitCode = args.help ? 0 : 2;
    return;
  }
  const log = args.verbose ? (m) => process.stderr.write(`${m}\n`) : () => {};
  fs.mkdirSync(OUT, { recursive: true });
  for (const name of args.scenarios.length ? args.scenarios : Object.keys(SCENARIOS)) {
    const { records, root } = await recordScenario(name, { codexPath: path.resolve(args.codex), keep: args.keep, log });
    const out = path.join(OUT, `${name}.ndjson`);
    fs.writeFileSync(out, `${records.map((r) => JSON.stringify(r)).join('\n')}\n`);
    process.stdout.write(`${name}: ${records.length - 1} frames from Codex ${records[0].version} → ${path.relative(process.cwd(), out)}${args.keep ? ` (scratch kept: ${root})` : ''}\n`);
  }
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main().catch((error) => {
    process.stderr.write(`record-codex-runner-transcripts: ${error.message}\n`);
    process.exit(1);
  });
}
