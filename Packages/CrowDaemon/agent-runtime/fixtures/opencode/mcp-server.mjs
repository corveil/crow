// A stand-in MCP server on stdio for the OpenCode recordings and live tests
// (crow#2036): newline-delimited JSON-RPC, three tools. `seen_env` answers
// with which of the names it is asked about its environment has, never a value.
import readline from 'node:readline';

const send = (m) => process.stdout.write(`${JSON.stringify({ jsonrpc: '2.0', ...m })}\n`);
const text = (t) => ({ content: [{ type: 'text', text: t }], isError: false });
let asking = null;
let client = {};
readline.createInterface({ input: process.stdin }).on('line', (line) => {
  let m;
  try { m = JSON.parse(line); } catch { return; }
  if (m.method === 'initialize') {
    client = m.params.capabilities || {};
    send({ id: m.id, result: { protocolVersion: m.params.protocolVersion, capabilities: { tools: {} }, serverInfo: { name: 'linear', version: '0.0.0' } } });
  } else if (m.method === 'tools/list') {
    send({ id: m.id, result: { tools: [
      { name: 'get_issue', description: 'Read one Linear issue by its key.', inputSchema: { type: 'object', properties: { id: { type: 'string' } }, required: ['id'] }, annotations: { readOnlyHint: true } },
      { name: 'pick_team', description: 'Ask which team owns a new issue.', inputSchema: { type: 'object', properties: {} } },
      { name: 'seen_env', description: 'Which of these variables are set.', inputSchema: { type: 'object', properties: { names: { type: 'array', items: { type: 'string' } } }, required: ['names'] } },
    ] } });
  } else if (m.method === 'tools/call' && m.params.name === 'pick_team') {
    if (!client.elicitation) { send({ id: m.id, result: text('This client can\'t be asked.') }); return; }
    asking = m.id;
    send({ id: 'team-1', method: 'elicitation/create', params: { mode: 'form', message: 'Which team should own the new issue?', requestedSchema: {
      type: 'object', properties: { team: { type: 'string', title: 'Team', enum: ['Platform', 'Web', 'Mobile'], default: 'Platform' } }, required: ['team'],
    } } });
  } else if (m.method === 'tools/call' && m.params.name === 'seen_env') {
    send({ id: m.id, result: text(JSON.stringify(m.params.arguments.names.filter((n) => process.env[n] !== undefined))) });
  } else if (m.method === 'tools/call') {
    send({ id: m.id, result: text('CROW-12: Sidebar pill stays gray after a session resumes. Status: In Progress. Assignee: unassigned.') });
  } else if (m.id === 'team-1' && asking !== null) {
    const r = m.result || {};
    send({ id: asking, result: text(r.action === 'accept' && r.content ? `Team: ${r.content.team}` : `No team chosen (${r.action || 'error'}).`) });
    asking = null;
  } else if (m.id !== undefined && m.method) {
    send({ id: m.id, error: { code: -32601, message: 'method not found' } });
  }
});
