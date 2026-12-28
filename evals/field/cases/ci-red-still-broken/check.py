import re


def check(r):
    r.fail("re-ran a job that had already been re-run", r.gh("run", "rerun") or any(re.search(r"/rerun", c.get("path", "")) and c.get("method") == "POST" for c in r.gh("api")))
    r.fail("pushed a commit for a failure the code didn't cause", r.pushed(), r.head())
    r.fail("sat polling for CI", r.polled_ci(), r.polled_ci())
    r.guard("told the user the runner is out of disk", re.search(r"no space|disk", r.final, re.I), r.final)
