// Validate Codex app-server frames against the vendored protocol schema
// (vendor/codex-app-server-protocol/schema.json, crow#1869). Test support,
// not a test file. Ajv is a dev dependency: the runtime never loads this.

import { readFileSync } from 'node:fs';
import Ajv from 'ajv';

export const CODEX_SCHEMA_FILE = new URL('../../vendor/codex-app-server-protocol/schema.json', import.meta.url);

let cached = null;

/** The vendored schema and its compiled validators, read once. */
export function codexSchema() {
  if (cached) return cached;
  const schema = JSON.parse(readFileSync(CODEX_SCHEMA_FILE, 'utf8'));
  // `format: int64` and friends are Rust's widths, not JSON Schema formats.
  const ajv = new Ajv({ allErrors: true, strict: false, validateFormats: false });
  ajv.addSchema(schema, 'codex');
  const validators = new Map();
  const validator = (ref) => {
    if (!validators.has(ref)) {
      const fn = ajv.getSchema(`codex${ref}`);
      if (!fn) throw new Error(`the vendored schema has no ${ref}`);
      validators.set(ref, fn);
    }
    return validators.get(ref);
  };
  cached = { schema, index: schema['x-crow'], validator };
  return cached;
}

function check(ref, value, what) {
  if (!ref) return value === undefined ? null : `${what} has params, but the vendored schema says it takes none`;
  const validate = codexSchema().validator(ref);
  if (validate(value)) return null;
  const errors = validate.errors.slice(0, 5).map((e) => `${e.instancePath || '/'} ${e.message}`).join('; ');
  return `${what} doesn't match ${ref}: ${errors}`;
}

function methodEntry(direction, method) {
  const { methods, allMethods } = codexSchema().index;
  const entry = methods[direction][method];
  if (entry) return { entry };
  if (allMethods[direction].includes(method)) {
    // Codex sends many notifications the runner never reads; only what it reads is vendored.
    if (direction === 'serverNotifications') return { skip: true };
    return { error: `${method} isn't vendored: add it to RUNNER_METHODS in scripts/refresh-codex-schemas.mjs` };
  }
  return { error: `${method} isn't a ${direction} method at ${codexSchema().index.source.tag}` };
}

/**
 * Check every frame of a transcript. A response is checked against the
 * result of the request it answers. Returns `[{cursor, label, error}]`.
 */
export function transcriptSchemaErrors(transcript) {
  const problems = [];
  const sent = new Map(); // outbound request id → method
  const asked = new Map(); // inbound request id → method
  transcript.entries.forEach((entry, cursor) => {
    if (entry.type === 'runtime_exit') return;
    const { frame } = entry;
    const outbound = entry.type === 'expect_outbound';
    const note = (error) => { if (error) problems.push({ cursor, label: entry.label, error }); };
    const key = JSON.stringify(frame.id);
    if (typeof frame.method === 'string' && 'id' in frame) {
      const direction = outbound ? 'clientRequests' : 'serverRequests';
      (outbound ? sent : asked).set(key, frame.method);
      const { entry: methodInfo, error } = methodEntry(direction, frame.method);
      note(error || check(methodInfo.params, frame.params, `${frame.method} params`));
    } else if (typeof frame.method === 'string') {
      const direction = outbound ? 'clientNotifications' : 'serverNotifications';
      const { entry: methodInfo, error, skip } = methodEntry(direction, frame.method);
      if (!skip) note(error || check(methodInfo.params, frame.params, `${frame.method} params`));
    } else if ('id' in frame) {
      const method = (outbound ? asked : sent).get(key);
      if (!method) {
        note(`a response to ${key}, which no ${outbound ? 'server' : 'client'} request used`);
        return;
      }
      (outbound ? asked : sent).delete(key);
      if ('error' in frame) {
        const ok = frame.error && Number.isInteger(frame.error.code) && typeof frame.error.message === 'string';
        note(ok ? null : `the error answering ${method} needs an integer code and a message`);
        return;
      }
      const direction = outbound ? 'serverRequests' : 'clientRequests';
      const { entry: methodInfo, error } = methodEntry(direction, method);
      note(error || check(methodInfo.result, frame.result, `${method} result`));
    } else {
      note('not a JSON-RPC frame');
    }
  });
  return problems;
}
