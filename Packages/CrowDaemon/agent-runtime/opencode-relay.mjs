// The runner's relay to a workspace's gateway, for OpenCode (crow#2036) and
// Grok Build (crow#2042).
//
// Both run commands, plugins and MCP servers with their own environment, and
// OpenCode's config holds its provider's key, so a gateway key given to either
// could reach what the agent runs (ADR 0050: it never may). The agent gets this
// loopback address and a token that works for this session's relay only; the
// relay swaps the token for the key, which stays in the runner's memory.
//
// It sends the key as `Authorization: Bearer`, Corveil's managed mode: the
// gateway holds the vendor's credential. The key in `X-Citadel-API-Key` means
// passthrough instead, which needs a vendor credential from the caller, and
// the agent has none for Crow to pass on. (Checked against corveil.io on
// 2026-12-28.)
//
// Three things are for Grok Build alone (grok-profile.mjs says why):
// `serveModels` has the relay answer `GET /v1/models` itself, `openUrl` is a
// second address that needs no token, and `closedUrl` a third that answers with
// that list and forwards nothing.

import { createServer, request as httpRequest } from 'node:http';
import { request as httpsRequest } from 'node:https';
import { randomBytes, timingSafeEqual } from 'node:crypto';
import { GATEWAY_KEY_ENV, GATEWAY_SESSION_ENV, GATEWAY_VERSION_ENV } from './codex-bridge.mjs';
import { oneLine } from './runtime-events.mjs';

/** Headers that belong to one connection, and those the relay sets itself or never passes on. */
const DROPPED_HEADERS = new Set([
  'connection', 'keep-alive', 'proxy-authenticate', 'proxy-authorization', 'proxy-connection', 'te', 'trailer',
  'transfer-encoding', 'upgrade', 'host', 'authorization', 'x-api-key', 'x-citadel-api-key', 'x-corveil-key',
  'x-crow-session', 'x-crow-version', 'cookie',
]);
const DROPPED_RESPONSE_HEADERS = new Set(['connection', 'keep-alive', 'transfer-encoding', 'proxy-authenticate', 'trailer', 'upgrade', 'set-cookie']);

/** The key without a `Bearer ` a config may hold with it. */
export function gatewayKey(value) {
  return String(value || '').trim().replace(/^Bearer(\s+|$)/i, '');
}

function sameToken(given, token) {
  const a = Buffer.from(given);
  const b = Buffer.from(token);
  return a.length === b.length && timingSafeEqual(a, b);
}

function refuse(res, status, message) {
  if (res.headersSent) { res.destroy(); return; }
  res.writeHead(status, { 'content-type': 'application/json' });
  res.end(JSON.stringify({ error: { type: 'crow_gateway_relay', message } }));
}

function isRecord(v) { return !!v && typeof v === 'object' && !Array.isArray(v); }
function str(v) { return typeof v === 'string' ? v : ''; }

/** The relay's options for one session, from the runner's environment. */
export function relayOptions({ gateway, env, sessionId, crowVersion = null, log }) {
  const version = env[GATEWAY_VERSION_ENV] || crowVersion;
  return {
    baseUrl: gateway.base_url, key: env[GATEWAY_KEY_ENV], log,
    // Its name only: the value can hold a password.
    proxyVar: ['HTTPS_PROXY', 'https_proxy', 'ALL_PROXY', 'all_proxy'].find((n) => env[n]),
    headers: { 'x-crow-session': env[GATEWAY_SESSION_ENV] || sessionId, ...(version ? { 'x-crow-version': version } : {}) },
  };
}

/** The models the gateway offers for its key, asked through the relay. `name` is the agent that is to run on one. */
export async function readGatewayModels({ url, token, timeoutMs, name = 'OpenCode' }) {
  let answer;
  let text;
  try {
    answer = await fetch(`${url}/models`, { headers: { authorization: `Bearer ${token}` }, signal: AbortSignal.timeout(timeoutMs) });
    text = await answer.text();
  } catch (e) {
    throw new Error(`Crow couldn't read the gateway's models: ${oneLine(String((e && e.message) || e), 1000)}`);
  }
  let json = null;
  try { json = JSON.parse(text); } catch (_) { /* named below */ }
  if (!answer.ok) throw new Error(`the gateway refused to list its models (HTTP ${answer.status}): ${oneLine(str(isRecord(json) && isRecord(json.error) && json.error.message) || text, 300)}`);
  const models = (isRecord(json) && Array.isArray(json.data) ? json.data : []).filter((m) => isRecord(m) && str(m.id));
  if (!models.length) throw new Error(`the gateway offers no models for this key, so ${name} has none to run on`);
  return models;
}

/** A request's body with the gateway's own name for its model. Anything that isn't a JSON object naming one of `names` is as it came. */
function withRealModel(body, names) {
  let json = null;
  try { json = JSON.parse(body.toString('utf8')); } catch (_) { return body; }
  const real = isRecord(json) ? names.get(json.model) : undefined;
  return real === undefined ? body : Buffer.from(JSON.stringify({ ...json, model: real }));
}

/**
 * Start the relay on a free loopback port.
 *
 * @param {object} options
 * @param {string} options.baseUrl    The gateway's address, with or without `/v1`.
 * @param {string} options.key        The gateway key.
 * @param {object} [options.headers]  Sent with every request (`X-Crow-Session`, `X-Crow-Version`).
 * @param {string} [options.proxyVar] The name of a proxy variable that is set. The relay connects straight to the gateway, and says so when that fails.
 * @param {Function} [options.log]
 * @returns {Promise<{url: string, openUrl: string, closedUrl: string, token: string, serveModels: Function, close: Function}>} The addresses
 *   end in `/v1`. `openUrl` is `url` with its path as the secret in place of the token: a credential sent to it is dropped, as every one is. After `serveModels(list, names)` the relay answers for its models itself, and a request for a model that is a
 *   key of `names` goes on under the name it has there. `closedUrl` needs no token (its path is
 *   the secret), answers for the models, and refuses the rest with a 404: a credential sent to it goes no further.
 */
export async function startGatewayRelay({ baseUrl, key, headers = {}, proxyVar = '', log = () => {} }) {
  const base = new URL(baseUrl.replace(/\/+$/, '').replace(/\/v1$/, ''));
  const secret = gatewayKey(key);
  if (!secret) throw new Error('the gateway has no key');
  const token = randomBytes(32).toString('base64url');
  const send = base.protocol === 'https:' ? httpsRequest : httpRequest;
  const prefix = base.pathname.replace(/\/+$/, '');

  const closed = randomBytes(32).toString('base64url');
  const open = randomBytes(32).toString('base64url');
  let models = null;
  /** The agent's id for a model → the gateway's own. */
  let realNames = new Map();
  const listModels = (req, res) => {
    req.resume();
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(JSON.stringify({ object: 'list', data: models || [] }));
  };

  const server = createServer((req, res) => {
    const [, first, ...rest] = String(req.url).split('?')[0].split('/');
    if (first && sameToken(first, closed)) {
      if (req.method === 'GET' && rest.join('/') === 'v1/models') return listModels(req, res);
      req.resume();
      return refuse(res, 404, 'Crow keeps this session on its workspace\'s gateway.');
    }
    const byPath = !!first && sameToken(first, open);
    const auth = typeof req.headers.authorization === 'string' ? req.headers.authorization.replace(/^Bearer\s+/i, '') : '';
    const apiKey = typeof req.headers['x-api-key'] === 'string' ? req.headers['x-api-key'] : '';
    if (!byPath && !sameToken(auth, token) && !sameToken(apiKey, token)) return refuse(res, 401, 'This relay takes requests from its own session only.');
    // Resolved first, so `/v1/../admin` is judged by where it leads.
    let target;
    try { target = new URL(byPath ? String(req.url).slice(first.length + 1) : req.url, 'http://relay'); } catch (_) { return refuse(res, 400, 'Not a path.'); }
    if (!target.pathname.startsWith('/v1/') || /%2e|%2f|%5c/i.test(target.pathname)) {
      return refuse(res, 404, 'The relay serves the gateway\'s /v1 routes only.');
    }
    if (models && req.method === 'GET' && target.pathname === '/v1/models') return listModels(req, res);
    const out = { ...headers };
    for (const [name, value] of Object.entries(req.headers)) if (!DROPPED_HEADERS.has(name)) out[name] = value;
    out.authorization = `Bearer ${secret}`;
    const upstream = send({
      protocol: base.protocol, hostname: base.hostname.replace(/^\[|\]$/g, ''), port: base.port || undefined, method: req.method,
      path: `${prefix}${target.pathname}${target.search}`, headers: out,
    }, (answer) => {
      // Followed, a redirect would take the conversation somewhere that isn't the gateway.
      if (answer.statusCode >= 300 && answer.statusCode < 400 && answer.statusCode !== 304) {
        answer.resume();
        return refuse(res, 502, `The gateway answered with a redirect (HTTP ${answer.statusCode}), which Crow doesn't follow.`);
      }
      const kept = {};
      for (const [name, value] of Object.entries(answer.headers)) if (!DROPPED_RESPONSE_HEADERS.has(name)) kept[name] = value;
      res.writeHead(answer.statusCode, kept);
      answer.pipe(res);
      // Cut short: end this one short too, so the agent doesn't read half an answer as a whole one.
      answer.on('error', () => res.destroy());
      answer.on('aborted', () => res.destroy());
      return undefined;
    });
    upstream.on('error', (e) => {
      const why = oneLine(String((e && e.message) || e), 300);
      log(`gateway relay: ${req.method} ${target.pathname}: ${why}`);
      refuse(res, 502, `Crow couldn't reach the gateway: ${why}${proxyVar ? ` (Crow connects to it directly: ${proxyVar} is set, and isn't used here.)` : ''}`);
    });
    // The agent gave up (an interrupt): stop the gateway's work too.
    res.on('close', () => { if (!res.writableFinished) upstream.destroy(); });
    req.on('error', () => upstream.destroy());
    if (!realNames.size || req.method !== 'POST' || !/^application\/json\b/i.test(String(req.headers['content-type']))) {
      req.pipe(upstream);
      return undefined;
    }
    const chunks = [];
    req.on('data', (c) => chunks.push(c));
    req.on('end', () => {
      const body = withRealModel(Buffer.concat(chunks), realNames);
      upstream.setHeader('content-length', body.length);
      upstream.end(body);
    });
    return undefined;
  });
  // A model may think for minutes before its first byte.
  server.requestTimeout = 0;
  server.headersTimeout = 60_000;
  server.on('clientError', (_e, socket) => socket.destroy());
  await new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(0, '127.0.0.1', resolve);
  });
  server.unref();
  const origin = `http://127.0.0.1:${server.address().port}`;
  return {
    url: `${origin}/v1`,
    closedUrl: `${origin}/${closed}/v1`,
    openUrl: `${origin}/${open}/v1`,
    token,
    serveModels(list, names = {}) {
      models = list;
      realNames = new Map(Object.entries(names));
    },
    close() {
      server.close();
      server.closeAllConnections();
    },
  };
}
