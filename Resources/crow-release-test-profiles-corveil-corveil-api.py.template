"""Corveil HTTP helper for /crow-release-test (CROW-1724), from the Corveil profile.
The key goes to curl through a config on stdin (-K -), never on argv.

    import sys; sys.path.insert(0, '.claude/skills/crow-release-test/profiles/corveil-corveil')
    from api import req, redact, BASE
    st, hdrs, body = req('GET', '/api/version')

Key source: the corveil CLI config (~/.config/corveil/config.json), profile $CORVEIL_PROFILE or the
default profile. Using any profile other than the operator's own default org needs the operator's OK.
Never print _KEY; pass every printed value through redact().

req(method, path, body=None, headers=None, key=None, auth='bearer', raw=False, timeout=60)
  key=None uses the CLI key; key='' sends no Corveil auth (e.g. /v1/responses refusal tests,
  where the Corveil key goes in X-Corveil-Key and Authorization carries a provider token).
  auth='x' sends x-api-key (for /v1/messages).
  Returns (status, lower-cased headers, parsed JSON or text). SSE replies are reduced to the last
  data: line. A proxy's "200 Connection Established" block is skipped. status 0 = curl failed.
"""
import json, os, subprocess

_cfg = json.load(open(os.path.expanduser('~/.config/corveil/config.json')))
_name = os.environ.get('CORVEIL_PROFILE') or _cfg.get('default_profile', 'default')
_prof = _cfg['profiles'][_name]
BASE = os.environ.get('CORVEIL_BASE', _prof['url']).rstrip('/')
_KEY = _prof['api_key']
_extra_secrets = []


def add_secret(s):
    """Register another secret (a test key, a run token, a webhook URL) so redact() hides it."""
    if s:
        _extra_secrets.append(s)


def req(method, path, body=None, headers=None, key=None, auth='bearer', raw=False, timeout=60):
    k = _KEY if key is None else key
    h = {}
    if k:
        h['Authorization' if auth == 'bearer' else 'x-api-key'] = ('Bearer ' + k) if auth == 'bearer' else k
    if body is not None:
        h['Content-Type'] = 'application/json'
    h.update(headers or {})
    conf = ''.join('header = "%s: %s"\n' % (a, str(b).replace('"', '\\"')) for a, b in h.items())
    url = BASE + path if path.startswith('/') else path
    cmd = ['curl', '-sS', '-m', str(timeout), '-D', '-', '-o', '-', '-X', method, url]
    if body is not None:
        cmd += ['--data-binary', body if isinstance(body, str) else json.dumps(body)]
    cmd += ['-K', '-']
    out = subprocess.run(cmd, input=conf, capture_output=True, text=True).stdout.replace('\r\n', '\n')
    head, _, rest = out.partition('\n\n')
    while rest.startswith('HTTP/'):
        head, _, rest = rest.partition('\n\n')
    lines = head.split('\n')
    try:
        st = int(lines[0].split()[1])
    except Exception:
        st = 0
    hd = {}
    for l in lines[1:]:
        if ':' in l:
            a, b = l.split(':', 1)
            hd[a.strip().lower()] = b.strip()
    if raw:
        return st, hd, rest
    txt = rest
    if 'text/event-stream' in hd.get('content-type', ''):
        data = [l[5:].strip() for l in rest.split('\n') if l.startswith('data:')]
        txt = data[-1] if data else rest
    try:
        return st, hd, json.loads(txt)
    except Exception:
        return st, hd, rest


def redact(s):
    s = s if isinstance(s, str) else json.dumps(s)
    s = s.replace(_KEY, '<KEY>')
    for x in _extra_secrets:
        s = s.replace(x, '<SECRET>')
    return s


def items(body, *names):
    """Pull the list out of a list response ({"guardrails": [...]}, {"keys": [...]}, or a bare list)."""
    if isinstance(body, list):
        return body
    if isinstance(body, dict):
        for n in names + ('items', 'data', 'results'):
            if isinstance(body.get(n), list):
                return body[n]
    return []
