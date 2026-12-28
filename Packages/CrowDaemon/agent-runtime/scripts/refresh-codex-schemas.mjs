#!/usr/bin/env node
// Refresh the vendored Codex app-server protocol schema (crow#1869).
//
//   node scripts/refresh-codex-schemas.mjs [--tag rust-vX.Y.Z]
//   node scripts/refresh-codex-schemas.mjs --codex /path/to/codex [--experimental]
//   node scripts/refresh-codex-schemas.mjs --bundle codex_app_server_protocol.schemas.json --tag rust-vX.Y.Z
//
// Codex publishes its app-server protocol as JSON Schema in
// openai/codex: codex-rs/app-server-protocol/schema/json/. This reads the
// bundle there (`codex_app_server_protocol.schemas.json`, every definition
// once) at a tag, keeps only the methods the runner uses (RUNNER_METHODS) and
// the definitions they reach, and writes:
//
//   vendor/codex-app-server-protocol/schema.json   the pruned bundle, plus an
//       `x-crow` index: where it came from, each kept method's params and
//       result definitions, and the name of every method at that tag
//   vendor/codex-app-server-protocol/LICENSE       Codex's licence (Apache-2.0)
//   vendor/codex-app-server-protocol/NOTICE        and its NOTICE, at that tag
//
// Definitions are copied unchanged; only whole definitions are dropped. The
// published files leave out experimental methods and fields (Codex generates
// them without `--experimental`). `--codex` runs a local binary's own
// `codex app-server generate-json-schema --out DIR` instead, with the
// experimental ones under `--experimental`, and names the tag after its
// `codex --version`.
//
// To vendor another method, add it to RUNNER_METHODS and run this again. A
// method with no params, or whose result isn't `<Params name minus
// Params>Response`, needs a RESULT_OVERRIDES entry: the script stops and says
// so. codex-app-server.test.mjs then checks the client's known method and enum
// lists against the new file.

import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { mkdtempSync, readFileSync, rmSync, writeFileSync, mkdirSync, existsSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
export const DEFAULT_OUT = path.join(HERE, '..', 'vendor', 'codex-app-server-protocol');
/** The tag vendored when none is named: the floor the client refuses below (CODEX_VERSION_FLOOR). */
export const DEFAULT_TAG = 'rust-v0.171.0';
const RAW = 'https://raw.githubusercontent.com/openai/codex';
const BUNDLE_PATH = 'codex-rs/app-server-protocol/schema/json/codex_app_server_protocol.schemas.json';

/** The methods the runner sends, answers and reads (epic #1866: T4, T5, T8, T9). */
export const RUNNER_METHODS = {
  clientRequests: [
    'initialize',
    'thread/start', 'thread/resume', 'thread/read', 'thread/unarchive', 'thread/turns/list',
    'turn/start', 'turn/steer', 'turn/interrupt',
    'model/list', 'config/read', 'skills/extraRoots/set',
    'account/read', 'account/rateLimits/read',
  ],
  clientNotifications: ['initialized'],
  serverRequests: [
    'item/commandExecution/requestApproval',
    'item/fileChange/requestApproval',
    'item/permissions/requestApproval',
    'item/tool/requestUserInput',
    'mcpServer/elicitation/request',
    // The legacy approvals Codex may still send (crow#1871).
    'execCommandApproval', 'applyPatchApproval',
  ],
  serverNotifications: [
    'error', 'warning', 'configWarning', 'deprecationNotice',
    'thread/started', 'thread/status/changed', 'thread/name/updated', 'thread/closed',
    'thread/tokenUsage/updated', 'thread/compacted',
    'turn/started', 'turn/completed', 'turn/plan/updated', 'turn/diff/updated',
    'item/started', 'item/completed',
    'item/agentMessage/delta', 'item/plan/delta',
    'item/reasoning/summaryTextDelta', 'item/reasoning/summaryPartAdded', 'item/reasoning/textDelta',
    'item/commandExecution/outputDelta',
    'item/fileChange/outputDelta', 'item/fileChange/patchUpdated',
    'item/mcpToolCall/progress',
    'serverRequest/resolved',
    'account/updated', 'account/rateLimits/updated',
    'model/rerouted', 'mcpServer/startupStatus/updated',
  ],
};

/** Results the `…Params` → `…Response` rule can't find. */
export const RESULT_OVERRIDES = {
  'account/rateLimits/read': 'v2/GetAccountRateLimitsResponse',
};

/** Which union in the bundle lists each direction's methods. */
const UNIONS = {
  clientRequests: 'ClientRequest',
  clientNotifications: 'ClientNotification',
  serverRequests: 'ServerRequest',
  serverNotifications: 'ServerNotification',
};
/** Directions whose methods are answered, so a result is vendored too. */
const ANSWERED = new Set(['clientRequests', 'serverRequests']);

function refPath(ref) {
  const m = /^#\/definitions\/(.+)$/.exec(ref);
  if (!m) throw new Error(`unsupported $ref ${ref}`);
  return m[1];
}

function lookup(definitions, key) {
  return key.split('/').reduce((node, part) => (node == null ? node : node[part]), definitions);
}

function collectRefs(node, out) {
  if (Array.isArray(node)) {
    for (const item of node) collectRefs(item, out);
  } else if (node && typeof node === 'object') {
    for (const [key, value] of Object.entries(node)) {
      if (key === '$ref' && typeof value === 'string') out.push(refPath(value));
      else collectRefs(value, out);
    }
  }
}

function methodOf(variant) {
  const values = variant && variant.properties && variant.properties.method && variant.properties.method.enum;
  return Array.isArray(values) && values.length === 1 ? values[0] : null;
}

/**
 * Prune an upstream bundle to `methods`. Returns the file to write.
 * @param {object} bundle  `codex_app_server_protocol.schemas.json`
 * @param {object} source  What it came from: `{tag, url|codex, experimental, sha256}`
 */
export function pruneBundle(bundle, source, methods = RUNNER_METHODS, overrides = RESULT_OVERRIDES) {
  const definitions = bundle && bundle.definitions;
  if (!definitions) throw new Error('the bundle has no definitions');
  const index = {};
  const allMethods = {};
  const roots = [];
  for (const [direction, unionName] of Object.entries(UNIONS)) {
    const union = definitions[unionName];
    if (!union || !Array.isArray(union.oneOf)) throw new Error(`the bundle has no ${unionName} union`);
    const variants = new Map();
    for (const variant of union.oneOf) {
      const method = methodOf(variant);
      if (method) variants.set(method, variant);
    }
    allMethods[direction] = [...new Set(variants.keys())].sort();
    index[direction] = {};
    for (const method of methods[direction] || []) {
      const variant = variants.get(method);
      if (!variant) throw new Error(`${unionName} at ${source.tag} has no ${method}`);
      const entry = {};
      const paramsRef = variant.properties.params && variant.properties.params.$ref;
      if (paramsRef) entry.params = paramsRef;
      if (ANSWERED.has(direction)) {
        let result = overrides[method];
        if (!result && paramsRef) result = refPath(paramsRef).replace(/Params$/, 'Response');
        if (!result || !lookup(definitions, result)) {
          throw new Error(`no result definition for ${method}${result ? ` (looked for ${result})` : ''}: add it to RESULT_OVERRIDES`);
        }
        entry.result = `#/definitions/${result}`;
      }
      for (const ref of [entry.params, entry.result]) if (ref) roots.push(refPath(ref));
      index[direction][method] = entry;
    }
  }

  const keep = new Set();
  const queue = [...roots];
  while (queue.length) {
    const key = queue.pop();
    if (keep.has(key)) continue;
    const node = lookup(definitions, key);
    if (node === undefined) throw new Error(`dangling $ref #/definitions/${key}`);
    keep.add(key);
    const refs = [];
    collectRefs(node, refs);
    queue.push(...refs);
  }

  const kept = {};
  for (const [name, node] of Object.entries(definitions)) {
    if (keep.has(name)) {
      kept[name] = node;
    } else if (node && typeof node === 'object' && !node.type && !node.oneOf && !node.anyOf && !node.$ref
      && !node.properties && !node.enum && !node.allOf) {
      // A namespace of definitions (`v2`), not a definition.
      const inner = {};
      for (const [innerName, innerNode] of Object.entries(node)) {
        if (keep.has(`${name}/${innerName}`)) inner[innerName] = innerNode;
      }
      if (Object.keys(inner).length) kept[name] = inner;
    }
  }

  return {
    $schema: 'http://json-schema.org/draft-07/schema#',
    $comment: `Generated by scripts/refresh-codex-schemas.mjs from openai/codex ${BUNDLE_PATH} at ${source.tag}. Do not edit by hand.`,
    title: 'CodexAppServerProtocol (pruned for Crow)',
    'x-crow': { source, methods: index, allMethods },
    definitions: kept,
  };
}

async function fetchText(url) {
  const response = await fetch(url, { headers: { 'user-agent': 'crow-refresh-codex-schemas' } });
  if (!response.ok) throw new Error(`GET ${url}: HTTP ${response.status}`);
  return response.text();
}

function parseArgs(argv) {
  const args = { experimental: false };
  for (let i = 0; i < argv.length; i += 1) {
    const flag = argv[i];
    const value = () => {
      if (i + 1 >= argv.length) throw new Error(`${flag} needs a value`);
      i += 1;
      return argv[i];
    };
    if (flag === '--tag') args.tag = value();
    else if (flag === '--bundle') args.bundle = value();
    else if (flag === '--codex') args.codex = value();
    else if (flag === '--out') args.out = value();
    else if (flag === '--experimental') args.experimental = true;
    else if (flag === '-h' || flag === '--help') args.help = true;
    else throw new Error(`unknown argument ${flag}`);
  }
  return args;
}

function codexTag(codex) {
  const out = execFileSync(codex, ['--version'], { encoding: 'utf8', timeout: 10_000 }).trim();
  const m = /^codex-cli (\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?)$/.exec(out);
  if (!m) throw new Error(`${codex} --version printed ${JSON.stringify(out)}, not "codex-cli X.Y.Z"`);
  return `rust-v${m[1]}`;
}

async function main() {
  const args = parseArgs(process.argv.slice(2));
  if (args.help) {
    process.stdout.write(readFileSync(fileURLToPath(import.meta.url), 'utf8').split('\n')
      .filter((line) => line.startsWith('//')).map((line) => line.slice(3)).join('\n') + '\n');
    return;
  }
  const out = path.resolve(args.out || DEFAULT_OUT);
  let text;
  let source;
  if (args.codex) {
    const tag = args.tag || codexTag(args.codex);
    const dir = mkdtempSync(path.join(tmpdir(), 'crow-codex-schema-'));
    try {
      execFileSync(args.codex, ['app-server', 'generate-json-schema', '--out', dir,
        ...(args.experimental ? ['--experimental'] : [])], { stdio: ['ignore', 'ignore', 'inherit'], timeout: 60_000 });
      text = readFileSync(path.join(dir, 'codex_app_server_protocol.schemas.json'), 'utf8');
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
    source = { tag, generated_by: 'codex app-server generate-json-schema', experimental: args.experimental };
  } else if (args.bundle) {
    if (!args.tag) throw new Error('--bundle needs --tag: the Codex tag the file came from');
    text = readFileSync(args.bundle, 'utf8');
    source = { tag: args.tag, url: `${RAW}/${args.tag}/${BUNDLE_PATH}`, experimental: false };
  } else {
    const tag = args.tag || DEFAULT_TAG;
    const url = `${RAW}/${tag}/${BUNDLE_PATH}`;
    text = await fetchText(url);
    source = { tag, url, experimental: false };
  }
  source.sha256 = createHash('sha256').update(text).digest('hex');

  const pruned = pruneBundle(JSON.parse(text), source);
  mkdirSync(out, { recursive: true });
  writeFileSync(path.join(out, 'schema.json'), JSON.stringify(pruned, null, 2) + '\n');
  for (const name of ['LICENSE', 'NOTICE']) {
    try {
      writeFileSync(path.join(out, name), await fetchText(`${RAW}/${source.tag}/${name}`));
    } catch (error) {
      if (!existsSync(path.join(out, name))) throw error;
      process.stderr.write(`kept the existing ${name}: ${error.message}\n`);
    }
  }
  const counts = Object.entries(pruned['x-crow'].methods).map(([k, v]) => `${Object.keys(v).length} ${k}`).join(', ');
  process.stdout.write(`wrote ${path.relative(process.cwd(), out)}/schema.json from ${source.tag}: ${counts}\n`);
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main().catch((error) => {
    process.stderr.write(`refresh-codex-schemas: ${error.message}\n`);
    process.exit(1);
  });
}
