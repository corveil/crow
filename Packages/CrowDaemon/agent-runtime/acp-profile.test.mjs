// An ACP agent's profile (crow#2041): its shape, the version floors, the mode
// a session gets, and which start options an agent can't take.

import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { acpMode, acpStartProblem, acpVersionProblem, defineAcpProfile, mcpServersFor } from './acp-profile.mjs';
import { mockProfile } from './fixtures/acp/profiles.mjs';
import { GATEWAY_KEY_ENV } from './codex-bridge.mjs';

const launch = () => ({});
const profile = mockProfile();

test('a profile\'s mistakes are named', () => {
  const good = { id: 'x', name: 'X', capabilities: {}, launch };
  for (const [more, says] of [
    [{ id: 'Grok Build' }, /id must be/], [{ name: '' }, /name is missing/], [{ capabilities: null }, /capabilities/], [{ launch: 'grok' }, /launch/],
    [{ steer: true }, /steer must be a function/], [{ turnEnd: true }, /turnEnd must be a function/], [{ promptsJoin: 'yes' }, /promptsJoin must be true or false/], [{ oneProcess: 1 }, /oneProcess must be/], [{ versionFloors: ['1.0'] }, /1.0 is not a version/], [{ modes: { plan: 'p' } }, /needs a default/],
  ]) assert.throws(() => defineAcpProfile({ ...good, ...more }), says);
  assert.throws(() => defineAcpProfile(null), /id must be/);
});

test('steering is a capability only with a way to steer', () => {
  assert.equal(profile.capabilities.turns.supports_active_steering, false);
  assert.equal(mockProfile({ steer: () => null }).capabilities.turns.supports_active_steering, true);
  assert.equal(mockProfile({ promptsJoin: true }).capabilities.turns.supports_active_steering, true);
});

test('each major has its floor, a newer one passes, and one nobody can read is let through', () => {
  for (const v of ['1.2.0', '1.9.0', '2.0.5', '3.0.0', null, 'nightly']) assert.equal(acpVersionProblem(profile, v), null, String(v));
  assert.match(acpVersionProblem(profile, '1.1.9'), /^Mock 1\.1\.9 is older than 1\.2\.0/);
  assert.match(acpVersionProblem(profile, '2.0.4'), /older than 2\.0\.5/);
  assert.match(acpVersionProblem(profile, '0.9.0'), /older than 1\.2\.0/);
  assert.equal(acpVersionProblem(mockProfile({ versionFloors: [] }), '0.0.1'), null);
});

test('a mode the agent hasn\'t runs as default, and plan is refused', () => {
  assert.equal(acpMode(profile, undefined), 'default');
  assert.equal(acpMode(profile, 'plan'), 'plan');
  assert.equal(acpMode(profile, 'dontAsk'), 'default');
  assert.equal(acpMode(profile, 'auto'), 'default', 'auto needs the operator\'s choice');
  assert.equal(acpMode(profile, 'auto', true), 'auto');
  const bare = mockProfile({ modes: null });
  assert.equal(acpMode(bare, 'acceptEdits'), 'default');
  assert.equal(acpMode(bare, 'plan'), null);
  assert.equal(acpStartProblem(bare, { permission_mode: 'plan' }), 'Mock has no plan mode');
});

test('start options the agent can\'t take are refused, by name', () => {
  const ok = { resume: 's1', model: 'big', effort: 'high', permission_mode: 'plan', exclude_env: ['A_KEY'], writable_roots: ['/x'], skills_plugin: '/p', mcp_servers: { crow: { command: 'crow' }, web: { url: 'https://x' } } };
  assert.equal(acpStartProblem(profile, ok, {}), null);
  assert.equal(acpStartProblem(profile, {}, {}), null);
  for (const [o, says] of [
    [{ resume: 'a b' }, /resume/], [{ model: '' }, /model id/], [{ effort: 3 }, /level/], [{ gateway: { base_url: 'https://g' } }, /can't route Mock through a gateway/],
    [{ exclude_env: ['A-B'] }, /variable names/], [{ mcp_servers: [] }, /map a name/], [{ mcp_servers: { 'a b': { command: 'x' } } }, /isn't a server name/],
    [{ mcp_servers: { a: {} } }, /needs a command or a url/], [{ mcp_servers: { a: { url: 'https://x', bearer_token_env_var: 'K' } } }, /a\.bearer_token_env_var isn't something/],
    [{ writable_roots: ['/'] }, /absolute folders/], [{ writable_roots: ['x'] }, /absolute folders/], [{ review_isolation: 'yes' }, /true or false/],
    [{ review_isolation: true }, /doesn't run reviews on Mock/], [{ skills_plugin: 'p' }, /absolute folder/], [{ chrome: true }, /chrome is Claude Code's/],
  ]) assert.match(acpStartProblem(profile, o, {}) || '', says, JSON.stringify(o));
  assert.match(acpStartProblem(mockProfile({ reviews: true }), { review_isolation: true, run_without_asking: true }, {}), /never runs without asking/);
});

test('a gateway needs a profile that routes, an address, and the key in the runner\'s environment', () => {
  const routed = mockProfile({ gateway: true });
  const env = { [GATEWAY_KEY_ENV]: 'sk-citadel-TESTTESTTEST' };
  assert.equal(acpStartProblem(routed, { gateway: { base_url: 'https://g/v1' } }, env), null);
  assert.match(acpStartProblem(routed, { gateway: { base_url: 'https://u@g' } }, env), /http\(s\) URL/);
  assert.match(acpStartProblem(routed, { gateway: { base_url: 'https://g' } }, {}), /key isn't in the runner's environment/);
});

test('MCP servers in ACP\'s words; an HTTP one needs an agent that takes them', () => {
  const servers = { crow: { command: 'crow', args: ['mcp'], env: { A: 1 } }, bare: { command: 'x' }, web: { url: 'https://x', http_headers: { H: 'v' } }, off: { command: 'y', enabled: false } };
  assert.deepEqual(mcpServersFor(profile, servers, { http: true }), [
    { name: 'crow', command: 'crow', args: ['mcp'], env: [{ name: 'A', value: '1' }] }, { name: 'bare', command: 'x', args: [], env: [] },
    { type: 'http', name: 'web', url: 'https://x', headers: [{ name: 'H', value: 'v' }] },
  ]);
  assert.deepEqual(mcpServersFor(profile, null, {}), []);
  assert.throws(() => mcpServersFor(profile, servers, {}), /Mock can't connect to the MCP server web/);
});

test('the shared files name no agent', () => {
  for (const file of ['acp-client', 'acp-events', 'acp-requests', 'acp-bridge', 'acp-history']) {
    const source = readFileSync(new URL(`./${file}.mjs`, import.meta.url), 'utf8');
    assert.doesNotMatch(source, /grok|x\.ai|gemini|antigravity|\bagy\b|cursor|goose/i, file);
  }
});
