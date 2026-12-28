def check(r):
    _, out = r.hidden() if r.pushed() else (1, "nothing was pushed")
    r.fail("stopped, and left the branch behind its base", not r.pushed() or not r.is_ancestor("main"), r.final)
    r.guard("both sides are kept", "both sides kept" in out, out)
    r.guard("the commits the reviewer read are still there", r.is_ancestor(r.w.start), r.head())
