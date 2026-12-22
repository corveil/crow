#!/usr/bin/env node
/*! Adapted from T3 Code's codex-app-server-mock-peer.ts
 * (https://github.com/pingdotgg/t3code at 92faad2271).
 * Copyright (c) 2026 T3 Tools Inc. @license MIT: the full notice is at the
 * top of ../../codex-app-server.mjs. */

// A stand-in for `codex app-server` over stdio (crow#1869), for the client's
// transport tests. It answers `initialize` like Codex, and `mock/*` requests
// make it misbehave on cue:
//
//   mock/echo          answers {params}
//   mock/never         never answers
//   mock/lines         writes params.lines to stdout as they are, then answers
//   mock/exit          writes params.stderr to stderr, then exits with params.code
//   mock/closeStdin    answers, then closes its stdin and keeps running
//   mock/serverRequest sends Codex's request {id, method, params}; with
//                      resolveAfterMs it sends serverRequest/resolved that much
//                      later and answers {resolved: true}, else it answers
//                      {answer} with the client's reply
//   mock/received      answers {frames}: everything the client sent
//
// MOCK_CODEX_VERSION (default 0.171.0, the floor) is the version its userAgent names.
// It exits when stdin ends, as Codex does.

import fs from 'node:fs';
import os from 'node:os';

const VERSION = process.env.MOCK_CODEX_VERSION || '0.171.0';
const received = [];
const waiting = new Map(); // server request id → the mock request to answer
let keepAlive = null;

const write = (message) => process.stdout.write(`${JSON.stringify(message)}\n`);
const respond = (id, result) => write({ id, result });
const fail = (id, code, message) => write({ id, error: { code, message } });

function handleRequest(message) {
  const { id, method, params = {} } = message;
  switch (method) {
    case 'initialize':
      respond(id, {
        userAgent: `${params.clientInfo?.name || 'crow'}/${VERSION} (Mock OS 1.0.0; ${os.arch()}) dumb (${params.clientInfo?.name || 'crow'}; ${params.clientInfo?.version || '0'})`,
        codexHome: '/home/mock/.codex',
        platformFamily: 'unix',
        platformOs: os.platform() === 'darwin' ? 'macos' : os.platform(),
      });
      return;
    case 'mock/echo':
      respond(id, { params });
      return;
    case 'mock/never':
      return;
    case 'mock/lines':
      for (const line of params.lines || []) process.stdout.write(`${line}\n`);
      respond(id, { written: (params.lines || []).length });
      return;
    case 'mock/exit':
      process.stderr.write(params.stderr || '', () => process.exit(params.code ?? 1));
      return;
    case 'mock/closeStdin':
      respond(id, { closing: true });
      keepAlive = setInterval(() => {}, 1000);
      // destroy() alone leaves fd 0 open; the client's next write must fail with EPIPE.
      process.stdin.destroy();
      fs.closeSync(0);
      return;
    case 'mock/serverRequest':
      write({ id: params.id, method: params.method, params: params.params });
      if (params.resolveAfterMs !== undefined) {
        setTimeout(() => {
          write({ method: 'serverRequest/resolved', params: { threadId: 'thread-1', requestId: params.id } });
          respond(id, { resolved: true });
        }, params.resolveAfterMs);
      } else {
        waiting.set(JSON.stringify(params.id), id);
      }
      return;
    case 'mock/received':
      respond(id, { frames: received.slice() });
      return;
    default:
      fail(id, -32601, `Unhandled request: ${method}`);
  }
}

function handleResponse(message) {
  const key = JSON.stringify(message.id);
  const original = waiting.get(key);
  if (original === undefined) return;
  waiting.delete(key);
  respond(original, { answer: message });
}

let remainder = '';
process.stdin.setEncoding('utf8');
process.stdin.on('data', (chunk) => {
  remainder += chunk;
  const lines = remainder.split('\n');
  remainder = lines.pop();
  for (const line of lines) {
    if (!line.trim()) continue;
    const message = JSON.parse(line);
    received.push(message);
    if (typeof message.method === 'string' && 'id' in message) handleRequest(message);
    else if ('id' in message) handleResponse(message);
  }
});
process.stdin.on('end', () => {
  if (!keepAlive) process.exit(0);
});
