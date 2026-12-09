#!/usr/bin/env node
// The Agent SDK runtime's sidecar (crow#1615; first built as the crow#1524
// spike, ADR 0033). Release builds ship it as one bundled file,
// `agent-runtime.mjs`, inside crowd's resources (scripts/build-agent-runtime.sh).
//
// crowd spawns one of these per Crow session that opts into the SDK path:
//
//   node sidecar.mjs --cwd <worktree> --claude <path> [--resume <id>] [--model <m>]
//                    [--protocol canonical --session-id <crow session uuid>
//                     [--permission-mode <m>] [--effort <e>] [--thinking-display <d>]
//                     [--settings-hooks]]
//   node sidecar.mjs --probe --claude <path>
//
// Probe mode (crow#1616) writes `hello`, then one `probe` line with the
// account the CLI reports and its plan rate limits, and exits. It sends no
// prompt and persists nothing (bridge.mjs `runProbe`).
//
// stdout: first a `hello` line (bridge.mjs `helloEvent`), then one JSON event
//         per line. Nothing else is ever written to stdout; diagnostics go to
//         stderr, which crowd logs.
// stdin:  one JSON command per line.
//
// Two protocols (README.md lists both):
// - `legacy`, the default: the chat spike's flat events (`createBridge`) and
//   {op:"message",text} | {op:"respond", request_id, behavior:"allow"|"deny",
//   message?, answers?} | {op:"interrupt"}.
// - `canonical`: the runtime event contract, ADR 0035 (`createCanonicalBridge`,
//   runtime-events.mjs), and {op:"message", command_id, content, mode?} |
//   {op:"respond", request_id, decision, feedback?, answers?} |
//   {op:"interrupt"} | {op:"get_usage"}.
//
// Claude Code starts, and calls the API, at the first `message`. The one
// exception is a canonical `get_usage` sent first: it starts Claude Code
// early for the plan-usage call, which sends nothing to the model.
// stdin EOF or SIGTERM ends it.

import { existsSync, readFileSync } from 'node:fs';
import { createInterface } from 'node:readline';
import { parseArgs } from 'node:util';
import { query } from '@anthropic-ai/claude-agent-sdk';
import {
  createBridge, createCanonicalBridge, helloEvent, managedMcpConfigPath, runProbe, sessionFlagProblem, sidecarOptions,
} from './bridge.mjs';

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
const SDK_VERSION = sdkVersion();
emit(helloEvent({ sdkVersion: SDK_VERSION, nodeVersion: process.version }));

function fail(text) {
  process.stderr.write(`sidecar: ${text}\n`);
  process.exit(2);
}

let args;
try {
  ({ values: args } = parseArgs({
    options: {
      cwd: { type: 'string' },
      claude: { type: 'string' },
      resume: { type: 'string' },
      model: { type: 'string' },
      protocol: { type: 'string' },
      'session-id': { type: 'string' },
      'permission-mode': { type: 'string' },
      effort: { type: 'string' },
      'thinking-display': { type: 'string' },
      'settings-hooks': { type: 'boolean' },
      probe: { type: 'boolean' },
    },
  }));
} catch (e) {
  fail(e.message);
}

if (args.probe) {
  runProbeMode();
} else {
  runSession();
}

function runProbeMode() {
  if (!args.claude) fail('--claude is required');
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
    if (!args[flag]) fail(`--${flag} is required`);
  }
  const protocol = args.protocol || 'legacy';
  if (protocol !== 'legacy' && protocol !== 'canonical') fail('--protocol must be legacy or canonical');
  const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
  // Only the flag: CROW_SESSION_ID in the environment can belong to whatever
  // terminal started crowd, and every event would then name that session.
  const sessionId = args['session-id'];
  if (protocol === 'canonical' && !UUID_RE.test(sessionId || '')) {
    fail('--protocol canonical needs --session-id <the Crow session UUID>');
  }
  const flagProblem = sessionFlagProblem({
    permissionMode: args['permission-mode'], effort: args.effort, thinkingDisplay: args['thinking-display'],
  });
  if (flagProblem) fail(flagProblem);

  const options = sidecarOptions({
    cwd: args.cwd, claude: args.claude, resume: args.resume, model: args.model, env: process.env,
    permissionMode: args['permission-mode'] || 'default',
    effort: args.effort,
    thinkingDisplay: args['thinking-display'],
    disableSettingsHooks: !args['settings-hooks'],
  });
  options.stderr = (data) => process.stderr.write(data);

  const bridge = protocol === 'canonical'
    ? createCanonicalBridge({ query, emit, options, sessionId, sdkVersion: SDK_VERSION })
    : createBridge({ query, emit, options });

  function commandError(cmd, text) {
    if (protocol === 'canonical') bridge.commandError(cmd, text);
    else emit({ kind: 'command_error', op: cmd && cmd.op, text });
  }

  const rl = createInterface({ input: process.stdin, crlfDelay: Infinity });
  rl.on('line', (line) => {
    if (!line.trim()) return;
    let cmd;
    try {
      cmd = JSON.parse(line);
    } catch (_) {
      commandError(null, 'not JSON');
      return;
    }
    const problem = bridge.handle(cmd);
    if (problem) commandError(cmd, problem);
  });

  let closing = false;
  async function shutdown(code) {
    if (closing) return;
    closing = true;
    // Wait for the query, so its `claude` has exited before we do (crowd waits
    // for our exit before resuming the same SDK session).
    if (protocol === 'canonical') {
      await bridge.shutdown(5000);
    } else {
      bridge.close();
      const done = bridge.done;
      if (done) await Promise.race([done, new Promise((r) => setTimeout(r, 5000))]);
    }
    process.exit(code);
  }
  rl.on('close', () => shutdown(0));
  process.on('SIGTERM', () => shutdown(0));
  process.on('SIGINT', () => shutdown(0));
}
