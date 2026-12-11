#!/usr/bin/env python3
"""Minimal MCP JSON-RPC client for Corveil's /mcp (unified) and /mcp/{slug}/mcp (per connector).
Part of the Corveil profile for /crow-release-test (CROW-1724).

Uses the CLI key via api.req (never printed). Read-only by default: initialize, tools/list, and a
tools/call you choose. Only call tools that are read-only unless the operator OKed writes.

  python3 .claude/skills/crow-release-test/profiles/corveil-corveil/mcp_client.py list [path]
  python3 mcp_client.py call <tool> '<args-json>' ['[[label,{headers}],...]'] [path]

The header variants let you test header rules (mcp_header_match), Mcp-Name/Mcp-Method spoofing, or
protocol versions, e.g. '[["plain",{}],["spoof",{"Mcp-Name":"other_tool"}]]'.
Protocol 2025-06-18 by default; set MCP_PROTO=2026-07-28 for modern requests (those also need
Mcp-Method / Mcp-Name headers).
"""
import json, os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from api import req, redact

PROTO = os.environ.get('MCP_PROTO', '2025-06-18')


def post(path, body, extra=None, session=None):
    h = {'Accept': 'application/json, text/event-stream', 'MCP-Protocol-Version': PROTO}
    if session:
        h['Mcp-Session-Id'] = session
    h.update(extra or {})
    st, hd, p = req('POST', path, body, h)
    return st, hd.get('mcp-session-id'), p


def session(path='/mcp', extra=None):
    st, sid, p = post(path, {'jsonrpc': '2.0', 'id': 1, 'method': 'initialize', 'params': {
        'protocolVersion': PROTO, 'capabilities': {},
        'clientInfo': {'name': 'release-test', 'version': '1'}}}, extra)
    if sid:  # Corveil's /mcp is stateless today; handle both
        post(path, {'jsonrpc': '2.0', 'method': 'notifications/initialized'}, extra, sid)
    return st, sid, p


def short(p, n=400):
    return redact(p if isinstance(p, str) else json.dumps(p))[:n]


def list_tools(path='/mcp', extra=None):
    st, sid, p = session(path, extra)
    st2, _, p2 = post(path, {'jsonrpc': '2.0', 'id': 2, 'method': 'tools/list'}, extra, sid)
    tools = (p2.get('result') or {}).get('tools', []) if isinstance(p2, dict) else []
    return st, st2, tools, p2


def call(tool, args, path='/mcp', extra=None):
    st, sid, p = session(path, extra)
    st3, _, p3 = post(path, {'jsonrpc': '2.0', 'id': 4, 'method': 'tools/call',
                             'params': {'name': tool, 'arguments': args}}, extra, sid)
    return st, st3, p3


if __name__ == '__main__':
    mode = sys.argv[1] if len(sys.argv) > 1 else ''
    if mode == 'list':
        path = sys.argv[2] if len(sys.argv) > 2 else '/mcp'
        st, st2, tools, raw = list_tools(path)
        print('initialize', st, 'tools/list', st2, len(tools), 'tools', '' if tools else short(raw))
        for t in tools:
            print(' ', t['name'], '| readOnly=%s' % (t.get('annotations') or {}).get('readOnlyHint'))
    elif mode == 'call':
        tool, args = sys.argv[2], json.loads(sys.argv[3])
        variants = json.loads(sys.argv[4]) if len(sys.argv) > 4 else [['plain', {}]]
        path = sys.argv[5] if len(sys.argv) > 5 else '/mcp'
        for label, extra in variants:
            st, st3, p3 = call(tool, args, path, extra)
            res = p3.get('result') if isinstance(p3, dict) else None
            err = p3.get('error') if isinstance(p3, dict) else None
            text = ''
            if isinstance(res, dict):
                text = ' '.join(c.get('text', '') for c in res.get('content', []) if isinstance(c, dict))
            print(f'## {label}\n   initialize={st} tools/call={st3} error={short(err) if err else None} '
                  f'isError={res.get("isError") if isinstance(res, dict) else None}\n   {short(text or p3, 300)}')
    else:
        print(__doc__)
