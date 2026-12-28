// A model provider on loopback for the OpenCode recordings and live tests
// (crow#2036): OpenAI's Chat Completions stream, and Anthropic's Messages one
// at `/messages`, answering from a script. No real model, key or network.

import { createServer } from 'node:http';

/**
 * @param {Function} respond `(body, n, req) => parts | {status, body}`. A part is `{text}`, `{reasoning}`,
 *   `{tool, input, id?}`, `{delay}` (ms) or `{wait}` (a promise). `n` counts from 0, without requests for a session's title.
 */
export async function mockModel(respond) {
  const requests = [];
  let answered = 0;
  const server = createServer(async (req, res) => {
    let raw = '';
    for await (const c of req) raw += c;
    if (req.method === 'GET') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ data: [{ id: 'm1' }, { id: 'claude-test-1' }] }));
      requests.push({ url: req.url, headers: req.headers, body: null });
      return;
    }
    const body = JSON.parse(raw || '{}');
    const system = JSON.stringify([body.system, ...(body.messages || []).filter((m) => m.role === 'system')]);
    const title = system.includes('You name conversations');
    if (!title) requests.push({ url: req.url, headers: req.headers, body });
    const parts = title ? [{ text: 'A title' }] : await respond(body, answered++, req);
    if (!Array.isArray(parts)) {
      res.writeHead(parts.status, { 'content-type': 'application/json' });
      res.end(JSON.stringify(parts.body));
      return;
    }
    res.writeHead(200, { 'content-type': 'text/event-stream' });
    if (/\/messages(\?|$)/.test(req.url)) { await anthropic(res, body, parts, requests.length); return; }
    const send = (o) => { if (!res.destroyed) res.write(`data: ${JSON.stringify({ id: 'c1', object: 'chat.completion.chunk', created: 1, model: body.model, ...o })}\n\n`); };
    const chunk = (delta, finish = null) => send({ choices: [{ index: 0, delta, finish_reason: finish }] });
    let calls = 0;
    for (const p of parts) {
      if (p.delay) await new Promise((r) => { setTimeout(r, p.delay); });
      if (p.wait) await p.wait;
      if (p.reasoning) chunk({ reasoning_content: p.reasoning });
      for (const t of p.text ? [].concat(p.text) : []) chunk({ content: t });
      if (p.tool) {
        chunk({ tool_calls: [{ index: calls, id: p.id || `call_${requests.length}_${calls}`, type: 'function', function: { name: p.tool, arguments: JSON.stringify(p.input) } }] });
        calls += 1;
      }
    }
    chunk({}, calls ? 'tool_calls' : 'stop');
    send({ choices: [], usage: { prompt_tokens: 100, completion_tokens: 20, total_tokens: 120, prompt_tokens_details: { cached_tokens: 30 } } });
    res.end('data: [DONE]\n\n');
  });
  await new Promise((r) => { server.listen(0, '127.0.0.1', r); });
  return { url: `http://127.0.0.1:${server.address().port}/v1`, requests, close() { server.close(); server.closeAllConnections(); } };
}

/** The same parts as Anthropic's Messages stream. */
async function anthropic(res, body, parts, n) {
  const send = (o) => { if (!res.destroyed) res.write(`event: ${o.type}\ndata: ${JSON.stringify(o)}\n\n`); };
  send({ type: 'message_start', message: { id: `msg_${n}`, type: 'message', role: 'assistant', model: body.model, content: [], stop_reason: null, stop_sequence: null, usage: { input_tokens: 70, cache_read_input_tokens: 30, output_tokens: 1 } } });
  let index = 0;
  let calls = 0;
  const block = (content_block, delta) => {
    send({ type: 'content_block_start', index, content_block });
    for (const d of delta) send({ type: 'content_block_delta', index, delta: d });
    send({ type: 'content_block_stop', index });
    index += 1;
  };
  for (const p of parts) {
    if (p.delay) await new Promise((r) => { setTimeout(r, p.delay); });
    if (p.wait) await p.wait;
    if (p.text) block({ type: 'text', text: '' }, [].concat(p.text).map((text) => ({ type: 'text_delta', text })));
    if (p.tool) {
      block({ type: 'tool_use', id: p.id || `toolu_${n}_${calls}`, name: p.tool, input: {} }, [{ type: 'input_json_delta', partial_json: JSON.stringify(p.input) }]);
      calls += 1;
    }
  }
  send({ type: 'message_delta', delta: { stop_reason: calls ? 'tool_use' : 'end_turn', stop_sequence: null }, usage: { output_tokens: 20 } });
  send({ type: 'message_stop' });
  res.end();
}
