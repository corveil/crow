// node --test — components (crow#1638): the `show_component` check, its zod
// schema, the in-process `crow` MCP server, the bridge's query options, and
// the `component` item the translator emits beside a successful call.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createSdkMcpServer, tool } from '@anthropic-ai/claude-agent-sdk';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { InMemoryTransport } from '@modelcontextprotocol/sdk/inMemory.js';
import { z } from 'zod';
import {
  COMPONENT_LIMITS, COMPONENT_MAX_BYTES, COMPONENT_PROMPT, COMPONENT_SERVER, COMPONENT_STATUSES, COMPONENT_TOOL, COMPONENT_TOOL_NAME,
  checkComponent, componentInputSchema, componentServerFactory, showComponentResult, withComponentServer,
} from './components.mjs';
import {
  createRunner, payloads, readContractFixture, schemaErrors, sdk, settle, startTurn,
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

/** A real `crow` server from the SDK's `createSdkMcpServer`, with an MCP client on it. */
async function connectedServer() {
  const server = componentServerFactory({ createSdkMcpServer, tool, z }).createServer();
  const [serverSide, clientSide] = InMemoryTransport.createLinkedPair();
  await server.instance.connect(serverSide);
  const client = new Client({ name: 'components-test', version: '1.0.0' });
  await client.connect(clientSide);
  return { server, client };
}

test('the crow server lists show_component with a closed schema; a valid call shows, an unknown field is a tool error', async () => {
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

test('the options add the crow server beside the session\'s own, pre-approve its tool and append the prompt', () => {
  const server = { type: 'sdk', name: COMPONENT_SERVER, instance: {} };
  const own = { linear: { type: 'stdio', command: 'linear-mcp' } };
  const out = withComponentServer({ cwd: '/w', mcpServers: own, allowedTools: ['Read'] }, server);
  assert.deepEqual(out.mcpServers, { ...own, crow: server });
  assert.deepEqual(out.allowedTools, ['Read', COMPONENT_TOOL_NAME]);
  assert.deepEqual(out.systemPrompt, { type: 'preset', preset: 'claude_code', append: COMPONENT_PROMPT });
  assert.equal(out.cwd, '/w');
  assert.equal('tools' in out, false, 'never narrows the tools Claude has');

  const preset = { type: 'preset', preset: 'claude_code', append: 'Review only.' };
  assert.equal(withComponentServer({ systemPrompt: preset }, server).systemPrompt.append, `Review only.\n\n${COMPONENT_PROMPT}`);
  assert.equal(withComponentServer({ systemPrompt: 'Custom.' }, server).systemPrompt, `Custom.\n\n${COMPONENT_PROMPT}`);
  assert.deepEqual(withComponentServer({ allowedTools: [COMPONENT_TOOL_NAME] }, server).allowedTools, [COMPONENT_TOOL_NAME]);
});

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

test('every query gets its own crow server, and show_component never asks the operator', async () => {
  const components = fakeComponents();
  const runner = createRunner({ components });
  await startTurn(runner);
  const options = runner.fake.state.options;
  assert.equal(options.mcpServers.crow, components.made[0]);
  assert.ok(options.allowedTools.includes(COMPONENT_TOOL_NAME));
  assert.ok(options.systemPrompt.append.includes(COMPONENT_PROMPT));

  const answer = await options.canUseTool(COMPONENT_TOOL_NAME, spec(), {
    signal: new AbortController().signal, toolUseID: 'toolu_c1', requestId: 'r1',
  });
  assert.deepEqual(answer, { behavior: 'allow', updatedInput: spec(), toolUseID: 'toolu_c1' });
  assert.deepEqual(payloads(runner.events, 'request.opened'), []);

  // A query that ends is replaced by a new one, with a new server.
  await runner.fake.push(sdk.result());
  await runner.fake.end();
  await settle();
  runner.bridge.handle({ op: 'message', command_id: '00000000-0000-4000-a000-000000000002', content: 'again' });
  await settle();
  assert.equal(runner.fake.state.calls, 2);
  assert.equal(components.made.length, 2);
  assert.equal(runner.fake.state.options.mcpServers.crow, components.made[1]);
});

test('without components the options are the session\'s, and another MCP tool still asks', async () => {
  const runner = createRunner();
  await startTurn(runner);
  const options = runner.fake.state.options;
  assert.equal(options.mcpServers, undefined);
  assert.equal(options.allowedTools, undefined);
  assert.equal(options.systemPrompt, undefined);
  options.canUseTool(COMPONENT_TOOL_NAME, spec(), { signal: new AbortController().signal, toolUseID: 'toolu_c2' });
  await settle();
  assert.equal(payloads(runner.events, 'request.opened').length, 1, 'not ours to pre-approve without the server');
});

test('a crow server that can\'t be made leaves a warning, and the turn runs without it', async () => {
  const runner = createRunner({ components: fakeComponents({ fail: 'no zod' }) });
  await startTurn(runner);
  assert.equal(runner.fake.state.calls, 1);
  assert.equal(runner.fake.state.options.mcpServers, undefined);
  const notice = payloads(runner.events, 'notice').find((n) => n.code === 'components_unavailable');
  assert.equal(notice.level, 'warning');
  assert.match(notice.text, /no zod/);
});

/** Run one show_component call to its result; return the item.upserted payloads. */
async function showOnce(input, { isError = false, id = 'toolu_show1' } = {}) {
  const runner = createRunner({ components: fakeComponents() });
  await startTurn(runner);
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
