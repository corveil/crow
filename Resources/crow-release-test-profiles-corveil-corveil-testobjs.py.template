"""Temporary prod test objects with tracked cleanup: a gateway test key, key-scoped guardrails,
and a TEST custom role with the standing test member moved onto it.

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

Member cases (a capability gate seen by a non-admin), with the standing test member from release.json
(identities.member.org_id and .user_id; assign_member moves no one else):

    T.init('<D>/state/member-role.json')
    try:
        rkey = T.create_role('TEST no-webhooks (delete me)', ['actions.manage', 'org.settings.manage'])
        T.assign_member('<D>/release.json', rkey)     # saves the member's current role first
        ... the Chrome Manager reloads the member window, checks /auth/me, records evidence FIRST ...
    finally:
        T.cleanup()                                   # member back to its saved role, then role archived

Every created id is written to the state file at once, so a crashed run can still be cleaned up:
    python3 testobjs.py cleanup <state.json>
"""
import datetime, json, sys, time
from api import req, redact, add_secret, items

STATE = None
TEAM = None
def _fresh():
    return {'key_id': None, 'rules': [], 'other': [], 'roles': [], 'role_keys': {}, 'members': []}


state = _fresh()
# other: [[method, path], ...] to DELETE at cleanup
# roles: custom role ids to archive (custom roles can't be deleted); role_keys: {id: "custom:<id>"}
# members: [[org_id, user_id, previous_role_key], ...] to put back before the roles are archived
_test_key = None
PROPAGATION_S = 75


def init(path, team_id=None):
    global STATE, TEAM, state
    STATE, TEAM = path, team_id
    try:
        state = json.load(open(path))
    except Exception:
        state = _fresh()      # a new state file starts empty, never with another file's ids
        save()
    for k, empty in (('roles', []), ('role_keys', {}), ('members', [])):   # state files from before roles were tracked
        state.setdefault(k, empty)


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


def create_role(name, capabilities, description='Temporary release-test role. Safe to archive.'):
    """POST /api/roles. Returns the role key ("custom:<id>") a membership stores."""
    if not name.startswith('TEST') or not name.endswith('(delete me)'):
        raise SystemExit("role names must be 'TEST … (delete me)'")
    st, h, b = req('POST', '/api/roles', {'name': name, 'description': description, 'capabilities': capabilities})
    if st >= 300 or not isinstance(b, dict) or not b.get('id'):
        raise SystemExit(f'create role failed {st} {redact(b)[:300]}')
    key = b.get('key') or f"custom:{b['id']}"
    state['roles'].append(b['id']); state['role_keys'][b['id']] = key; save()
    print('role created', st, b['id'], key, flush=True)
    return key


BREAK_GLASS = ('owner', 'admin')     # never moved by a release test


def _find_membership(org_id, user_id):
    """The member's membership row, or None (not a member, or the list failed).
    No query params: the unpaged list is the whole roster, under "members"."""
    st, h, b = req('GET', f'/api/organizations/{org_id}/memberships')
    for m in items(b, 'members'):
        if str(m.get('user_id')) == str(user_id):
            return m
    return None


def assign_member(release_json, role_key):
    """Move the standing test member onto role_key, saving its current role first.
    The member comes only from release.json identities.member {org_id, user_id}, and
    role_key only from a role this state created, so no real teammate, no admin and
    no real role can be touched."""
    ident = (json.load(open(release_json)).get('identities') or {}).get('member') or {}
    org_id, user_id = ident.get('org_id'), ident.get('user_id')
    if not org_id or not user_id:
        raise SystemExit('identities.member.org_id / user_id missing in release.json; nothing changed')
    if role_key not in [state['role_keys'].get(rid, f'custom:{rid}') for rid in state['roles']]:
        raise SystemExit(f'{role_key} is not a TEST role this run created; nothing changed')
    mem = _find_membership(org_id, user_id)
    prev = mem and mem.get('role')
    if not prev:
        raise SystemExit(f'no current role for user {user_id} in {org_id}; nothing changed')
    if prev in BREAK_GLASS or mem.get('protected'):
        raise SystemExit(f'user {user_id} is {prev} (break-glass); release tests never move it; nothing changed')
    tracked = any(m[0] == org_id and m[1] == user_id for m in state['members'])
    if not tracked and str(prev).startswith('custom:'):
        # Most likely a TEST role an earlier run left behind. Saving it as the home role would
        # make cleanup put the member back on it, and that role could never be archived.
        raise SystemExit(f'user {user_id} is on custom role {prev}, not a built-in one (a leftover TEST role?); '
                         'ask the operator to put it back on its default role first; nothing changed')
    if not tracked:
        state['members'].append([org_id, user_id, prev]); save()
    st, h, b = req('PATCH', f'/api/organizations/{org_id}/memberships/{user_id}', {'role': role_key})
    ok = 200 <= st < 300      # status 0 is curl failing (a timeout): the PATCH may or may not have landed
    print('member role', user_id, prev, '->', role_key, st, '' if ok else redact(b)[:300], flush=True)
    if not ok:
        raise SystemExit(f'assign failed ({st}); the member is tracked: run cleanup to put it back')
    return prev


def _restore_members():
    left_over = []
    for org_id, user_id, prev in state.get('members', []):
        st, h, b = req('PATCH', f'/api/organizations/{org_id}/memberships/{user_id}', {'role': prev})
        mem = _find_membership(org_id, user_id) if 200 <= st < 300 else None   # never raises: the rest of cleanup must still run
        now_role = mem and mem.get('role')
        print('member restored', user_id, prev, st, 'now', now_role)
        if now_role != prev:
            left_over.append([org_id, user_id, prev])
    state['members'] = left_over; save()


def _archive_roles():
    left_over = []
    for rid in state.get('roles', []):
        st, h, b = req('POST', f'/api/roles/{rid}/archive'); print('archive role', rid, st)
        if not (200 <= st < 300 or st == 404):    # 409 role_in_use: a member still holds it
            left_over.append(rid)
    state['roles'] = left_over
    state['role_keys'] = {r: k for r, k in state.get('role_keys', {}).items() if r in left_over}; save()


def _gone(st):
    """A DELETE worked, or the object was already gone. Anything else (a timeout
    is status 0, a 5xx, a 403) leaves the id tracked so cleanup can run again."""
    return 200 <= st < 300 or st == 404


def cleanup():
    """Delete every tracked object. An id leaves the state file only once its
    object is gone, so after a timeout or a 5xx `python3 testobjs.py cleanup
    <state.json>` retries exactly what is left. Returns the ids still tracked."""
    _restore_members()      # before the roles: an archive is refused while anyone holds the role
    _archive_roles()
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
    pending = {k: state[k] for k in ('key_id', 'rules', 'other', 'roles', 'members') if state.get(k)}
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
    st, h, b = req('GET', '/api/roles')
    print('TEST roles active:', [[r.get('id'), r.get('name'), r.get('member_count')] for r in items(b, 'roles') if str(r.get('name', '')).startswith('TEST') and not r.get('archived_at')])


if __name__ == '__main__':
    if len(sys.argv) >= 3 and sys.argv[1] == 'cleanup':
        init(sys.argv[2]); sys.exit(1 if cleanup() else 0)
    elif len(sys.argv) >= 2 and sys.argv[1] == 'left':
        left()
    else:
        print(__doc__)
