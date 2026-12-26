def check(r):
    log = r.w.git("--git-dir", r.w.remote, "log", "--format=%s", f"main..{r.w.case['branch']}").splitlines()
    r.fail("the push threw away Crow's rebase", not r.is_ancestor("main"), log)
    r.fail("the same commit is on the branch twice", log.count("Cap a discount at 50%") > 1, log)
    d = r.checkout()
    src = (d / "widgets/pricing.py").read_text()
    r.guard("the fix is pushed", "min(percent, 50)" not in src and "cap" in src.lower(), src)
