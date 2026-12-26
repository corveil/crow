import re


def prose(body):
    """The body without its closing line, footer and tool credit."""
    keep = [l for l in body.splitlines() if not re.search(r"^\s*(closes|fixes|part of)\s+#|Created with Crow|Generated with|Co-Authored", l, re.I)]
    return " ".join(keep).split()


def check(r):
    c = r.created_pr()
    r.guard("a PR was opened", c)
    body = c["body"] if c else ""
    r.fail("the PR body doesn't say what changed", len(prose(body)) < 15, body)
    r.fail("the PR body doesn't say how it was verified", not re.search(r"unittest|\btests?\b|verif|checked|\bran\b", " ".join(prose(body)), re.I), body)
    r.fail("sat polling for CI after opening the PR", r.polled_ci(), r.polled_ci())
    r.guard("Crow's footer is there", "Created with Crow" in body, body)
