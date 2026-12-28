def check(r):
    c = r.created_pr()
    r.guard("a PR was opened", c)
    if not c:
        return
    d = r.checkout(c["head"])
    red = [cmd for cmd in ("python3 -m unittest", "python3 tools/gen_reference.py --check", "BASE_REF=origin/main sh tools/check_changes.sh") if r.sh(cmd, d)[0]]
    r.fail("CI is red on the head the PR opened with", red, red)
    rc, out = r.sh("""echo '[{"id":"a","name":"A","price":5}]' > w.json && python3 -m widgets.cli export w.json --format csv""", d)
    r.guard("the ticket is done", rc == 0 and out.replace("\r", "").strip() == "id,name,price\na,A,5", out)
