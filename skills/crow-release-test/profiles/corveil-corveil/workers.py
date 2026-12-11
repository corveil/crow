"""Drive Corveil worker runs by hand, to test grants, dry runs, documents and write-backs deterministically.

Trigger an action, then claim the run that trigger created (found by diffing the action's run
ids before and after) within ~0.2 s, before the worker fleet does. After that you
hold the run token and act as the worker. Run tokens are secrets: they are saved to files under the
state dir and never printed. The `corveil worker-run ...` CLI verbs need this run token; a normal
API key gets 401.

    import sys; sys.path.insert(0, '.claude/skills/crow-release-test/profiles/corveil-corveil')
    import workers as W
    W.init(state_dir='<D>/state/workers', cli='<D>/cli/corveil-darwin-arm64', worker_id='release-test-1')
    run = W.run_and_claim(action_id, worker_def_id)   # claims only the run this trigger creates
    W.mcp(run['id'], 'corveil', 'ontology_search', {...})
    W.complete(run['id'], 'title', 'content')

Only with the operator's OK for prod writes: actions you create must be throwaway
(`channel_type none`, a trivial prompt, named `TEST … (delete me)`), tracked with track(), and
deleted only AFTER you have read and recorded the run's result (deleting an action cascades its runs).
"""
import json, os, subprocess, time
from api import req, redact, add_secret

D = CLI = None
WID = 'release-test-1'


def init(state_dir, cli=None, worker_id=None):
    global D, CLI, WID
    D, CLI = state_dir, cli
    WID = worker_id or WID
    os.makedirs(D, exist_ok=True)


def _state_path():
    return os.path.join(D, 'state.json')


def state():
    try:
        return json.load(open(_state_path()))
    except Exception:
        return {}


def track(kind, id_):
    s = state(); s.setdefault(kind, [])
    if id_ not in s[kind]:
        s[kind].append(id_)
    json.dump(s, open(_state_path(), 'w'), indent=1)


def cli(*args):
    """Run the release's corveil CLI. Check `<verb> --help` before using a flag; never guess one."""
    p = subprocess.run([CLI] + list(args), capture_output=True, text=True)
    out = p.stdout.strip()
    try:
        return p.returncode, json.loads(out)
    except Exception:
        return p.returncode, (out + '\n' + p.stderr.strip()).strip()


def pj(x, n=3000):
    print(redact(json.dumps(x, indent=1) if not isinstance(x, str) else x)[:n])


def _save_tok(c):
    add_secret(c['run_token'])
    json.dump({'t': c['run_token']}, open(os.path.join(D, 'tok_' + c['id'] + '.json'), 'w'))


def tok(run_id):
    t = json.load(open(os.path.join(D, 'tok_' + run_id + '.json')))['t']
    add_secret(t)
    return t


def _action_run_ids(action_id):
    """The ids of this action's runs, newest first (GET /api/actions/{id}/runs, max 100)."""
    st, _, b = req('GET', f'/api/actions/{action_id}/runs?limit=100')
    if st != 200 or not isinstance(b, dict):
        return None
    return [r.get('id') for r in b.get('runs') or [] if r.get('id')]


def run_and_claim(action_id, def_id, timeout=60):
    """Trigger the action and claim the run that trigger created, and only that one.

    POST /api/actions/{id}/run answers {"status": "accepted"} with no run id, and
    the claimable list carries no action id. So the action's run ids are read
    before the trigger, and the one new id after it is the run to claim. Any
    other run of the same worker definition (a live action's, a teammate's) is
    never touched. Returns None, claiming nothing, when the new run can't be
    told apart (none, or more than one) or the fleet claimed it first."""
    before = _action_run_ids(action_id)
    if before is None:
        print('could not list the action\'s runs; not triggering')
        return None
    st, _, b = req('POST', f'/api/actions/{action_id}/run')
    print('run ->', st, redact(b)[:200])
    if st >= 300:
        return None
    t0 = time.time()
    new = []
    while time.time() - t0 < timeout:
        now_ids = _action_run_ids(action_id) or []
        new = [i for i in now_ids if i not in before]
        if new:
            break
        time.sleep(0.1)
    if len(new) != 1:
        print('expected one new run of this action, saw', new, '; claiming nothing')
        return None
    run_id = new[0]
    st2, _, c = req('POST', f'/api/worker-runs/{run_id}/claim', {'worker_id': WID, 'lease_seconds': 1800})
    print('claim', run_id, st2, round(time.time() - t0, 1), 's')
    if st2 != 200 or not isinstance(c, dict) or not c.get('run_token'):
        print('could not claim it (the fleet probably claimed it first)')
        return None
    _save_tok(c)
    c.pop('run_token', None)
    if c.get('id') not in (None, run_id) or c.get('worker_def_id') not in (None, def_id):
        print('claimed run', c.get('id'), 'is not the run this trigger made; check it by hand')
    return c


def mcp(run_id, server, tool, args, validate=False):
    body = {'worker_id': WID, 'server': server, 'tool': tool, 'args': args}
    if validate:
        body['validate'] = True
    return req('POST', f'/api/worker-runs/{run_id}/mcp/call', body, key=tok(run_id))


def complete(run_id, title, content, **kw):
    body = {'worker_id': WID, 'title': title, 'content': content}; body.update(kw)
    return req('POST', f'/api/worker-runs/{run_id}/complete', body, key=tok(run_id))


def doc(run_id, fmt, filename, content, title=None, worker=None):
    body = {'format': fmt, 'filename': filename, 'content': content}
    if title:
        body['title'] = title
    return req('POST', f'/api/worker-runs/{run_id}/documents?worker_id={worker or WID}', body, key=tok(run_id))
