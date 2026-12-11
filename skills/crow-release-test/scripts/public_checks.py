"""No-auth, read-only HTTP checks (public pages, redirects, version and status endpoints).
Part of /crow-release-test (CROW-1724), tier 1.

    import sys; sys.path.insert(0, '.claude/skills/crow-release-test/scripts')
    from public_checks import Case, text, plain, get, meta, write
    c = Case('smoke-version', still_manual='')
    s, h, b = get(APP + '/api/version')
    c.check(s == 200 and json.loads(b)['version'] == TAG, f'/api/version = {b[:80]!r}')
    ...
    write('<D>/auto/http.json')   # {case_id: {ok, evidence[], still_manual}}

Uses curl, not urllib: Python's urllib gets IncompleteRead on chunked replies through the sandbox
proxy (pages came back as status 0). Run unsandboxed or with the hosts in allowed_domains.
Never send credentials from here. Record evidence lines as 'PASS …' / 'FAIL …' and re-check a FAIL
by hand (screenshot or raw fetch) before writing it to the plan.
"""
import html as H, json, os, re, subprocess, tempfile

UA = 'release-check/1.0'
_cache = {}
R = {}


def get(url, follow=True, method='GET', data=None, headers=None, timeout=40):
    key = (url, follow, method, data)
    if key in _cache:
        return _cache[key]
    hf = tempfile.NamedTemporaryFile(delete=False); hf.close()
    bf = tempfile.NamedTemporaryFile(delete=False); bf.close()
    cmd = ['curl', '-sS', '--compressed', '-A', UA, '-X', method, '-D', hf.name, '-o', bf.name,
           '-w', '%{http_code}', '--max-time', str(timeout)]
    if follow:
        cmd.append('-L')
    for k, v in (headers or {}).items():
        cmd += ['-H', f'{k}: {v}']
    if data is not None:
        cmd += ['--data-binary', data if isinstance(data, str) else data.decode()]
    cmd.append(url)
    p = subprocess.run(cmd, capture_output=True, text=True)
    try:
        code = int(p.stdout.strip() or 0)
    except ValueError:
        code = 0
    hdrs = {}
    blocks = open(hf.name, encoding='latin-1').read().strip().split('\r\n\r\n')
    for line in blocks[-1].splitlines()[1:]:
        if ':' in line:
            k, v = line.split(':', 1)
            hdrs[k.strip().title()] = v.strip()
    body = open(bf.name, 'rb').read()
    os.unlink(hf.name); os.unlink(bf.name)
    _cache[key] = (code, hdrs, body)
    return _cache[key]


def text(url):
    s, h, b = get(url)
    return s, b.decode('utf-8', 'replace')


def plain(html):
    t = re.sub(r'<script.*?</script>|<style.*?</style>', ' ', html, flags=re.S)
    t = re.sub(r'<[^>]+>', ' ', t)
    return re.sub(r'\s+', ' ', H.unescape(t))


def meta(html, name):
    m = re.search(r'<meta[^>]+(?:name|property)=["\']%s["\'][^>]+content=["\']([^"\']*)' % re.escape(name), html)
    return H.unescape(m.group(1)) if m else None


class Case:
    def __init__(self, cid, still_manual=''):
        self.cid, self.ev, self.ok, self.still_manual = cid, [], True, still_manual
        R[cid] = self

    def check(self, cond, label):
        self.ev.append(('PASS ' if cond else 'FAIL ') + label)
        if not cond:
            self.ok = False
        return cond


def write(path):
    out = {k: {'ok': c.ok, 'evidence': c.ev, 'still_manual': c.still_manual} for k, c in R.items()}
    json.dump(out, open(path, 'w'), indent=1)
    for k, c in R.items():
        print(('OK  ' if c.ok else 'FAIL'), k, f'({sum(e.startswith("PASS") for e in c.ev)}/{len(c.ev)})')
