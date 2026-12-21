#!/usr/bin/env node
// Record a real `codex app-server` conversation as a replay transcript (crow#1869).
//
//   node scripts/record-codex-app-server.mjs --codex <path> --scenario <name>
//       [--out fixtures/codex/transcripts/<name>.ndjson] [--model <id>] [--workspace <dir>]
//
// It drives Codex through the client (codex-app-server.mjs) and writes every
// frame the client sent (`expect_outbound`) and read (`emit_inbound`), in the
// order the client saw them, after the header (fixtures/codex/replay.mjs says
// what a transcript holds). The turn scenarios call the model: each is one
// short turn.
//
// Scenarios (SCENARIOS below):
//   initialize          initialize, account/read, model/list; no model call
//   simple-turn         one turn that answers in a few words
//   command-approval    a read-only turn whose command asks for approval; accepted
//   resolved-by-codex   the same turn, interrupted while the approval waits
//
// The workspace is a new temp folder (`git init`), unless --workspace names
// one. What would identify the machine or the account is replaced before
// anything is written: the workspace path (`<workspace>` in what the client
// sent, /home/replay-user/work elsewhere), $HOME, the host name, and the
// account's email, workspace name, plan and installation id.
//
// Codex signs in as it does in a terminal. Nothing here reads ~/.codex.

import { execFileSync } from 'node:child_process';
import { mkdtempSync, realpathSync, writeFileSync, mkdirSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { spawnCodexAppServer } from '../codex-app-server.mjs';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const TRANSCRIPTS = path.join(HERE, '..', 'fixtures', 'codex', 'transcripts');
const TURN_TIMEOUT_MS = 5 * 60 * 1000;

export const REPLAY_WORKSPACE = '<workspace>';
export const REPLAY_WORK_DIR = '/home/replay-user/work';
export const REPLAY_HOME = '/home/replay-user';
export const REPLAY_HOST = 'replay-host';
/** Values replaced by key, wherever they appear. */
export const REPLAY_VALUES_BY_KEY = Object.freeze({
  email: 'replay@example.com',
  workspaceName: null,
  planType: 'unknown',
  installationId: '00000000-0000-4000-8000-000000000000',
});

const readOnlyThread = { approvalPolicy: 'untrusted', approvalsReviewer: 'user', sandbox: 'read-only' };
const writableThread = { approvalPolicy: 'on-request', approvalsReviewer: 'user', sandbox: 'workspace-write' };
const APPROVAL_PROMPT = 'Create an empty file named crow-replay.txt in this folder with `touch`.';

/**
 * What each scenario does. `thread` is thread/start's policy, `prompt` the
 * one turn's text, `onApproval` what the client does with a command approval:
 * `accept`, or `interrupt` the turn and leave the request to Codex.
 */
export const SCENARIOS = Object.freeze({
  initialize: { description: 'Initialize, then read the account and the models. No model call.' },
  'simple-turn': {
    description: 'One thread, one turn that streams a short answer.',
    thread: writableThread,
    prompt: 'Say hello in five words.',
  },
  'command-approval': {
    description: 'A read-only turn whose command asks for approval; the client accepts, and Codex resolves the request.',
    thread: readOnlyThread,
    prompt: APPROVAL_PROMPT,
    onApproval: 'accept',
  },
  'resolved-by-codex': {
    description: 'An approval still waiting when the turn is interrupted: Codex resolves it itself, and the client must not answer it after.',
    thread: readOnlyThread,
    prompt: APPROVAL_PROMPT,
    onApproval: 'interrupt',
  },
});

/**
 * Replace what identifies the machine and the account. `machine` is
 * `{workspaces: string[], home, hostname}`; `outbound` frames name the
 * workspace `<workspace>`, so a replay with another one still matches.
 */
export function sanitizeFrame(frame, machine, { outbound = false } = {}) {
  const workspaces = [...new Set(machine.workspaces.filter(Boolean))].sort((a, b) => b.length - a.length);
  const replaceText = (text) => {
    if (outbound && workspaces.includes(text)) return REPLAY_WORKSPACE;
    if (text === machine.hostname) return REPLAY_HOST;
    let out = text;
    for (const dir of workspaces) out = out.split(dir).join(REPLAY_WORK_DIR);
    if (machine.home && machine.home.length > 1) out = out.split(machine.home).join(REPLAY_HOME);
    return out;
  };
  const walk = (value, key) => {
    if (key !== undefined && Object.prototype.hasOwnProperty.call(REPLAY_VALUES_BY_KEY, key)
      && (typeof value === 'string' || value === null)) {
      return value === null ? null : REPLAY_VALUES_BY_KEY[key];
    }
    if (typeof value === 'string') return replaceText(value);
    if (Array.isArray(value)) return value.map((item) => walk(item));
    if (value && typeof value === 'object') {
      return Object.fromEntries(Object.entries(value).map(([k, v]) => [k, walk(v, k)]));
    }
    return value;
  };
  return walk(frame);
}

function parseArgs(argv) {
  const args = {};
  for (let i = 0; i < argv.length; i += 1) {
    const flag = argv[i];
    const value = () => {
      if (i + 1 >= argv.length) throw new Error(`${flag} needs a value`);
      i += 1;
      return argv[i];
    };
    if (flag === '--codex') args.codex = value();
    else if (flag === '--scenario') args.scenario = value();
    else if (flag === '--out') args.out = value();
    else if (flag === '--model') args.model = value();
    else if (flag === '--workspace') args.workspace = value();
    else if (flag === '-h' || flag === '--help') args.help = true;
    else throw new Error(`unknown argument ${flag}`);
  }
  return args;
}

function makeWorkspace() {
  const dir = mkdtempSync(path.join(os.tmpdir(), 'crow-codex-record-'));
  try {
    execFileSync('git', ['init', '-q'], { cwd: dir, stdio: 'ignore' });
  } catch (_) { /* a plain folder records as well */ }
  return dir;
}

/**
 * Run one scenario against `codexPath` and return the transcript's records.
 * @returns {Promise<object[]>}
 */
export async function record({ codexPath, scenario, model, workspace, env = process.env, log = () => {} }) {
  const plan = SCENARIOS[scenario];
  if (!plan) throw new Error(`unknown scenario ${scenario}; one of: ${Object.keys(SCENARIOS).join(', ')}`);
  const frames = [];
  const client = spawnCodexAppServer({
    codexPath,
    cwd: workspace,
    env,
    log,
    tap: (direction, frame) => frames.push({ direction, frame: JSON.parse(JSON.stringify(frame)) }),
  });
  try {
    const init = await client.initialize({ clientInfo: { name: 'crow', title: 'Crow', version: '0.0.0' } });
    if (!plan.prompt) {
      await client.request('account/read', { refreshToken: false });
      await client.request('model/list', {});
    } else {
      const started = await client.request('thread/start', {
        cwd: workspace, ...(model ? { model } : {}), ...plan.thread,
      });
      const threadId = started.thread.id;
      const completed = new Promise((resolve, reject) => {
        const timer = setTimeout(() => reject(new Error('no turn/completed within 5 minutes')), TURN_TIMEOUT_MS);
        client.onNotification('turn/completed', (params) => {
          clearTimeout(timer);
          resolve(params);
        });
        client.onTerminated((error) => {
          clearTimeout(timer);
          reject(error);
        });
      });
      client.handleRequest('item/commandExecution/requestApproval', (params, { signal }) => {
        if (plan.onApproval === 'accept') return { decision: 'accept' };
        // Leave the request to Codex: interrupt the turn, and answer nothing. Listen first:
        // Codex can resolve the request as soon as the interrupt lands.
        const resolved = new Promise((_, reject) => signal.addEventListener('abort', () => reject(signal.reason), { once: true }));
        client.request('turn/interrupt', { threadId: params.threadId, turnId: params.turnId }).catch(() => {});
        return resolved;
      });
      const turn = await client.request('turn/start', {
        threadId, input: [{ type: 'text', text: plan.prompt, text_elements: [] }],
      });
      log('info', `turn ${turn.turn.id} started`);
      await completed;
    }
    const machine = { workspaces: [workspace, safeRealpath(workspace)], home: os.homedir(), hostname: os.hostname() };
    const header = {
      type: 'transcript_start',
      provider: 'codex',
      protocol: 'codex.app-server',
      version: init.codexVersion || 'unknown',
      scenario,
      metadata: {
        source: 'record-codex-app-server',
        description: plan.description,
        recordedAt: new Date().toISOString().slice(0, 10),
        ...(model ? { model } : {}),
      },
    };
    return [header, ...frames.map(({ direction, frame }) => {
      const outbound = direction === 'outbound';
      return {
        type: outbound ? 'expect_outbound' : 'emit_inbound',
        label: frame.method || labelOfResponse(frames, frame, direction),
        frame: sanitizeFrame(frame, machine, { outbound }),
      };
    })];
  } finally {
    await client.close({ graceMs: 2000 });
  }
}

function safeRealpath(dir) {
  try { return realpathSync(dir); } catch (_) { return dir; }
}

/** A response is labelled with the method it answers: a request sent the other way. */
function labelOfResponse(frames, response, direction) {
  const request = frames.find((entry) => entry.direction !== direction
    && entry.frame.method && entry.frame.id === response.id);
  return request ? request.frame.method : 'response';
}

async function main() {
  const args = parseArgs(process.argv.slice(2));
  if (args.help || !args.codex || !args.scenario) {
    process.stdout.write(`usage: record-codex-app-server.mjs --codex <path> --scenario <${Object.keys(SCENARIOS).join('|')}> [--out FILE] [--model ID] [--workspace DIR]\n`);
    process.exitCode = args.help ? 0 : 2;
    return;
  }
  const workspace = path.resolve(args.workspace || makeWorkspace());
  const out = path.resolve(args.out || path.join(TRANSCRIPTS, `${args.scenario}.ndjson`));
  const records = await record({
    codexPath: args.codex,
    scenario: args.scenario,
    model: args.model,
    workspace,
    log: (level, message) => { if (level !== 'debug') process.stderr.write(`${level}: ${message}\n`); },
  });
  mkdirSync(path.dirname(out), { recursive: true });
  writeFileSync(out, records.map((r) => JSON.stringify(r)).join('\n') + '\n');
  process.stdout.write(`wrote ${records.length - 1} frames from Codex ${records[0].version} to ${path.relative(process.cwd(), out)}\n`);
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main().catch((error) => {
    process.stderr.write(`record-codex-app-server: ${error.message}\n`);
    process.exit(1);
  });
}
