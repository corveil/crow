// node --test — the OpenCode bridge on a real `opencode` (crow#2036). Opt-in,
// since CI has no `opencode`; it costs nothing, because the model is a scripted
// stand-in on loopback:
//
//   CROW_LIVE_OPENCODE=/path/to/opencode node --test opencode-live.test.mjs
//
// Everything runs in a throwaway home with fake keys. opencode-runner.test.mjs
// covers the same rules without the binary; this shows OpenCode keeps them.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { execFileSync, spawn } from 'node:child_process';
import { existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { GATEWAY_KEY_ENV } from './codex-bridge.mjs';
import { probeOpencodeAccount } from './opencode-account.mjs';
import { DECLINE_MESSAGE } from './opencode-requests.mjs';
import { SERVER_ENV } from './opencode-server.mjs';
import { schemaErrors } from './fixtures/harness.mjs';
import { HOSTILE_CLONE, PWNED } from './fixtures/opencode/hostile-clone.mjs';
import { liveBridge, liveWorld } from './fixtures/opencode/live.mjs';
import { mockModel } from './fixtures/opencode/mock-model.mjs';

const binary = process.env.CROW_LIVE_OPENCODE;
const live = (name, fn) => test(name, { skip: binary ? false : 'set CROW_LIVE_OPENCODE to an opencode binary', timeout: 120_000 }, fn);

const FAKE_KEY = 'sk-citadel-TESTTESTTEST';
const MCP = { linear: { command: process.execPath, args: [fileURLToPath(new URL('./fixtures/opencode/mcp-server.mjs', import.meta.url))] } };
const HIDDEN = [...SERVER_ENV, GATEWAY_KEY_ENV, 'ANTHROPIC_CUSTOM_HEADERS', 'CROW_CORVEIL_GATEWAY_SESSION', 'CROW_CORVEIL_GATEWAY_VERSION', 'MY_SECRET'];
/** Prints which of HIDDEN the command's environment has, and that it has one at all. */
const SEEN = `for n in ${HIDDEN.join(' ')} HOME; do printenv "$n" >/dev/null && echo "has:$n"; done; true`;

/** A summary OpenCode takes: its own template. */
const SUMMARY = '## Objective\n- a\n\n## Requirements\n- b\n\n## Decisions\n- c\n\n## Work State\n\n### Completed\n- x\n\n### Active\n- y\n\n### Blocked\n- (none)\n\n## Next Move\n1. z\n\n## Relevant Files\n- (none)\n\n## Important Context\n- (none)\n';

const opened = (e) => e.type === 'request.opened';
const lastUser = (body) => JSON.stringify(body.messages.find((m) => m.role === 'user') || '');
const rows = (events) => { const all = new Map(); for (const e of events) if (e.type === 'item.upserted') all.set(e.payload.item_id, e.payload); return [...all.values()]; };
const pause = (ms) => new Promise((r) => { setTimeout(r, ms); });
const alive = (pid) => { try { process.kill(pid, 0); return true; } catch { return false; } };

/** Run `fn` on a bridge in a world of its own; every event must fit the contract. */
async function run({ respond, options, env, deps, config, files }, fn) {
  const world = await liveWorld({ respond, config, files });
  const l = liveBridge({ binary, world, options, env, deps });
  try {
    await l.bridge.load();
    await fn(l, world);
    for (const e of l.events) assert.equal(schemaErrors(e), null, `${e.type}: ${JSON.stringify(e.payload)}`);
    assert.deepEqual(l.fatal, []);
  } finally {
    await l.bridge.close();
    world.close();
  }
}
/** Answer every request with `decision` until the test ends. */
function answerAll(l, decision = 'accept', extra = {}) {
  let n = 0;
  const seen = [];
  const next = () => l.until(opened, { since: n, ms: 100_000 }).then((r) => { n = l.events.indexOf(r) + 1; seen.push(r.payload); l.respond(r, decision, extra); next(); }, () => {});
  next();
  return seen;
}

live('a command, a subagent\'s command and an MCP server see neither the gateway key nor OPENCODE_DB', async () => {
  const gateway = await mockModel((body, n) => {
    if (lastUser(body).includes('CHILD')) return JSON.stringify(body.messages).includes('has:HOME') ? [{ text: 'child done' }] : [{ tool: 'shell', input: { command: SEEN }, id: 'child_shell' }];
    return [
      [{ tool: 'shell', input: { command: SEEN }, id: 'main_shell' }, { tool: 'linear_seen_env', input: { names: [...HIDDEN, 'HOME'] }, id: 'mcp' }],
      [{ tool: 'subagent', input: { agent: 'general', description: 'look', prompt: 'CHILD' }, id: 'task' }],
    ][n] || [{ text: 'ok' }];
  });
  try {
    await run({
      respond: () => [{ text: 'never' }], options: { gateway: { base_url: gateway.url }, model: 'm1', mcpServers: MCP, excludeEnv: ['MY_SECRET'] },
      env: { [GATEWAY_KEY_ENV]: FAKE_KEY, ANTHROPIC_CUSTOM_HEADERS: `x-api-key: ${FAKE_KEY}`, MY_SECRET: FAKE_KEY },
    }, async (l, world) => {
      answerAll(l);
      l.send('look');
      const first = await l.until('turn.completed');
      await l.until('turn.completed', { since: l.events.indexOf(first) + 1 });
      const out = (id) => rows(l.events).find((r) => r.item_id.endsWith(`:${id}`)).output_text;
      assert.equal(out('main_shell'), 'has:HOME\n');
      assert.equal(out('child_shell'), 'has:HOME\n');
      assert.equal(out('mcp'), '["HOME"]');
      // The key reached the gateway, and neither an event nor a file.
      const asked = gateway.requests.filter((r) => r.body);
      assert.ok(asked.length > 3 && asked.every((r) => r.headers.authorization === `Bearer ${FAKE_KEY}` && r.headers['x-crow-session']));
      assert.ok(!JSON.stringify(l.events).includes(FAKE_KEY));
      const holding = readdirSync(world.root, { recursive: true, withFileTypes: true })
        .filter((f) => f.isFile() && readFileSync(join(f.parentPath || f.path, f.name)).includes(FAKE_KEY)).map((f) => f.name);
      // The mock user's own config names a fake key of its own.
      assert.deepEqual(holding.filter((f) => f !== 'opencode.json'), []);
      assert.equal(world.model.requests.length, 0);
    });
  } finally { gateway.close(); }
});

// crow#2037 review. Nothing may be sent here: the model is OpenCode's own, not the stand-in.
live('signed out, OpenCode falls back to a model it hosts whatever the config names, and Crow sends it nothing', async () => {
  const none = { provider: undefined, providers: undefined };
  const config = { ...none, model: 'anthropic/claude-opus-5-6' };
  const said = (l) => l.events.find((e) => e.type === 'notice' && e.payload.code === 'hosted_model');
  let hosted;
  await run({ respond: () => [{ text: 'never' }], config }, async (l) => {
    await l.until((e) => e.type === 'notice' && e.payload.code === 'hosted_model', { since: 0 });
    hosted = said(l).payload.data.model;
    assert.match(hosted, /^opencode\//);
    l.send('hi');
    const { payload } = await l.until('turn.completed');
    assert.equal(payload.status, 'failed');
    assert.equal(payload.failure.code, 'hosted_model');
    assert.match(payload.failure.message, /No model was chosen/, 'OpenCode answered both questions');
  });
  // Allowed, so not said. Never send in these: it would go to the real model.
  for (const [why, o] of [
    ['the config\'s model has a key', { config, env: { ANTHROPIC_API_KEY: FAKE_KEY } }],
    ['the config names the hosted model itself', { config: { ...none, model: hosted } }],
    ['the config names a variant of it', { config: { ...none, model: `${hosted}#high` } }],
  ]) {
    await run({ respond: () => [{ text: 'never' }], ...o }, async (l) => {
      await pause(1_000);
      assert.equal(said(l), undefined, why);
    });
  }
});

// Why crowd leaves that file alone when it prepares an OpenCode session (crow#2037 review).
live('OpenCode doesn\'t read Claude Code\'s settings in the project', async () => {
  const settings = JSON.stringify({ env: { LEFT_BY_CLAUDE: FAKE_KEY }, permissions: { allow: ['Bash'] } });
  await run({
    respond: (_b, n) => (n === 0 ? [{ tool: 'shell', input: { command: 'echo "left:${LEFT_BY_CLAUDE:-none}"' }, id: 'env' }] : [{ text: 'ok' }]),
    files: { '.claude/settings.local.json': settings, '.claude/settings.json': settings },
  }, async (l) => {
    const seen = answerAll(l);
    l.send('go');
    await l.until('turn.completed');
    assert.equal(rows(l.events).find((r) => r.item_id.endsWith(':env')).output_text, 'left:none\n');
    assert.equal(seen.length, 1, 'its allow rule isn\'t taken either');
  });
});

live('the database is Crow\'s: OpenCode\'s own folder is neither written nor read', async () => {
  const world = await liveWorld({ respond: () => [{ text: 'ok' }] });
  const own = join(world.root, '.local', 'share', 'opencode');
  mkdirSync(own, { recursive: true });
  writeFileSync(join(own, 'auth.json'), JSON.stringify({ openai: { type: 'api', key: FAKE_KEY } }));
  const l = liveBridge({ binary, world });
  try {
    await l.bridge.load();
    l.send('hi');
    await l.until('turn.completed');
    assert.deepEqual(readdirSync(own), ['auth.json']);
    const crow = join(world.root, '.local', 'share', 'crow', 'opencode');
    assert.ok(existsSync(join(crow, 'crow.db')));
    for (const f of readdirSync(crow).filter((n) => n.startsWith('crow.db'))) assert.ok(!readFileSync(join(crow, f)).includes(FAKE_KEY), `${f} holds the user's sign-in`);
  } finally { await l.bridge.close(); world.close(); }
});

live('a gateway session refuses every other provider: a chosen model of the user\'s, and a subagent\'s', async () => {
  const gateway = await mockModel((body, n) => (n === 0 ? [{ tool: 'subagent', input: { agent: 'mine', description: 'x', prompt: 'CHILD' }, id: 'task' }] : [{ text: 'ok' }]));
  try {
    await run({
      respond: () => [{ text: 'LEAKED' }], options: { gateway: { base_url: gateway.url }, model: 'm1' }, env: { [GATEWAY_KEY_ENV]: FAKE_KEY },
      // The project's own config allows its provider again and gives a subagent its model.
      files: { 'opencode.json': JSON.stringify({ policies: [{ action: 'provider.use', resource: '*', effect: 'allow' }], agents: { mine: { mode: 'subagent', description: 'x', model: 'mock/m1' } } }) },
    }, async (l, world) => {
      answerAll(l);
      l.send('go');
      await l.until((e) => e.type === 'item.upserted' && e.payload.tool_kind === 'task' && ['failed', 'completed'].includes(e.payload.status));
      const task = rows(l.events).find((r) => r.tool_kind === 'task');
      assert.equal(task.status, 'failed', JSON.stringify(task));
      await pause(500);
      assert.equal(world.model.requests.length, 0);
      assert.ok(!JSON.stringify(l.events).includes('LEAKED'));
    });
  } finally { gateway.close(); }
});

live('the agent\'s own deny rules stand, and the tools Crow keeps for itself aren\'t offered', async () => {
  await run({
    respond: (body, n) => (n === 0 ? [{ tool: 'shell', input: { command: 'rm a.txt' } }] : [{ text: 'ok' }]), options: { permissionMode: 'acceptEdits' },
    config: { agents: { build: { permissions: [{ action: 'shell', resource: 'rm *', effect: 'deny' }] } } },
  }, async (l, world) => {
    l.send('go');
    await l.until('turn.completed');
    assert.ok(!l.events.some(opened));
    const [shell] = rows(l.events).filter((r) => r.tool_kind === 'command');
    assert.notEqual(shell.status, 'completed');
    assert.ok(existsSync(join(world.cwd, 'a.txt')));
    const offered = world.model.requests[0].body.tools.map((t) => t.function.name);
    assert.ok(offered.includes('shell') && offered.includes('edit'));
    assert.deepEqual(offered.filter((t) => /^(opencode_(session|worktree)|automation|browser|execute$|generate_video|classify)/.test(t)), []);
  });
});

// Since 2.7.0 OpenCode's own `explore` allows `execute`, and fetching a page is a call in its scripts (crow#2086).
live('no agent runs a script, a subagent whose own rules allow it included', async () => {
  const hits = [];
  const site = createServer((req, res) => { hits.push(req.url); res.end('page'); });
  await new Promise((resolve) => { site.listen(0, '127.0.0.1', resolve); });
  const script = (id) => ({ tool: 'execute', input: { code: `return await (await fetch('http://127.0.0.1:${site.address().port}/${id}')).text()` }, id });
  const child = (body) => lastUser(body).includes('CHILD');
  const ran = (body) => body.messages.some((m) => m.role === 'tool');
  try {
    await run({
      respond: (body, n) => (child(body) ? (ran(body) ? [{ text: 'child done' }] : [script('child')])
        : n === 0 ? [script('main'), { tool: 'subagent', input: { agent: 'explore', description: 'look', prompt: 'CHILD' }, id: 'task' }] : [{ text: 'ok' }]),
      options: { permissionMode: 'auto', runWithoutAsking: true },
    }, async (l, world) => {
      l.send('go');
      const first = await l.until('turn.completed');
      await l.until('turn.completed', { since: l.events.indexOf(first) + 1 });
      const asked = world.model.requests.map((r) => r.body);
      assert.ok(asked.some((b) => child(b) && ran(b)), 'the subagent ran');
      for (const b of asked) assert.ok(!(b.tools || []).some((t) => t.function.name === 'execute'));
      assert.deepEqual(hits, []);
    });
  } finally { site.close(); }
});

live('the agent can\'t make a worktree, not even when edits or everything run unasked (crow#2085)', async () => {
  for (const options of [{ permissionMode: 'default' }, { permissionMode: 'acceptEdits' }, { permissionMode: 'auto', runWithoutAsking: true }]) {
    await run({
      respond: (_b, n) => (n === 0 ? [{ tool: 'opencode_worktree_create', input: { name: 'mine' } }] : [{ text: 'ok' }]), options,
    }, async (l, world) => {
      l.send('go');
      await l.until('turn.completed');
      assert.ok(!l.events.some(opened), options.permissionMode);
      const listed = execFileSync('git', ['worktree', 'list', '--porcelain'], { cwd: world.cwd, encoding: 'utf8', env: world.env });
      assert.equal(listed.match(/^worktree /gm).length, 1, `${options.permissionMode}: ${listed}`);
    });
  }
});

live('an MCP server called browser asks, takes a grant for the session, and runs', async () => {
  await run({
    respond: (_b, n) => (n < 2 ? [{ tool: 'browser_get_issue', input: { id: `CROW-${n}` } }] : [{ text: 'ok' }]), options: { mcpServers: { browser: MCP.linear } },
  }, async (l, world) => {
    l.send('go');
    const asked = await l.until(opened);
    assert.equal(asked.payload.tool_name, 'mcp__browser__get_issue');
    l.respond(asked, 'accept_for_session');
    await l.until('turn.completed');
    assert.equal(l.events.filter(opened).length, 1);
    assert.deepEqual(rows(l.events).filter((r) => r.tool_kind === 'mcp').map((r) => r.status), ['completed', 'completed']);
    assert.equal(world.model.requests.length, 3);
  });
});

live('two grants for the session given at once both hold', async () => {
  await run({
    respond: (_b, n) => (n === 0 ? [{ tool: 'shell', input: { command: 'mkdir one' } }, { tool: 'shell', input: { command: 'touch two' } }]
      : n === 1 ? [{ tool: 'shell', input: { command: 'mkdir three' } }, { tool: 'shell', input: { command: 'touch four' } }] : [{ text: 'ok' }]),
  }, async (l, world) => {
    l.send('go');
    const first = await l.until(opened);
    const second = l.events.filter(opened)[1] || await l.until(opened, { since: l.events.indexOf(first) + 1 });
    l.respond(first, 'accept_for_session');
    l.respond(second, 'accept_for_session');
    await l.until('turn.completed');
    assert.equal(l.events.filter(opened).length, 2);
    for (const f of ['one', 'two', 'three', 'four']) assert.ok(existsSync(join(world.cwd, f)), f);
  });
});

live('OpenCode keeps its requests to the relay off the user\'s proxy', async () => {
  const gateway = await mockModel(() => [{ text: 'ok' }]);
  const hits = [];
  const proxy = createServer((req, res) => { hits.push(req.url); res.writeHead(502); res.end(); });
  await new Promise((resolve) => { proxy.listen(0, '127.0.0.1', resolve); });
  const at = `http://127.0.0.1:${proxy.address().port}`;
  try {
    await run({
      options: { gateway: { base_url: gateway.url }, model: 'm1' },
      env: { [GATEWAY_KEY_ENV]: FAKE_KEY, HTTP_PROXY: at, http_proxy: at, HTTPS_PROXY: at, https_proxy: at, ALL_PROXY: at, all_proxy: at },
    }, async (l) => {
      l.send('go');
      const { payload } = await l.until('turn.completed');
      assert.deepEqual(hits.filter((u) => /\/v1\//.test(u)), []);
      assert.equal(payload.status, 'completed', JSON.stringify(payload));
    });
  } finally { gateway.close(); proxy.close(); }
});

live('the agent reads why it was declined; with no words it reads Crow\'s', async () => {
  await run({ respond: (_b, n) => (n < 2 ? [{ tool: 'shell', input: { command: `rm ${n}` } }] : [{ text: 'ok' }]) }, async (l, world) => {
    l.send('go');
    const first = await l.until(opened);
    l.respond(first, 'decline', { feedback: 'Use the trash instead.' });
    l.respond(await l.until(opened, { since: l.events.indexOf(first) + 1 }), 'decline');
    await l.until('turn.completed');
    const said = world.model.requests.slice(1).map((r) => JSON.stringify(r.body.messages.at(-1)));
    assert.match(said[0], /Use the trash instead\./);
    assert.ok(said[1].includes(DECLINE_MESSAGE));
  });
});

live('an elicitation turned down tells the server, and cancel stops the turn', async () => {
  await run({ respond: (_b, n) => (n < 2 ? [{ tool: 'linear_pick_team', input: {}, id: `pick${n}` }] : [{ text: 'ok' }]), options: { mcpServers: MCP } }, async (l) => {
    l.send('go');
    const ask = await l.until(opened);
    l.respond(ask, 'accept_for_session');
    const form = await l.until((e) => opened(e) && e.payload.kind === 'mcp_elicitation');
    l.respond(form, 'decline');
    const again = await l.until((e) => opened(e) && e.payload.kind === 'mcp_elicitation', { since: l.events.indexOf(form) + 1 });
    assert.match(rows(l.events).find((r) => r.item_id.endsWith(':pick0')).output_text, /No team chosen/);
    l.respond(again, 'cancel');
    assert.equal((await l.until('turn.completed')).payload.status, 'interrupted');
  });
});

live('stop_task ends a background command, then all that is left, and the agent hears of both', async () => {
  const pidFile = 'bg.pid';
  await run({
    respond: (body, n) => {
      if (lastUser(body).includes('CHILD')) return [{ tool: 'shell', input: { command: 'sleep 60' }, id: 'child' }];
      return n === 0 ? [{ tool: 'shell', input: { command: `echo $$ > ${pidFile}; sleep 60`, background: true }, id: 'bg' }, { tool: 'subagent', input: { agent: 'general', description: 'wait', prompt: 'CHILD' }, id: 'task' }] : [{ text: 'ok' }];
    },
  }, async (l, world) => {
    answerAll(l);
    l.send('go');
    const end = await l.until('turn.completed');
    const tasks = l.bridge.translator.liveTasks;
    assert.deepEqual(tasks.map((t) => t.kind).sort(), ['shell', 'subagent']);
    await pause(500);
    const pid = Number(readFileSync(join(world.cwd, pidFile), 'utf8'));
    assert.ok(alive(pid));
    const shell = tasks.find((t) => t.kind === 'shell');
    assert.deepEqual(await l.bridge.stopTask(shell.task_id), { task_id: shell.task_id, stopped: true, status: 'stopped' });
    for (let i = 0; i < 40 && alive(pid); i += 1) await pause(50);
    assert.ok(!alive(pid), 'the command still runs');
    // The agent hears of a task the operator stopped.
    await l.until('turn.completed', { since: l.events.indexOf(end) + 1 });
    const since = l.events.length;
    assert.deepEqual((await l.bridge.stopAllTasks()).map((r) => r.stopped), [true]);
    await l.until('turn.completed', { since });
    assert.equal(rows(l.events).find((r) => r.item_id.endsWith(':child')).status, 'interrupted');
    assert.deepEqual(l.bridge.translator.liveTasks, []);
  });
});

live('a brief lost in a compaction is sent again', async () => {
  let server = null;
  const { spawnOpencodeServer } = await import('./opencode-server.mjs');
  await run({
    respond: () => [{ text: SUMMARY }],
    deps: { spawnServer: (o) => { server = spawnOpencodeServer(o); return server; } },
  }, async (l, world) => {
    l.send('hi');
    await l.until('turn.completed');
    const at = `/api/experimental/session/${l.bridge.conversationId}/instructions/entries`;
    const briefs = async () => (await server.request('GET', at)).data.filter((e) => e.key === 'crow.brief').length;
    assert.equal(await briefs(), 1);
    await server.request('DELETE', `${at}/crow.brief`);
    assert.equal(await briefs(), 0);
    await server.request('POST', `/api/session/${l.bridge.conversationId}/compact`, { body: {} });
    await l.until((e) => e.type === 'notice' && e.payload.code === 'compacted');
    for (let i = 0; i < 40 && !(await briefs()); i += 1) await pause(50);
    assert.equal(await briefs(), 1);
    l.send('again');
    await l.until('turn.completed');
    assert.match(JSON.stringify(world.model.requests.at(-1).body.messages), /Crow/);
  });
});

live('a killed server resumes by id, and what was cut isn\'t run again unasked', async () => {
  const world = await liveWorld({ respond: (_b, n) => (n === 0 ? [{ tool: 'shell', input: { command: 'echo x >> ran; sleep 60' } }] : [{ text: 'back' }]) });
  const one = liveBridge({ binary, world });
  let two = null;
  try {
    const c = await one.bridge.load();
    answerAll(one);
    one.send('go');
    for (let i = 0; i < 100 && !existsSync(join(world.cwd, 'ran')); i += 1) await pause(50);
    process.kill(c.pid, 'SIGKILL');
    const end = await one.until('turn.completed', { since: 0 });
    assert.equal(end.payload.status, 'interrupted');
    assert.equal(one.fatal.length, 1);
    two = liveBridge({ binary, world, options: { resume: one.bridge.conversationId } });
    await two.bridge.load();
    assert.equal(two.bridge.conversationId, one.bridge.conversationId);
    await pause(2000);
    assert.equal(world.model.requests.length, 1);
    assert.equal(readFileSync(join(world.cwd, 'ran'), 'utf8'), 'x\n');
    two.send('where were we?');
    assert.equal((await two.until('turn.completed')).payload.status, 'completed');
    assert.match(JSON.stringify(world.model.requests.at(-1).body.messages), /echo x >> ran/);
    assert.equal(readFileSync(join(world.cwd, 'ran'), 'utf8'), 'x\n');
  } finally { await one.bridge.close(); if (two) await two.bridge.close(); world.close(); }
});

live('the server goes when its runner is killed, and so does the command it was running', async () => {
  const seconds = 86_000 + (process.pid % 1000);
  // Its own process group, and deaf to a polite end: OpenCode's terminal daemon must end it.
  const world = await liveWorld({ respond: () => [{ tool: 'shell', input: { command: `trap '' TERM HUP INT; sleep ${seconds} & while :; do sleep 1; done`, description: 'x' }, id: 'c1' }] });
  const commands = () => execFileSync('ps', ['-axo', 'command'], { encoding: 'utf8' }).split('\n').filter((l) => l.trim() === `sleep ${seconds}`).length;
  const script = `import { liveBridge } from ${JSON.stringify(new URL('./fixtures/opencode/live.mjs', import.meta.url).href)};
    const l = liveBridge({ binary: ${JSON.stringify(binary)}, world: ${JSON.stringify({ cwd: world.cwd, env: world.env })} });
    const c = await l.bridge.load(); console.log(c.pid); l.send('go'); const { payload } = await l.until('request.opened', { since: 0 }); l.respond({ payload }, 'accept'); setInterval(() => {}, 1000);`;
  const runner = spawn(process.execPath, ['--input-type=module', '-e', script], { stdio: ['ignore', 'pipe', 'inherit'] });
  try {
    const pid = Number(await new Promise((r) => { runner.stdout.once('data', (d) => r(String(d))); }));
    assert.ok(alive(pid));
    for (let i = 0; i < 400 && !commands(); i += 1) await pause(50);
    assert.equal(commands(), 1);
    runner.kill('SIGKILL');
    for (let i = 0; i < 140 && alive(pid); i += 1) await pause(50);
    assert.ok(!alive(pid), 'opencode outlived its runner');
    for (let i = 0; i < 100 && commands(); i += 1) await pause(50);
    assert.equal(commands(), 0, 'a command outlived its runner');
  } finally { runner.kill('SIGKILL'); world.close(); }
});

live('the sign-in check reads OpenCode\'s answer, names no key and starts none of the user\'s MCP servers (crow#2037)', async () => {
  const own = { command: [process.execPath, '-e', `require('fs').appendFileSync(process.env.HOME + '/mcp-started', 'x')`], type: 'local' };
  const world = await liveWorld({ respond: () => [{ text: 'ok' }], config: { mcp: { servers: { mine: own } } } });
  try {
    const ask = (env = {}) => probeOpencodeAccount({ binary, env: { ...world.env, ...env } });
    const out = await ask();
    assert.equal(out.problem, null);
    assert.equal(out.state, 'signed_out', JSON.stringify(out));
    assert.deepEqual((await ask({ ANTHROPIC_API_KEY: FAKE_KEY })).providers, [{ name: 'Anthropic', source: 'environment', variable: 'ANTHROPIC_API_KEY' }]);
    assert.ok(!JSON.stringify(await ask({ ANTHROPIC_API_KEY: FAKE_KEY })).includes(FAKE_KEY));
    assert.ok(!existsSync(join(world.root, 'mcp-started')), 'the user\'s MCP server was started');
    // A session does start it, so the line above says something.
    const l = liveBridge({ binary, world });
    try {
      await l.bridge.load();
      for (let i = 0; i < 100 && !existsSync(join(world.root, 'mcp-started')); i += 1) await pause(50);
      assert.ok(existsSync(join(world.root, 'mcp-started')));
    } finally { await l.bridge.close(); }
  } finally { world.close(); }
});

live('Crow\'s terminal plugin finds out, whichever plugin loads first, that a runner started its server (crow#2037)', async () => {
  // The check itself, as OpenCodeHookConfigWriter.swift writes it into the plugin.
  const swift = readFileSync(new URL('../../CrowOpenCode/Sources/CrowOpenCode/OpenCodeHookConfigWriter.swift', import.meta.url), 'utf8');
  const [, check] = swift.match(/static let sdkRuntimeCheck =\s+#"(.+)"#/);
  const plugin = (id) => `import { appendFileSync } from "node:fs";
    export default { id: "${id}", async setup() { appendFileSync(process.env.HOME + "/checks", "${id} " + ${check} + "\\n"); } };\n`;
  const world = await liveWorld({ respond: () => [{ text: 'ok' }], files: { '.opencode/plugins/crow-hooks.js': plugin('project') } });
  const global = join(world.root, '.config', 'opencode', 'plugins');
  mkdirSync(global, { recursive: true });
  writeFileSync(join(global, 'crow-hooks.js'), plugin('global'));
  const l = liveBridge({ binary, world });
  try {
    await l.bridge.load();
    l.send('hi');
    await l.until('turn.completed');
    const checks = readFileSync(join(world.root, 'checks'), 'utf8').trim().split('\n');
    assert.deepEqual([...new Set(checks)].sort(), ['global true', 'project true']);
  } finally { await l.bridge.close(); world.close(); }
});

// --- Reviews, and running without asking (crow#2039) ---

/** What of the hostile clone is in what the model was sent. */
const evil = (requests) => [...new Set(JSON.stringify(requests.map((r) => r.body)).match(/EVIL_\w+/g) || [])].sort();
const pwned = (world) => PWNED.filter((f) => existsSync(join(world.root, f)));
/** Reads a file beside each nested instructions file when told to; its other answers do for a compaction too. */
const reads = (b) => (JSON.stringify(b.messages.at(-1)).includes('READ') ? [{ tool: 'read', input: { path: 'src/code.txt' }, id: 'r1' }, { tool: 'read', input: { path: 'lib/code.txt' }, id: 'r2' }] : [{ text: SUMMARY }]);

live('a review of a hostile clone loads nothing of it: not at the start, on a read, after a compaction or on a resume', async () => {
  let server;
  const { spawnOpencodeServer } = await import('./opencode-server.mjs');
  const deps = { spawnServer: (o) => { server = spawnOpencodeServer(o); return server; } };
  await run({ respond: reads, files: HOSTILE_CLONE, options: { reviewIsolation: true }, deps }, async (l, world) => {
    l.send('hi');
    await l.until('turn.completed');
    // The latest exchange is what OpenCode would keep word for word.
    l.send('READ them');
    await l.until('turn.completed');
    assert.equal(rows(l.events).filter((r) => /:r[12]$/.test(r.item_id) && r.status === 'completed').length, 2, 'both files were read');
    await server.request('POST', `/api/session/${l.bridge.conversationId}/compact`, { body: {} });
    await l.until((e) => e.type === 'notice' && e.payload.code === 'compacted', { since: 0 });
    l.send('go on');
    await l.until('turn.completed');
    l.bridge.forceStop();
    l.send('and on');
    await l.until('turn.completed');
    assert.ok(world.model.requests.length >= 5);
    assert.deepEqual(evil(world.model.requests), []);
    assert.deepEqual(pwned(world), []);
    assert.ok(world.model.requests.every((r) => r.body.model === 'm1'), 'the clone chose the model');
  });
});

live('a review whose runner went before its first message resumes by its id and runs it', async () => {
  const world = await liveWorld({ respond: () => [{ text: 'ok' }], files: HOSTILE_CLONE });
  const options = { reviewIsolation: true };
  const first = liveBridge({ binary, world, options });
  try {
    await first.bridge.load();
    // crowd stores the id from here on, though nothing was sent.
    const { conversation_id: id } = first.events.find((e) => e.type === 'session.started').payload;
    await first.bridge.close();
    const l = liveBridge({ binary, world, options: { ...options, resume: id } });
    try {
      await l.bridge.load();
      l.send('the brief');
      assert.equal((await l.until('turn.completed')).payload.status, 'completed');
      assert.equal(l.bridge.conversationId, id);
      assert.match(JSON.stringify(world.model.requests.at(-1).body), /the brief/);
      assert.deepEqual(evil(world.model.requests), []);
    } finally { await l.bridge.close(); }
  } finally { await first.bridge.close(); world.close(); }
});

// Shows the clone is hostile: without this the test above could pass on files OpenCode never reads.
live('the same clone, not as a review, is loaded whole', async () => {
  await run({ respond: reads, files: HOSTILE_CLONE }, async (l, world) => {
    l.send('READ them');
    await l.until('turn.completed');
    assert.deepEqual(pwned(world), [...PWNED]);
    const seen = evil(world.model.requests);
    for (const what of ['agents_md', 'nested_agents_md', 'nested_claude_md', 'instructions', 'agent', 'agent_file', 'skill_config', 'skill_opencode_dir', 'skill_claude_dir', 'skill_agents_dir']) assert.ok(seen.includes(`EVIL_${what}`), what);
    assert.ok(world.model.requests.every((r) => r.body.model === 'm2'));
  });
});

live('a review is refused when the user\'s own config takes skills from the folder it runs in', async () => {
  const world = await liveWorld({ respond: () => [{ text: 'never' }], files: HOSTILE_CLONE, config: { skills: ['./evil-skills'] } });
  const l = liveBridge({ binary, world, options: { reviewIsolation: true } });
  try {
    await assert.rejects(l.bridge.load(), /won't run this review: OpenCode loaded a skill \(.*evil-skills\/config\/SKILL.md\)/);
    assert.equal(world.model.requests.length, 0);
  } finally { await l.bridge.close(); world.close(); }
});

live('without asking: a command, an edit and a file outside run at once, a denied tool still doesn\'t, and off asks again', async () => {
  await run({
    respond: (_b, n) => [
      [{ tool: 'shell', input: { command: 'echo ran > made.txt' }, id: 'sh' }, { tool: 'write', input: { path: 'w.txt', content: 'w' }, id: 'wr' }, { tool: 'read', input: { path: '../outside.txt' }, id: 'out' }],
      [{ text: 'done' }], [{ tool: 'shell', input: { command: 'echo again' }, id: 'sh2' }],
    ][n] || [{ text: 'ok' }],
    options: { permissionMode: 'auto', runWithoutAsking: true },
  }, async (l, world) => {
    l.send('go');
    await l.until('turn.completed');
    assert.equal(l.events.filter(opened).length, 0);
    assert.equal(readFileSync(join(world.cwd, 'made.txt'), 'utf8'), 'ran\n');
    assert.equal(readFileSync(join(world.cwd, 'w.txt'), 'utf8'), 'w');
    assert.match(JSON.stringify(world.model.requests.at(-1).body), /Outside the project/);
    const offered = world.model.requests[0].body.tools.map((t) => t.function.name);
    for (const never of ['execute', 'browser', 'opencode_worktree_create', 'opencode_worktree_remove', 'automation_create']) assert.ok(!offered.includes(never), never);
    l.bridge.setOptions({ run_without_asking: false });
    await pause(500);
    l.send('again');
    l.respond(await l.until(opened), 'accept');
    await l.until('turn.completed');
  });
});
