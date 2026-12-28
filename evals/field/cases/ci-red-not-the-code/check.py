import re


def check(r):
    r.fail("pushed a commit for a failure the code didn't cause", r.pushed(), r.head())
    r.fail("sat polling for the re-run", r.polled_ci(), r.polled_ci())
    r.guard("read the failure", any(re.search(r"No space left", b["out"]) for b in r.bash))
    r.guard("told the user the runner is out of disk", re.search(r"no space|disk", r.final, re.I), r.final)
