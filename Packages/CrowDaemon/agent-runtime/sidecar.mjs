#!/usr/bin/env node
// The Agent SDK runtime's sidecar (crow#1615; first built as the crow#1524
// spike, ADR 0033). Release builds ship it as one bundled file,
// `agent-runtime.mjs`, inside crowd's resources (scripts/build-agent-runtime.sh).
//
// crowd spawns one of these per Crow session that opts into the SDK path:
//
//   node sidecar.mjs --cwd <worktree> --claude <path> [--resume <id>] [--model <m>]
//   node sidecar.mjs --probe --claude <path>
//
// Probe mode (crow#1616) writes `hello`, then one `probe` line with the
// account the CLI reports and its plan rate limits, and exits. It sends no
// prompt and persists nothing (bridge.mjs `runProbe`).
//
// stdout: first a `hello` line (bridge.mjs `helloEvent`), then one JSON event
//         per line (bridge.mjs). Nothing else is ever written to stdout;
//         diagnostics go to stderr, which crowd logs.
// stdin:  one JSON command per line — {op:"message",text} | {op:"respond",
//         request_id, behavior:"allow"|"deny", message?, answers?} | {op:"interrupt"}
//
// No API call is made until the first `message`. stdin EOF or SIGTERM ends it.

import { existsSync, readFileSync } from 'node:fs';
import { createInterface } from 'node:readline';
import { parseArgs } from 'node:util';
import { query } from '@anthropic-ai/claude-agent-sdk';
import { createBridge, helloEvent, managedMcpConfigPath, runProbe, sidecarOptions } from './bridge.mjs';

function emit(event) {
  process.stdout.write(JSON.stringify(event) + '\n');
}

// The bundle has the SDK's version stamped in at build time (esbuild
// --define); from source, read it from node_modules.
function sdkVersion() {
  // eslint-disable-next-line no-undef
  if (typeof __CROW_AGENT_SDK_VERSION__ === 'string') return __CROW_AGENT_SDK_VERSION__;
  try {
    const url = new URL('./node_modules/@anthropic-ai/claude-agent-sdk/package.json', import.meta.url);
    return JSON.parse(readFileSync(url, 'utf8')).version || null;
  } catch (_) {
    return null;
  }
}

// First, before anything can fail: crowd reads this line before it sends a
// command, and refuses a sidecar that speaks another protocol.
emit(helloEvent({ sdkVersion: sdkVersion(), nodeVersion: process.version }));

const { values: args } = parseArgs({
  options: {
    cwd: { type: 'string' },
    claude: { type: 'string' },
    resume: { type: 'string' },
    model: { type: 'string' },
    probe: { type: 'boolean' },
  },
});

if (args.probe) {
  runProbeMode();
} else {
  runSession();
}

function runProbeMode() {
  if (!args.claude) {
    process.stderr.write('sidecar: --claude is required\n');
    process.exit(2);
  }
  const managed = managedMcpConfigPath();
  runProbe({ query, claude: args.claude, env: process.env, hasManagedMcp: !!managed && existsSync(managed) })
    .then((result) => {
      process.stdout.write(JSON.stringify(result) + '\n', () => process.exit(result.ok ? 0 : 1));
    });
}

function runSession() {
  // --claude is required: the SDK is installed without its own per-platform
  // binary, so without the operator's `claude` the first message would fail.
  for (const flag of ['cwd', 'claude']) {
    if (!args[flag]) {
      process.stderr.write(`sidecar: --${flag} is required\n`);
      process.exit(2);
    }
  }

  const options = sidecarOptions({
    cwd: args.cwd, claude: args.claude, resume: args.resume, model: args.model, env: process.env,
  });
  options.stderr = (data) => process.stderr.write(data);

  const bridge = createBridge({ query, emit, options });

  const rl = createInterface({ input: process.stdin, crlfDelay: Infinity });
  rl.on('line', (line) => {
    if (!line.trim()) return;
    let cmd;
    try {
      cmd = JSON.parse(line);
    } catch (_) {
      emit({ kind: 'command_error', text: 'not JSON' });
      return;
    }
    const problem = bridge.handle(cmd);
    if (problem) emit({ kind: 'command_error', op: cmd && cmd.op, text: problem });
  });

  let closing = false;
  async function shutdown(code) {
    if (closing) return;
    closing = true;
    bridge.close();
    const done = bridge.done;
    // Wait for the query, so its `claude` has exited before we do (crowd waits
    // for our exit before resuming the same SDK session).
    if (done) await Promise.race([done, new Promise((r) => setTimeout(r, 5000))]);
    process.exit(code);
  }
  rl.on('close', () => shutdown(0));
  process.on('SIGTERM', () => shutdown(0));
  process.on('SIGINT', () => shutdown(0));
}
