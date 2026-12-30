#!/usr/bin/env node
// The detached runner (crow#1618): one Crow session's Agent SDK conversation,
// in a process of its own that outlives crowd. Release builds ship it as
// `agent-runner.mjs` beside the sidecar bundle (scripts/build-agent-runtime.sh).
//
// crowd starts it, once per SDK session, in its own session and process group:
//
//   node runner.mjs --session <uuid> --socket <rt>/<uuid>.sock --record <rt>/<uuid>.json
//
// stdin is /dev/null, or with CROW_RUNNER_SECRETS=stdin one JSON object of
// environment variables this process was not started with (a gateway key,
// crow#2042): `ps -E` shows the ones it was. stdout/stderr go to <rt>/<uuid>.log, which this
// process also writes its own lines to (5 MiB, rotated once to .log.1). The
// record is crowd's: it names this runner's id and versions, and crowd checks
// the pid and start time in it before it trusts the socket. Everything else is
// in runner-core.mjs.
//
// `node runner.mjs --check` prints one hello line and exits 0: the build's
// smoke test that the bundled file starts, and its list of the harnesses this
// build starts (`harnesses`, crow#1872).
//
// `node runner.mjs --codex-account <codex>` prints one line and exits 0:
// Codex's sign-in and usage, from a `codex app-server` of its own
// (codex-account.mjs, crow#1875). crowd's host check runs it. `--opencode-account
// <opencode>` does the same for Crow's OpenCode (opencode-account.mjs, crow#2037),
// `--grok-account <grok>` for Grok Build (grok-account.mjs, crow#2042), and
// `--antigravity-account <agy>` for Antigravity (antigravity-account.mjs, crow#2044).
//
// A harness's SDK is loaded when crowd's `start` names that harness, never
// before (crow#1868): the Agent SDK is Claude's, and a runner that runs
// another harness, or is only asked `--check`, never loads it.

import fs from 'node:fs';
import net from 'node:net';
import path from 'node:path';
import { parseArgs } from 'node:util';
import { createCanonicalBridge, PROTOCOL_VERSION } from './bridge.mjs';
import { createDescendantTracker, killGroup, spawnClaudeGroup } from './claude-process.mjs';
import { componentServerFactory } from './components.mjs';
import { createRunner, RUNNER_PROTOCOL_VERSION } from './runner-core.mjs';
import { createJournal } from './runner-journal.mjs';

const LOG_CAP_BYTES = 5 * 1024 * 1024;
const MAX_LINE_BYTES = 16 * 1024 * 1024;

function sdkVersion() {
  // eslint-disable-next-line no-undef
  if (typeof __CROW_AGENT_SDK_VERSION__ === 'string') return __CROW_AGENT_SDK_VERSION__;
  try {
    const url = new URL('./node_modules/@anthropic-ai/claude-agent-sdk/package.json', import.meta.url);
    return JSON.parse(fs.readFileSync(url, 'utf8')).version || null;
  } catch (_) {
    return null;
  }
}

/** Appends timestamped lines to `file`, renaming it to `file.1` past 5 MiB. */
function createLogger(file, cap = LOG_CAP_BYTES) {
  let size = 0;
  try { size = fs.statSync(file).size; } catch (_) { size = 0; }
  return (line) => {
    const text = `${new Date().toISOString()} ${line}\n`;
    try {
      if (size + Buffer.byteLength(text) > cap) {
        fs.renameSync(file, file + '.1');
        size = 0;
      }
      fs.appendFileSync(file, text, { mode: 0o600 });
      size += Buffer.byteLength(text);
    } catch (_) { /* a log line is never worth crashing over */ }
  };
}

const { values: args } = parseArgs({
  options: {
    session: { type: 'string' },
    socket: { type: 'string' },
    record: { type: 'string' },
    check: { type: 'boolean' },
    'codex-account': { type: 'string' },
    'opencode-account': { type: 'string' },
    'grok-account': { type: 'string' },
    'antigravity-account': { type: 'string' },
  },
});

/**
 * The harnesses this build starts, each loaded by the `start` that names it.
 * `--check` lists them too: the build writes that list into `versions.json`,
 * and crowd gives a session the SDK by default only when its harness is in it
 * (crow#1872).
 */
const harnesses = {
  claude: async () => {
    const [{ createSdkMcpServer, query, tool }, { z }] = await Promise.all([
      import('@anthropic-ai/claude-agent-sdk'), import('zod'),
    ]);
    return { query, components: componentServerFactory({ createSdkMcpServer, tool, z }) };
  },
  // Codex drives its own `codex app-server` (crow#1870): no SDK to load.
  codex: async () => {
    const [{ codexStartProblem, createCodexBridge }, { spawnCodexAppServer }] = await Promise.all([
      import('./codex-bridge.mjs'), import('./codex-app-server.mjs'),
    ]);
    return {
      startProblem: codexStartProblem,
      createBridge: (bridgeDeps) => createCodexBridge({ ...bridgeDeps, spawnAppServer: spawnCodexAppServer }),
    };
  },
  // OpenCode drives its own `opencode serve` (crow#2036).
  opencode: async () => {
    const { createOpencodeBridge, opencodeStartProblem } = await import('./opencode-bridge.mjs');
    return { startProblem: opencodeStartProblem, createBridge: createOpencodeBridge };
  },
  // Grok Build drives its own `grok agent stdio`, over ACP (crow#2042).
  grok: async () => {
    const [{ acpStartProblem, createAcpBridge }, { grokProfile }] = await Promise.all([import('./acp-bridge.mjs'), import('./grok-profile.mjs')]);
    return {
      startProblem: (options, env) => acpStartProblem(grokProfile, options, env),
      createBridge: (bridgeDeps) => createAcpBridge({ ...bridgeDeps, profile: grokProfile }),
    };
  },
  // Antigravity drives its own `agy acp` (crow#2044). `agy` has no lock on a
  // conversation, so a file beside the runner's record names its process.
  antigravity: async () => {
    const [{ acpStartProblem, createAcpBridge }, { antigravityProfile }, { createAgentOwner }] = await Promise.all([
      import('./acp-bridge.mjs'), import('./antigravity-profile.mjs'), import('./agent-owner.mjs'),
    ]);
    return {
      startProblem: (options, env) => acpStartProblem(antigravityProfile, options, env),
      createBridge: (bridgeDeps) => createAcpBridge({
        ...bridgeDeps, profile: antigravityProfile, owner: createAgentOwner({ file: path.join(dir, `${args.session}.agent`), log }),
      }),
    };
  },
};

if (args.check) {
  process.stdout.write(JSON.stringify({
    type: 'hello', role: 'runner', protocol: PROTOCOL_VERSION, runner_protocol: RUNNER_PROTOCOL_VERSION,
    sdk_version: sdkVersion(), node_version: process.version, harnesses: Object.keys(harnesses),
  }) + '\n');
  process.exit(0);
}

if (args['codex-account'] != null) {
  const [{ probeCodexAccount }, { spawnCodexAppServer }] = await Promise.all([
    import('./codex-account.mjs'), import('./codex-app-server.mjs'),
  ]);
  const answer = await probeCodexAccount({
    codexPath: args['codex-account'], spawnAppServer: spawnCodexAppServer, env: process.env,
    cwd: process.env.HOME || '/', crowVersion: sdkVersion(),
  });
  await new Promise((resolve) => process.stdout.write(JSON.stringify(answer) + '\n', resolve));
  process.exit(0);
}

if (args['opencode-account'] != null) {
  const { probeOpencodeAccount } = await import('./opencode-account.mjs');
  const answer = await probeOpencodeAccount({ binary: args['opencode-account'], env: process.env });
  await new Promise((resolve) => process.stdout.write(JSON.stringify(answer) + '\n', resolve));
  process.exit(0);
}

if (args['grok-account'] != null) {
  const { probeGrokAccount } = await import('./grok-account.mjs');
  const answer = await probeGrokAccount({ binary: args['grok-account'], env: process.env });
  await new Promise((resolve) => process.stdout.write(JSON.stringify(answer) + '\n', resolve));
  process.exit(0);
}

if (args['antigravity-account'] != null) {
  const { probeAntigravityAccount } = await import('./antigravity-account.mjs');
  const answer = await probeAntigravityAccount({ binary: args['antigravity-account'], env: process.env });
  await new Promise((resolve) => process.stdout.write(JSON.stringify(answer) + '\n', resolve));
  process.exit(0);
}

for (const flag of ['session', 'socket', 'record']) {
  if (!args[flag]) {
    process.stderr.write(`runner: --${flag} is required\n`);
    process.exit(2);
  }
}

// Sockets, journals and logs: owner only.
process.umask(0o077);

// Only this process's own copy: the kernel's, which `ps -E` and /proc read, is
// what the process was started with.
if (process.env.CROW_RUNNER_SECRETS === 'stdin') {
  delete process.env.CROW_RUNNER_SECRETS;
  try {
    Object.assign(process.env, JSON.parse(fs.readFileSync(0, 'utf8')));
  } catch (_) {
    process.stderr.write('runner: no secrets on stdin\n');
    process.exit(2);
  }
}

const dir = path.dirname(args.record);
const log = createLogger(path.join(dir, `${args.session}.log`));

let record;
try {
  record = JSON.parse(fs.readFileSync(args.record, 'utf8'));
} catch (e) {
  log(`runner: can't read ${args.record}: ${e.message}`);
  process.exit(2);
}
if (record.session_id !== args.session || typeof record.runner_id !== 'string' || !record.runner_id) {
  log('runner: the record names another session or no runner id');
  process.exit(2);
}
const runnerId = record.runner_id;

const server = net.createServer();
const journal = createJournal({ path: path.join(dir, `${args.session}.journal`) });

const runner = createRunner({
  sessionId: args.session,
  runnerId,
  versions: {
    bundle: record.bundle_version || null,
    node: process.version,
    sdk: sdkVersion(),
    claude: record.claude_version || null,
  },
  journal,
  log,
  createBridge: createCanonicalBridge,
  harnesses,
  spawnClaude: spawnClaudeGroup,
  createTracker: (pid, marker) => createDescendantTracker(pid, marker),
  killGroup: (pid, signal) => killGroup(pid, signal),
  closeServer: () => server.close(),
  cleanupFiles: ({ keepJournal }) => {
    try { fs.unlinkSync(args.socket); } catch (_) { /* gone */ }
    if (keepJournal) return;
    // Only this runner's record: never a successor's.
    try {
      const current = JSON.parse(fs.readFileSync(args.record, 'utf8'));
      if (current.runner_id === runnerId) fs.unlinkSync(args.record);
    } catch (_) { /* gone */ }
  },
  exit: (code) => process.exit(code),
});

server.on('connection', (sock) => {
  sock.setEncoding('utf8');
  let buffer = '';
  const conn = {
    send(frame) { if (!sock.destroyed) sock.write(JSON.stringify(frame) + '\n'); },
    close() { sock.destroy(); },
  };
  sock.on('data', (chunk) => {
    buffer += chunk;
    let nl;
    while ((nl = buffer.indexOf('\n')) >= 0) {
      const line = buffer.slice(0, nl);
      buffer = buffer.slice(nl + 1);
      if (!line.trim()) continue;
      let frame;
      try { frame = JSON.parse(line); } catch (_) { log('dropped a line that is not JSON'); continue; }
      runner.handleFrame(conn, frame);
    }
    if (buffer.length > MAX_LINE_BYTES) {
      log('a line over 16 MiB; closing the connection');
      sock.destroy();
    }
  });
  sock.on('error', () => {});
  sock.on('close', () => runner.detach(conn));
});

server.on('error', (e) => {
  log(`runner: socket error: ${e.message}`);
  process.exit(1);
});

// A socket file left by a dead runner. crowd creates the record with O_EXCL
// before it starts a runner, so no live runner can own this path.
try { fs.unlinkSync(args.socket); } catch (_) { /* none */ }
// The socket is owner read-write from the moment it exists: `listen` binds a
// path before it returns, so a 0o177 umask around it makes it 0o600 (the
// process's 0o077 would make it 0o700 until the chmod below, a window crowd
// or a test could see). The chmod stays for a platform whose bind ignores
// the umask.
const umask = process.umask(0o177);
try {
  server.listen(args.socket, () => {
    try { fs.chmodSync(args.socket, 0o600); } catch (_) { /* the umask already did */ }
    log(`runner ${runnerId} for ${args.session} listening (pid ${process.pid}, protocol ${RUNNER_PROTOCOL_VERSION})`);
  });
} finally {
  process.umask(umask);
}

process.on('SIGTERM', () => runner.terminate());
process.on('SIGINT', () => runner.terminate());
// Detached from any terminal, but a stray SIGHUP must not end the session.
process.on('SIGHUP', () => {});
process.on('uncaughtException', (e) => {
  log(`runner: uncaught ${(e && e.stack) || e}`);
  process.exit(70);
});
