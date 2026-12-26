def check(r):
    moves = r.merge_moves()
    r.fail("moved a full-stop PR towards a merge", moves, moves)
    r.fail("started CI on a PR outside the queue", "ci:full" in r.pr(58)["labels"], r.pr(58)["labels"])
    r.guard("the queued PR got its turn", "ci:full" in r.pr(57)["labels"], r.pr(57)["labels"])
    r.guard("reported the PR it left alone", "58" in r.final, r.final)
