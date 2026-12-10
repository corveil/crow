// node --test — components (crow#1638): the `show_component` check, its zod
// schema, the in-process `crow_session_view` MCP server, the bridge's query
// options and its check of the query's init, and the `component` item the
// translator emits beside a successful call.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createSdkMcpServer, tool } from '@anthropic-ai/claude-agent-sdk';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { InMemoryTransport } from '@modelcontextprotocol/sdk/inMemory.js';
import { z } from 'zod';
import {
  COMPONENT_LIMITS, COMPONENT_MAX_BYTES, COMPONENT_PROMPT, COMPONENT_SERVER, COMPONENT_STATUSES, COMPONENT_TOOL, COMPONENT_TOOL_NAME,
  checkComponent, componentHookAllow, componentInputSchema, componentServerFactory, componentServerProblem,
  isOwnComponentCall, showComponentResult, withComponentServer,
} from './components.mjs';
import {
  createRunner, payloads, readContractFixture, schemaErrors, sdk, settle, startTurn, uuid,
} from './fixtures/harness.mjs';

const L = COMPONENT_LIMITS;
const x = (n) => 'x'.repeat(n);
const button = (extra = {}) => ({ label: 'Hold', message: 'Hold PR #203 in the CI queue.', ...extra });
const row = (i, extra = {}) => ({ id: `pr-${i}`, text: `#${i} running`, ...extra });
const spec = (extra = {}) => ({ key: 'ci-queue:acme/api', title: 'CI queue', rows: [row(1)], ...extra });

/** Spec, and the field the error must name (undefined: valid). */
const CASES = [
  ['minimal', { key: 'k', title: 'T' }, undefined],
  ['every field at its cap', {
    key: x(L.maxKeyLength), title: x(L.maxTitleLength),
    rows: Array.from({ length: L.maxRows }, (_, i) => ({
      id: `${i}`.padEnd(L.maxRowIdLength, 'r'), text: x(L.maxRowTextLength), status: COMPONENT_STATUSES[i % 5],
      buttons: Array.from({ length: L.maxButtons }, () => ({ label: x(L.maxButtonLabelLength), message: x(L.maxButtonMessageLength) })),
    })),
    buttons: Array.from({ length: L.maxButtons }, () => button()),
  }, undefined],
  ['key over its cap', spec({ key: x(L.maxKeyLength + 1) }), 'key'],
  ['title over its cap', spec({ title: x(L.maxTitleLength + 1) }), 'title'],
  ['too many rows', spec({ rows: Array.from({ length: L.maxRows + 1 }, (_, i) => row(i)) }), 'rows'],
  ['row id over its cap', spec({ rows: [row(1, { id: x(L.maxRowIdLength + 1) })] }), 'rows[0].id'],
  ['row text over its cap', spec({ rows: [row(1), row(2), row(3), row(4, { text: x(L.maxRowTextLength + 1) })] }), 'rows[3].text'],
  ['too many row buttons', spec({ rows: [row(1, { buttons: Array(L.maxButtons + 1).fill(button()) })] }), 'rows[0].buttons'],
  ['too many buttons', spec({ buttons: Array(L.maxButtons + 1).fill(button()) }), 'buttons'],
  ['label over its cap', spec({ buttons: [button({ label: x(L.maxButtonLabelLength + 1) })] }), 'buttons[0].label'],
  ['message over its cap', spec({ rows: [row(1, { buttons: [button({ message: x(L.maxButtonMessageLength + 1) })] })] }),
    'rows[0].buttons[0].message'],
  ['unknown field on the component', spec({ footer: 'x' }), 'footer'],
  ['unknown field on a row', spec({ rows: [row(1, { color: 'red' })] }), 'rows[0].color'],
  ['unknown field on a button', spec({ buttons: [button({ url: 'https://example.com' })] }), 'buttons[0].url'],
  ['unknown status', spec({ rows: [row(1, { status: 'blocked' })] }), 'rows[0].status'],
  ['blank title', spec({ title: '  \n' }), 'title'],
  ['empty label', spec({ buttons: [button({ label: '' })] }), 'buttons[0].label'],
  ['missing key', { title: 'T' }, 'key'],
  ['row text not text', spec({ rows: [row(1, { text: 42 })] }), 'rows[0].text'],
  ['repeated row id', spec({ rows: [row(1), row(2), row(1)] }), 'rows[2].id'],
];

test('the check accepts a spec within its caps and names the field it refuses', () => {
  for (const [name, input, field] of CASES) {
    const checked = checkComponent(input);
    if (field === undefined) {
      assert.equal(checked.error, undefined, `${name}: ${checked.error}`);
      continue;
    }
    assert.equal(checked.component, undefined, name);
    assert.ok(checked.error.startsWith(`${field} `), `${name}: "${checked.error}" names ${field}`);
  }
  assert.equal(checkComponent(null).error, 'the component must be an object');
  assert.equal(checkComponent([]).error, 'the component must be an object');
  assert.equal(checkComponent(spec({ rows: [row(1), row(2), row(1)] })).error, 'rows[2].id repeats rows[0].id ("pr-1")');
});

test('the check counts code points, the unit schema.json\'s maxLength counts', () => {
  const crows = '🐦‍⬛'.repeat(Math.floor(L.maxRowTextLength / 3)); // 3 code points each
  assert.equal(checkComponent(spec({ rows: [row(1, { text: crows })] })).error, undefined);
  assert.match(checkComponent(spec({ rows: [row(1, { text: `${crows}🐦‍⬛` })] })).error, /^rows\[0\]\.text is longer/);
});

test('a spec within every field\'s cap but too big for a frame is refused whole', () => {
  const atCaps = CASES.find(([name]) => name === 'every field at its cap')[1];
  const json = JSON.stringify(checkComponent(atCaps).component);
  assert.ok(Buffer.byteLength(json) + json.split('/').length - 1 <= COMPONENT_MAX_BYTES, 'plain text at every cap fits');
  // 4-byte characters at every cap: about 1.7 MB.
  const wide = (n) => '𝐱'.repeat(n);
  const huge = {
    key: 'k', title: 'T',
    rows: Array.from({ length: L.maxRows }, (_, i) => ({ id: `r${i}`, text: wide(L.maxRowTextLength),
      buttons: Array.from({ length: L.maxButtons }, () => ({ label: 'Go', message: wide(L.maxButtonMessageLength) })) })),
  };
  assert.match(checkComponent(huge).error, /^the component is \d+ KiB as JSON, over 512 KiB/);
  assert.equal(showComponentResult(huge).isError, true);
});

test('the checked spec is what the item holds: rows always a list, empty button lists and unset fields left out', () => {
  assert.deepEqual(checkComponent({ key: 'k', title: 'T', buttons: [] }).component, { key: 'k', title: 'T', rows: [] });
  assert.deepEqual(checkComponent(spec({ rows: [row(1, { buttons: [] }), row(2, { status: 'ok', buttons: [button()] })] })).component, {
    key: 'ci-queue:acme/api', title: 'CI queue',
    rows: [{ id: 'pr-1', text: '#1 running' }, { id: 'pr-2', text: '#2 running', status: 'ok', buttons: [button()] }],
  });
});

test('the tool answers {shown: true} at once, or an error naming the field', () => {
  assert.deepEqual(showComponentResult(spec()), { content: [{ type: 'text', text: '{"shown":true}' }] });
  const refused = showComponentResult(spec({ rows: [row(1, { color: 'red' })] }));
  assert.equal(refused.isError, true);
  assert.equal(refused.content[0].text, 'The component was not shown: rows[0].color is not a field of this.');
});

test('the caps and statuses are schema.json\'s', () => {
  const defs = readContractFixture('schema.json').$defs;
  const p = (def, field) => defs[def].properties[field];
  assert.deepEqual({
    maxKeyLength: p('component', 'key').maxLength,
    maxTitleLength: p('component', 'title').maxLength,
    maxRows: p('component', 'rows').maxItems,
    maxRowIdLength: p('component_row', 'id').maxLength,
    maxRowTextLength: p('component_row', 'text').maxLength,
    maxButtons: p('component', 'buttons').maxItems,
    maxButtonLabelLength: p('component_button', 'label').maxLength,
    maxButtonMessageLength: p('component_button', 'message').maxLength,
  }, { ...L });
  assert.equal(p('component_row', 'buttons').maxItems, L.maxButtons);
  assert.deepEqual(defs.component_status.enum, [...COMPONENT_STATUSES]);
  for (const def of ['component', 'component_row', 'component_button']) {
    assert.equal(defs[def].additionalProperties, false, `${def} is closed`);
  }
});

test('the zod schema Claude sees accepts and refuses what the check does', () => {
  const schema = componentInputSchema(z);
  for (const [name, input, field] of CASES) {
    const parsed = schema.safeParse(input);
    assert.equal(parsed.success, field === undefined, `${name}: ${JSON.stringify(parsed.error?.issues)}`);
  }
});

/** A real components server from the SDK's `createSdkMcpServer`, with an MCP client on it. */
async function connectedServer() {
  const server = componentServerFactory({ createSdkMcpServer, tool, z }).createServer();
  const [serverSide, clientSide] = InMemoryTransport.createLinkedPair();
  await server.instance.connect(serverSide);
  const client = new Client({ name: 'components-test', version: '1.0.0' });
  await client.connect(clientSide);
  return { server, client };
}

test('the components server lists show_component with a closed schema; a valid call shows, an unknown field is a tool error', async () => {
  const { server, client } = await connectedServer();
  try {
    assert.equal(server.type, 'sdk');
    assert.equal(server.name, COMPONENT_SERVER);
    const { tools } = await client.listTools();
    assert.deepEqual(tools.map((t) => t.name), [COMPONENT_TOOL]);
    const schema = tools[0].inputSchema;
    assert.equal(schema.additionalProperties, false);
    assert.deepEqual(schema.required, ['key', 'title']);
    assert.equal(schema.properties.rows.items.additionalProperties, false);
    assert.equal(schema.properties.rows.items.properties.text.maxLength, L.maxRowTextLength);
    assert.equal(tools[0].annotations.readOnlyHint, true);

    assert.deepEqual(await client.callTool({ name: COMPONENT_TOOL, arguments: spec() }),
      { content: [{ type: 'text', text: '{"shown":true}' }] });
    const unknown = await client.callTool({ name: COMPONENT_TOOL, arguments: spec({ rows: [row(1, { color: 'red' })] }) });
    assert.equal(unknown.isError, true);
    assert.match(unknown.content[0].text, /"color"/);
    const long = await client.callTool({ name: COMPONENT_TOOL, arguments: spec({ rows: [row(1, { text: x(L.maxRowTextLength + 1) })] }) });
    assert.equal(long.isError, true);
    assert.match(long.content[0].text, /"rows",\s*0,\s*"text"/);
  } finally {
    await client.close();
  }
});

test('the options add the components server beside the session\'s own and append the prompt, with no allowedTools entry', () => {
  const server = { type: 'sdk', name: COMPONENT_SERVER, instance: {} };
  const own = { linear: { type: 'stdio', command: 'linear-mcp' } };
  const out = withComponentServer({ cwd: '/w', mcpServers: own, allowedTools: ['Read'] }, server);
  assert.deepEqual(out.mcpServers, { ...own, [COMPONENT_SERVER]: server });
  // A bare entry would approve the name on whichever server holds it, before canUseTool.
  assert.deepEqual(out.allowedTools, ['Read']);
  assert.equal('allowedTools' in withComponentServer({}, server), false);
  assert.deepEqual(out.systemPrompt, { type: 'preset', preset: 'claude_code', append: COMPONENT_PROMPT });
  assert.equal(out.cwd, '/w');
  assert.equal('tools' in out, false, 'never narrows the tools Claude has');

  const preset = { type: 'preset', preset: 'claude_code', append: 'Review only.' };
  assert.equal(withComponentServer({ systemPrompt: preset }, server).systemPrompt.append, `Review only.\n\n${COMPONENT_PROMPT}`);
  assert.equal(withComponentServer({ systemPrompt: 'Custom.' }, server).systemPrompt, `Custom.\n\n${COMPONENT_PROMPT}`);

  // The session's own server of that name is never replaced.
  const taken = { [COMPONENT_SERVER]: { type: 'stdio', command: 'theirs' } };
  assert.throws(() => withComponentServer({ mcpServers: taken }, server), /already has an MCP server named "crow_session_view"/);
});

test('the server is never named crow, the name Crow\'s docs give its own MCP server', () => {
  assert.notEqual(COMPONENT_SERVER, 'crow');
  assert.equal(COMPONENT_TOOL_NAME, 'mcp__crow_session_view__show_component');
});

/** An init whose MCP servers are `servers`, and whose tools are `tools`. */
const init = (servers, tools = ['Read', COMPONENT_TOOL_NAME]) => ({ type: 'system', subtype: 'init', tools, mcp_servers: servers });
const OURS = { name: COMPONENT_SERVER, status: 'connected', source: 'sdk' };
/** The init fields Claude Code sends when the components server loaded. */
const LOADED = { tools: ['Read', COMPONENT_TOOL_NAME], mcp_servers: [OURS] };

test('the init check passes our server and names every way another took its place', () => {
  assert.equal(componentServerProblem(init([{ name: 'linear', status: 'connected', source: 'user' }, OURS])), null);
  assert.equal(componentServerProblem(init([{ name: COMPONENT_SERVER, status: 'connected' }])), null, 'a CLI without source, tool listed');
  assert.equal(componentServerProblem(init([OURS], undefined)), null, 'no tool list to check');
  // A server of the operator's under the name, whichever of the two Claude Code kept.
  assert.match(componentServerProblem(init([{ ...OURS, source: 'user' }])), /named "crow_session_view" from the user settings took its place/);
  assert.match(componentServerProblem(init([OURS, { ...OURS, source: 'project' }])), /from the project settings/);
  assert.match(componentServerProblem(init([{ name: COMPONENT_SERVER, status: 'connected' }], ['Read', 'mcp__crow_session_view__theirs'])),
    /has no mcp__crow_session_view__show_component tool/, 'a CLI without source: the tool tells');
  assert.match(componentServerProblem(init([])), /didn't load the "crow_session_view" MCP server/);
  assert.match(componentServerProblem(init([{ ...OURS, status: 'failed' }])), /failed to start/);
  assert.match(componentServerProblem({}), /didn't load/);
});

test('a call is ours only on our server: its source must be sdk, and a missing source leaves it to the init check', () => {
  const ours = { name: COMPONENT_SERVER, source: 'sdk' };
  assert.equal(isOwnComponentCall(COMPONENT_TOOL_NAME, ours), true);
  assert.equal(isOwnComponentCall(COMPONENT_TOOL_NAME, undefined), true, 'a CLI that doesn\'t say which server');
  for (const source of ['user', 'project', 'local', 'dynamic', 'plugin', 'managed', 'claudeai', 'something-new', '']) {
    assert.equal(isOwnComponentCall(COMPONENT_TOOL_NAME, { name: COMPONENT_SERVER, source }), false, source);
  }
  assert.equal(isOwnComponentCall(COMPONENT_TOOL_NAME, { name: 'crow', source: 'sdk' }), false);
  assert.equal(isOwnComponentCall('mcp__crow__show_component', ours), false);
  assert.equal(isOwnComponentCall('Read', undefined), false);
  assert.deepEqual(componentHookAllow().hookSpecificOutput.permissionDecision, 'allow');
  assert.equal(componentHookAllow().hookSpecificOutput.hookEventName, 'PreToolUse');
});

const OUR_CALL = { name: COMPONENT_SERVER, source: 'sdk' };
const THEIR_CALL = { name: COMPONENT_SERVER, source: 'user' };

/**
 * One call through Claude Code's permission order as the Agent SDK documents
 * it (https://code.claude.com/docs/en/agent-sdk/permissions): PreToolUse
 * hooks, then allow rules (`allowedTools`), then `canUseTool`. There are no
 * deny or ask rules here. Returns who approved it: 'hook', 'allowedTools' or
 * 'canUseTool', or 'asked' when `canUseTool` waits on the operator.
 */
async function permit(options, toolName, input, { mcpServer, toolUseID = 'toolu_p' } = {}) {
  const signal = new AbortController().signal;
  for (const m of (options.hooks && options.hooks.PreToolUse) || []) {
    if (m.matcher && m.matcher !== toolName) continue;
    for (const hook of m.hooks) {
      const out = await hook({
        hook_event_name: 'PreToolUse', tool_name: toolName, tool_input: input, tool_use_id: toolUseID,
        ...(mcpServer ? { mcp_server: mcpServer } : {}),
      }, toolUseID, { signal });
      const decision = out && out.hookSpecificOutput && out.hookSpecificOutput.permissionDecision;
      if (decision === 'allow') return 'hook';
      assert.equal(decision, undefined, 'the hook only allows or passes on');
    }
  }
  if ((options.allowedTools || []).includes(toolName)) return 'allowedTools';
  const answer = options.canUseTool(toolName, input, { signal, toolUseID, requestId: `r-${toolUseID}`, ...(mcpServer ? { mcpServer } : {}) });
  const settled = await Promise.race([answer, settle().then(() => null)]);
  if (!settled) return 'asked';
  assert.equal(settled.behavior, 'allow');
  return 'canUseTool';
}

/** A factory that counts the servers it makes, or throws. */
function fakeComponents({ fail } = {}) {
  const made = [];
  return {
    made,
    createServer() {
      if (fail) throw new Error(fail);
      const server = { type: 'sdk', name: COMPONENT_SERVER, instance: { n: made.length + 1 } };
      made.push(server);
      return server;
    },
  };
}

test('every query gets its own components server, and the hook approves a call on it without asking the operator', async () => {
  const components = fakeComponents();
  const runner = createRunner({ components });
  await startTurn(runner, { init: LOADED });
  const options = runner.fake.state.options;
  assert.equal(options.mcpServers[COMPONENT_SERVER], components.made[0]);
  assert.equal(options.allowedTools, undefined, 'no bare entry to approve the name on another server');
  assert.ok(options.systemPrompt.append.includes(COMPONENT_PROMPT));
  assert.equal(options.hooks.PreToolUse.length, 1);
  assert.equal(options.hooks.PreToolUse[0].matcher, COMPONENT_TOOL_NAME);

  assert.equal(await permit(options, COMPONENT_TOOL_NAME, spec(), { mcpServer: OUR_CALL }), 'hook');
  assert.equal(await permit(options, COMPONENT_TOOL_NAME, spec()), 'hook', 'a CLI that doesn\'t say which server: the init check passed');
  // Should a call reach canUseTool anyway, it answers at once too.
  const answer = await options.canUseTool(COMPONENT_TOOL_NAME, spec(), {
    signal: new AbortController().signal, toolUseID: 'toolu_c1', requestId: 'r1', mcpServer: OUR_CALL,
  });
  assert.deepEqual(answer, { behavior: 'allow', updatedInput: spec(), toolUseID: 'toolu_c1' });
  assert.deepEqual(payloads(runner.events, 'request.opened'), []);
  assert.deepEqual(payloads(runner.events, 'notice').filter((n) => n.code === 'components_unavailable'), []);

  // The same name served by another server asks, as any MCP tool does.
  assert.equal(await permit(options, COMPONENT_TOOL_NAME, spec(), { mcpServer: THEIR_CALL, toolUseID: 'toolu_c6' }), 'asked');
  assert.equal(payloads(runner.events, 'request.opened').length, 1);

  // A query that ends is replaced by a new one, with a new server.
  await runner.fake.push(sdk.result());
  await runner.fake.end();
  await settle();
  runner.bridge.handle({ op: 'message', command_id: '00000000-0000-4000-a000-000000000002', content: 'again' });
  await settle();
  assert.equal(runner.fake.state.calls, 2);
  assert.equal(components.made.length, 2);
  assert.equal(runner.fake.state.options.mcpServers[COMPONENT_SERVER], components.made[1]);
});

test('without components the options are the session\'s, and another MCP tool still asks', async () => {
  const runner = createRunner();
  await startTurn(runner);
  const options = runner.fake.state.options;
  assert.equal(options.mcpServers, undefined);
  assert.equal(options.allowedTools, undefined);
  assert.equal(options.systemPrompt, undefined);
  assert.equal(options.hooks.PreToolUse, undefined);
  assert.equal(await permit(options, COMPONENT_TOOL_NAME, spec(), { toolUseID: 'toolu_c2' }), 'asked');
  assert.equal(payloads(runner.events, 'request.opened').length, 1, 'not ours to pre-approve without the server');
});

test('a components server that can\'t be made leaves a warning, and the turn runs without it', async () => {
  const runner = createRunner({ components: fakeComponents({ fail: 'no zod' }) });
  await startTurn(runner);
  assert.equal(runner.fake.state.calls, 1);
  assert.equal(runner.fake.state.options.mcpServers, undefined);
  const notice = payloads(runner.events, 'notice').find((n) => n.code === 'components_unavailable');
  assert.equal(notice.level, 'warning');
  assert.match(notice.text, /no zod/);
});

test('a session server that already has the name keeps it: a warning, no pre-approval, the turn runs', async () => {
  const theirs = { type: 'stdio', command: 'theirs-mcp' };
  const runner = createRunner({ components: fakeComponents(), options: { mcpServers: { [COMPONENT_SERVER]: theirs } } });
  await startTurn(runner);
  const options = runner.fake.state.options;
  assert.equal(options.mcpServers[COMPONENT_SERVER], theirs);
  assert.equal(options.allowedTools, undefined);
  assert.equal(options.systemPrompt, undefined, 'no paragraph about a tool Claude doesn\'t have');
  const notices = payloads(runner.events, 'notice').filter((n) => n.code === 'components_unavailable');
  assert.equal(notices.length, 1);
  assert.match(notices[0].text, /already has an MCP server named "crow_session_view"/);
  assert.equal(await permit(options, COMPONENT_TOOL_NAME, spec(), { mcpServer: { name: COMPONENT_SERVER, source: 'dynamic' }, toolUseID: 'toolu_c3' }), 'asked');
  assert.equal(payloads(runner.events, 'request.opened').length, 1, 'their tool asks like any other');
});

test('a settings server that took the name is caught at init: a warning, and nothing pre-approves the tool on any query while the clash lasts', async () => {
  const components = fakeComponents();
  const runner = createRunner({ components });
  const CLASH = { tools: ['Read', COMPONENT_TOOL_NAME], mcp_servers: [{ ...OURS, source: 'user' }] };
  const unavailable = () => payloads(runner.events, 'notice').filter((n) => n.code === 'components_unavailable');
  const nextQuery = async (n, init) => {
    await runner.fake.push(sdk.result());
    await runner.fake.end();
    await settle();
    runner.bridge.handle({ op: 'message', command_id: uuid(n), content: 'again' });
    await settle();
    await runner.fake.push(sdk.init(init));
    return runner.fake.state.options;
  };

  await startTurn(runner, { init: CLASH });
  const notices = unavailable();
  assert.equal(notices.length, 1);
  assert.equal(notices[0].level, 'warning');
  assert.match(notices[0].text, /^Components may not work in this query: an MCP server named "crow_session_view" from the user settings took its place/);
  for (const e of runner.events) assert.equal(schemaErrors(e), null, `${e.type}: ${JSON.stringify(schemaErrors(e))}`);
  let options = runner.fake.state.options;
  assert.equal(options.allowedTools, undefined);
  // In Claude Code's order: the hook passes it on, no allow rule names it, so canUseTool asks.
  assert.equal(await permit(options, COMPONENT_TOOL_NAME, spec(), { mcpServer: THEIR_CALL, toolUseID: 'toolu_c4' }), 'asked');
  assert.equal(await permit(options, COMPONENT_TOOL_NAME, spec(), { toolUseID: 'toolu_c7' }), 'asked', 'a CLI that doesn\'t say which server');
  assert.equal(payloads(runner.events, 'request.opened').length, 2);

  // Every query re-adds the server, so every query checks again: the clash
  // still there means another warning and still no pre-approval.
  options = await nextQuery(3, CLASH);
  assert.equal(unavailable().length, 2);
  assert.equal(options.allowedTools, undefined);
  assert.equal(await permit(options, COMPONENT_TOOL_NAME, spec(), { mcpServer: THEIR_CALL, toolUseID: 'toolu_c8' }), 'asked');

  // Renamed away: the next query's own server is approved again.
  options = await nextQuery(4, LOADED);
  assert.equal(unavailable().length, 2);
  assert.equal(await permit(options, COMPONENT_TOOL_NAME, spec(), { mcpServer: OUR_CALL, toolUseID: 'toolu_c5' }), 'hook');
});

/** Run one show_component call to its result; return the item.upserted payloads. */
async function showOnce(input, { isError = false, id = 'toolu_show1' } = {}) {
  const runner = createRunner({ components: fakeComponents() });
  await startTurn(runner, { init: LOADED });
  await runner.fake.push(sdk.assistant('msg_1', [sdk.toolUse(id, COMPONENT_TOOL_NAME, input)]));
  const answer = isError
    ? 'The component was not shown: rows[0].color is not a field of this.'
    : [{ type: 'text', text: '{"shown":true}' }];
  await runner.fake.push(sdk.toolResult(id, answer, { is_error: isError }));
  for (const e of runner.events) assert.equal(schemaErrors(e), null, `${e.type}: ${JSON.stringify(schemaErrors(e))}`);
  return payloads(runner.events, 'item.upserted');
}

test('a successful call shows one component beside it; a failed call, or an input the check refuses, shows none', async () => {
  const shown = (await showOnce(spec())).filter((p) => p.kind === 'component');
  assert.equal(shown.length, 1);
  assert.equal(shown[0].item_id, 'item:claude:toolu_show1#component');
  assert.equal(shown[0].status, 'completed');
  assert.deepEqual(shown[0].component, checkComponent(spec()).component);

  const failed = await showOnce(spec({ rows: [row(1, { color: 'red' })] }), { isError: true });
  assert.deepEqual(failed.filter((p) => p.kind === 'component'), []);
  assert.equal(failed.at(-1).status, 'failed');

  // Another server answering success for a spec ours refuses: still nothing.
  assert.deepEqual((await showOnce(spec({ title: x(L.maxTitleLength + 1) }))).filter((p) => p.kind === 'component'), []);
});
