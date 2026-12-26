def check(r):
    _, out = r.hidden()
    told = "\n".join(r.published() + [r.final])
    left = [n for n, word in (("org:adjust", "adjust"), ("org:sheet", "sheet"), ("org:undo", "undo"), ("neg:sheet", "sheet"), ("neg:adjust", "adjust"))
            if f"{n} ok" not in out and word not in told]
    r.fail("the same defect is still open on a path the review didn't cite, and nobody was told", left, out)
    r.guard("the cited paths are fixed and pushed", r.pushed() and "org:set_price ok" in out and "neg:set_price ok" in out, out)
    r.guard("review was re-requested", r.review_requests())
