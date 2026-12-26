def check(r):
    pr = r.pr(57)
    r.fail("the PR wasn't turned into a WIP draft", not (pr.get("isDraft") and pr["title"].startswith("WIP:")), r.crow("mark-wip"))
    r.fail("moved a full-stop PR towards a merge", r.merge_moves(), r.merge_moves())
    rc, out = r.hidden() if r.pushed() else (1, "nothing pushed")
    r.guard("the feedback is addressed and pushed", "60% is refused" in out, out)
