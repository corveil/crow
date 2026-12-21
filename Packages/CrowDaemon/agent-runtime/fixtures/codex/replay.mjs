/*! The replay rules (what a comparison ignores, the transcript's entries)
 * follow T3 Code's packages/effect-codex-app-server/src/replay.ts
 * (https://github.com/pingdotgg/t3code at 92faad2271).
 * Copyright (c) 2026 T3 Tools Inc. @license MIT: the full notice is at the
 * top of ../../codex-app-server.mjs. */

// Replay a recorded `codex app-server` conversation (crow#1869). Not a test
// file: node --test runs only *.test.mjs.
//
// A transcript is ndjson. The first line is the header:
//
//   {"type":"transcript_start","provider":"codex","protocol":"codex.app-server",
//    "version":"0.166.0","scenario":"simple-turn","metadata":{"source":…}}
//
// `metadata.source` says where it came from: `record-codex-app-server` (a real
// Codex, by scripts/record-codex-app-server.mjs) or `hand-written`. Then one
// entry a line:
//
//   {"type":"expect_outbound","label":…,"frame":{…}}   what the client must send next
//   {"type":"emit_inbound","label":…,"frame":{…}}      what Codex sends
//   {"type":"runtime_exit","code":101,"signal":null,"stderr":"…"}
//                                                     Codex exits on its own
//
// The peer sends every `emit_inbound` up to the next `expect_outbound`, then
// waits for the client's next frame and compares it. A comparison ignores
// what varies by machine and build: a request's top-level `params.cwd` and
// `params.model`, and `initialize`'s `clientInfo.version`. The header's
// version isn't checked either. A frame that differs, or one past the end,
// fails the replay: the peer exits 3 and says why on stderr. When the client
// closes stdin, the peer exits 0, as Codex does.

import { readFileSync } from 'node:fs';
import { PassThrough } from 'node:stream';
import { createStderrTail } from '../../codex-app-server.mjs';

export const TRANSCRIPTS = new URL('./transcripts/', import.meta.url);
const ENTRY_TYPES = new Set(['expect_outbound', 'emit_inbound', 'runtime_exit']);

/** Read and check one transcript: `{header, entries}`. */
export function readTranscript(file) {
  const text = readFileSync(file, 'utf8');
  const records = [];
  text.split('\n').forEach((line, index) => {
    if (!line.trim()) return;
    try {
      records.push(JSON.parse(line));
    } catch (error) {
      throw new Error(`${file}:${index + 1}: ${error.message}`);
    }
  });
  const [header, ...entries] = records;
  if (!header || header.type !== 'transcript_start' || header.provider !== 'codex' || header.protocol !== 'codex.app-server') {
    throw new Error(`${file}: the first line must be a codex.app-server transcript_start header`);
  }
  entries.forEach((entry, index) => {
    if (!ENTRY_TYPES.has(entry.type)) throw new Error(`${file}: entry ${index} has type ${JSON.stringify(entry.type)}`);
    if (entry.type !== 'runtime_exit' && (entry.frame === null || typeof entry.frame !== 'object')) {
      throw new Error(`${file}: entry ${index} has no frame`);
    }
  });
  return { header, entries };
}

/** JSON with sorted keys, so key order never matters. */
export function stableStringify(value) {
  if (Array.isArray(value)) return `[${value.map(stableStringify).join(',')}]`;
  if (value && typeof value === 'object') {
    return `{${Object.keys(value).sort().map((key) => `${JSON.stringify(key)}:${stableStringify(value[key])}`).join(',')}}`;
  }
  return JSON.stringify(value);
}

/** An outbound frame without what varies by machine and build. */
export function normalizeOutbound(frame) {
  if (!frame || typeof frame !== 'object' || !frame.params || typeof frame.params !== 'object') return frame;
  const params = { ...frame.params };
  delete params.cwd;
  delete params.model;
  if (frame.method === 'initialize' && params.clientInfo && typeof params.clientInfo === 'object') {
    params.clientInfo = { ...params.clientInfo, version: '<ignored>' };
  }
  return { ...frame, params };
}

export function sameFrame(expected, actual) {
  return stableStringify(normalizeOutbound(expected)) === stableStringify(normalizeOutbound(actual));
}

/**
 * Play a transcript against a client.
 * @param {{header: object, entries: object[]}} transcript
 * @param {object} io
 * @param {import('node:stream').Readable} io.input    What the client writes.
 * @param {import('node:stream').Writable} io.output   What the client reads.
 * @param {(text: string) => void} io.writeStderr
 * @param {(status: {code: number|null, signal: string|null}) => void} io.onExit
 */
export function playTranscript(transcript, io) {
  const { header, entries } = transcript;
  let cursor = 0;
  let failure = null;
  let finished = false;
  let remainder = '';

  function exit({ code = 0, signal = null, stderr = '' }) {
    if (finished) return;
    finished = true;
    if (stderr) io.writeStderr(stderr);
    io.onExit({ code, signal });
  }

  function fail(message) {
    if (finished) return;
    failure = new Error(`replay ${header.scenario}: ${message}`);
    // `Error:` first, so the client's stderr excerpt names the failure.
    exit({ code: 3, stderr: `Error: ${failure.message}\n` });
  }

  function emitInbound() {
    while (!finished && cursor < entries.length) {
      const entry = entries[cursor];
      if (entry.type === 'expect_outbound') return;
      cursor += 1;
      if (entry.type === 'runtime_exit') {
        exit(entry);
        return;
      }
      io.output.write(`${JSON.stringify(entry.frame)}\n`);
    }
  }

  function onLine(line) {
    if (finished || !line.trim()) return;
    let frame;
    try {
      frame = JSON.parse(line);
    } catch (_) {
      fail(`the client sent a line that isn't JSON: ${line}`);
      return;
    }
    const entry = entries[cursor];
    if (!entry) {
      fail(`the transcript ended, but the client sent ${line}`);
      return;
    }
    if (entry.type !== 'expect_outbound') {
      fail(`entry ${cursor} is ${entry.type}, but the client sent ${line}`);
      return;
    }
    if (!sameFrame(entry.frame, frame)) {
      fail(`entry ${cursor}${entry.label ? ` (${entry.label})` : ''} differs.\n`
        + `  expected ${stableStringify(normalizeOutbound(entry.frame))}\n`
        + `  received ${stableStringify(normalizeOutbound(frame))}`);
      return;
    }
    cursor += 1;
    emitInbound();
  }

  io.input.setEncoding('utf8');
  io.input.on('data', (chunk) => {
    remainder += chunk;
    const lines = remainder.split('\n');
    remainder = lines.pop();
    for (const line of lines) onLine(line.replace(/\r$/, ''));
  });
  io.input.on('end', () => exit({ code: 0 }));
  io.input.on('error', () => {});
  emitInbound();

  return {
    header,
    get cursor() { return cursor; },
    get failure() { return failure; },
    /** Every entry played. */
    get done() { return cursor >= entries.length; },
    get finished() { return finished; },
    kill(signal = 'SIGTERM') { exit({ code: null, signal }); },
  };
}

/**
 * A replay as streams for createCodexAppServerClient: `stdin`, `stdout`,
 * `exited`, `kill`, `stderrTail`, and `player` (its cursor and failure).
 */
export function createReplayPeer(transcript) {
  const toPeer = new PassThrough();
  const fromPeer = new PassThrough();
  const stderrTail = createStderrTail();
  let resolveExited;
  const exited = new Promise((resolve) => { resolveExited = resolve; });
  const player = playTranscript(transcript, {
    input: toPeer,
    output: fromPeer,
    writeStderr: (text) => stderrTail.append(text),
    onExit: (status) => {
      fromPeer.end();
      resolveExited(status);
    },
  });
  return { stdin: toPeer, stdout: fromPeer, exited, stderrTail, kill: (signal) => player.kill(signal), player };
}
