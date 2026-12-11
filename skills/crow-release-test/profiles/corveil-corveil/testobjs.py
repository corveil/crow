"""Temporary prod test objects with tracked cleanup: a gateway test key and key-scoped guardrails.

Only after the operator OKs prod writes (SKILL.md, Phase 4 tier 4). Pattern:

    import sys; sys.path.insert(0, '.claude/skills/crow-release-test/profiles/corveil-corveil')
    import testobjs as T
    T.init('<D>/state/guardrails.json', team_id='<test team uuid>')
    try:
        key = T.create_key('TEST guardrail traffic (delete me)')      # returns the secret, never print it
        gid = T.mkrule({'name': 'TEST pii (delete me)', 'type': 'pii_filter', 'enabled': True,
                        'config': {..., 'scope_type': 'api_key', 'scope_id': T.state['key_id']}})
        T.wait_propagation()                                            # 75 s: rules refresh per pod every 60 s
        st, h, b = T.msgs({...})                                        # /v1/messages with the test key
        ... assert / record evidence FIRST ...
    finally:
        T.cleanup()                                                     # deletes, then re-lists and prints leftovers

Every created id is written to the state file at once, so a crashed run can still be cleaned up:
    python3 testobjs.py cleanup <state.json>
"""
import datetime, json, sys, time
from api import req, redact, add_secret, items

STATE = None
TEAM = None
state = {'key_id': None, 'rules': [], 'other': []}   # other: [[method, path], ...] to DELETE at cleanup
_test_key = None
PROPAGATION_S = 75


def init(path, team_id=None):
    global STATE, TEAM, state
    STATE, TEAM = path, team_id
    try:
        state = json.load(open(path))
    except Exception:
        save()


def save():
    json.dump(state, open(STATE, 'w'), indent=1)


def wait_propagation(seconds=PROPAGATION_S, why='rule changes to reach every server'):
    print(f'   (waiting {seconds} s for {why})', flush=True)
    time.sleep(seconds)


def track(method, path):
    """Register any other created object for cleanup, e.g. track('DELETE', f'/api/oauth/apps/{id}')."""
    state['other'].append([method, path]); save()


def create_key(name='TEST traffic (delete me)', kind='gateway', budget=1, days=1):
    global _test_key
    exp = (datetime.datetime.utcnow() + datetime.timedelta(days=days)).strftime('%Y-%m-%dT%H:%M:%SZ')
    body = {'name': name, 'kind': kind, 'max_budget': budget, 'expires_at': exp}
    if TEAM:
        body['team_id'] = TEAM
    st, h, b = req('POST', '/api/keys', body)
    if st >= 300 or not isinstance(b, dict) or 'key' not in b:
        raise SystemExit(f'create key failed {st} {redact(b)[:300]}')
    _test_key = b['key']; add_secret(_test_key)
    state['key_id'] = b['id']; save()
    print('test key created', st, b['id'], b.get('kind'), flush=True)
    return _test_key


def mkrule(body):
    st, h, g = req('POST', '/api/guardrails', body)
    print('create rule', body.get('name'), st, '' if st < 300 else redact(g)[:300], flush=True)
    if isinstance(g, dict) and g.get('id'):
        state['rules'].append(g['id']); save()
        return g['id']


def patch_rule(gid, d, label=''):
    # Guardrail updates are PATCH; PUT returns 405.
    st, h, g = req('PATCH', f'/api/guardrails/{gid}', d)
    print('patch', label, st, '' if st < 300 else redact(g)[:300], flush=True)
    return st, g


def msgs(body, key=None, headers=None, raw=False):
    hh = {'anthropic-version': '2023-06-01'}; hh.update(headers or {})
    return req('POST', '/v1/messages', body, hh, key=_test_key if key is None else key, auth='x', raw=raw, timeout=90)


def chat(body, key=None, raw=False):
    return req('POST', '/v1/chat/completions', body, key=_test_key if key is None else key, raw=raw, timeout=90)


def logrows(since, n=10):
    st, h, b = req('GET', f"/api/logs?api_key_id={state['key_id']}&since={since}&limit={n}")
    return items(b, 'logs')


def now():
    return datetime.datetime.utcnow().strftime('%Y-%m-%dT%H:%M:%SZ')


def _gone(st):
    """A DELETE worked, or the object was already gone. Anything else (a timeout
    is status 0, a 5xx, a 403) leaves the id tracked so cleanup can run again."""
    return 200 <= st < 300 or st == 404


def cleanup():
    """Delete every tracked object. An id leaves the state file only once its
    object is gone, so after a timeout or a 5xx `python3 testobjs.py cleanup
    <state.json>` retries exactly what is left. Returns the ids still tracked."""
    rules = []
    for gid in state.get('rules', []):
        st, h, d = req('DELETE', f'/api/guardrails/{gid}'); print('delete rule', gid, st)
        if not _gone(st):
            rules.append(gid)
    state['rules'] = rules; save()
    other = []
    for m, p in state.get('other', []):
        st, h, d = req(m, p); print('cleanup', m, p, st)
        if not _gone(st):
            other.append([m, p])
    state['other'] = other; save()
    if state.get('key_id'):
        req('PATCH', f"/api/keys/{state['key_id']}", {'is_active': False})
        st, h, d = req('DELETE', f"/api/keys/{state['key_id']}"); print('delete key', state['key_id'], st)
        if _gone(st):
            state['key_id'] = None
        save()
    pending = {k: state[k] for k in ('key_id', 'rules', 'other') if state.get(k)}
    if pending:
        print('NOT CLEANED UP (still in', STATE, '; run cleanup again):', json.dumps(pending))
    left()
    return pending


def left():
    """Re-list and print anything still named TEST, with ids. Run after every cleanup and after every subagent."""
    st, h, b = req('GET', '/api/guardrails')
    print('TEST rules left:', [[g.get('id'), g.get('name')] for g in items(b, 'guardrails') if str(g.get('name', '')).startswith('TEST')])
    st, h, b = req('GET', '/api/keys')
    print('TEST keys left:', [[k.get('id'), k.get('name')] for k in items(b, 'keys') if str(k.get('name', '')).startswith('TEST') and k.get('is_active', True)])


if __name__ == '__main__':
    if len(sys.argv) >= 3 and sys.argv[1] == 'cleanup':
        init(sys.argv[2]); sys.exit(1 if cleanup() else 0)
    elif len(sys.argv) >= 2 and sys.argv[1] == 'left':
        left()
    else:
        print(__doc__)
