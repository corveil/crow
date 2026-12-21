#!/usr/bin/env node
// A replay as a process (crow#1869): `node replay-peer.mjs <transcript> [args…]`
// plays the transcript over its stdio as `codex app-server` would, so a test
// can hand a client, a runner or the recorder this in Codex's place. Arguments
// after the transcript (`app-server`) are ignored. See replay.mjs.

import { playTranscript, readTranscript } from './replay.mjs';

const file = process.argv[2];
if (!file) {
  process.stderr.write('usage: replay-peer.mjs <transcript.ndjson> [args…]\n');
  process.exit(2);
}

playTranscript(readTranscript(file), {
  input: process.stdin,
  output: process.stdout,
  writeStderr: (text) => process.stderr.write(text),
  onExit: ({ code, signal }) => {
    process.stdout.write('', () => {
      if (signal) process.kill(process.pid, signal);
      else process.exit(code ?? 0);
    });
  },
});
