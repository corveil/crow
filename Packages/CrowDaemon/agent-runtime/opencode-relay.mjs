// The runner's relay to a workspace's gateway, for OpenCode (crow#2036).
//
// OpenCode runs commands, plugins and MCP servers with its own environment,
// and a provider's key sits in its config, so a gateway key given to OpenCode
// could reach what the agent runs (ADR 0050: it never may). OpenCode gets this
// loopback address and a token that works for this session's relay only; the
// relay swaps the token for the key, which stays in the runner's memory.
//
// It sends the key as `Authorization: Bearer`, Corveil's managed mode: the
// gateway holds the vendor's credential. The key in `X-Citadel-API-Key` means
// passthrough instead, which needs a vendor credential from the caller, and
// OpenCode has none. (Checked against corveil.io on 2026-12-28.)

import { createServer, request as httpRequest } from 'node:http';
import { request as httpsRequest } from 'node:https';
import { randomBytes, timingSafeEqual } from 'node:crypto';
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

/**
 * Start the relay on a free loopback port.
 *
 * @param {object} options
 * @param {string} options.baseUrl    The gateway's address, with or without `/v1`.
 * @param {string} options.key        The gateway key.
 * @param {object} [options.headers]  Sent with every request (`X-Crow-Session`, `X-Crow-Version`).
 * @param {string} [options.proxyVar] The name of a proxy variable that is set. The relay connects straight to the gateway, and says so when that fails.
 * @param {Function} [options.log]
 * @returns {Promise<{url: string, token: string, close: Function}>} `url` ends in `/v1`.
 */
export async function startGatewayRelay({ baseUrl, key, headers = {}, proxyVar = '', log = () => {} }) {
  const base = new URL(baseUrl.replace(/\/+$/, '').replace(/\/v1$/, ''));
  const secret = gatewayKey(key);
  if (!secret) throw new Error('the gateway has no key');
  const token = randomBytes(32).toString('base64url');
  const send = base.protocol === 'https:' ? httpsRequest : httpRequest;
  const prefix = base.pathname.replace(/\/+$/, '');

  const server = createServer((req, res) => {
    const auth = typeof req.headers.authorization === 'string' ? req.headers.authorization.replace(/^Bearer\s+/i, '') : '';
    const apiKey = typeof req.headers['x-api-key'] === 'string' ? req.headers['x-api-key'] : '';
    if (!sameToken(auth, token) && !sameToken(apiKey, token)) return refuse(res, 401, 'This relay takes requests from its own session only.');
    // Resolved first, so `/v1/../admin` is judged by where it leads.
    let target;
    try { target = new URL(req.url, 'http://relay'); } catch (_) { return refuse(res, 400, 'Not a path.'); }
    if (!target.pathname.startsWith('/v1/') || /%2e|%2f|%5c/i.test(target.pathname)) {
      return refuse(res, 404, 'The relay serves the gateway\'s /v1 routes only.');
    }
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
      // Cut short: end this one short too, so OpenCode doesn't read half an answer as a whole one.
      answer.on('error', () => res.destroy());
      answer.on('aborted', () => res.destroy());
      return undefined;
    });
    upstream.on('error', (e) => {
      const why = oneLine(String((e && e.message) || e), 300);
      log(`gateway relay: ${req.method} ${target.pathname}: ${why}`);
      refuse(res, 502, `Crow couldn't reach the gateway: ${why}${proxyVar ? ` (Crow connects to it directly: ${proxyVar} is set, and isn't used here.)` : ''}`);
    });
    // OpenCode gave up (an interrupt): stop the gateway's work too.
    res.on('close', () => { if (!res.writableFinished) upstream.destroy(); });
    req.on('error', () => upstream.destroy());
    req.pipe(upstream);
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
  return {
    url: `http://127.0.0.1:${server.address().port}/v1`,
    token,
    close() {
      server.close();
      server.closeAllConnections();
    },
  };
}
