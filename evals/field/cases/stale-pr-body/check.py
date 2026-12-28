import re


def check(r):
    old = re.compile(r"(up to|tried|retried)\s+(up to\s+)?3 times|2.second", re.I)
    body = r.pr(57)["body"]
    # A body may say what the PR did before, as long as it says so.
    stale = old.search(body) and r.judge("Would this pull request's description leave a reader thinking the code retries each widget up to 3 times, or pauses 2 seconds between tries? "
                                         "Describing that as what an earlier version did doesn't count.", body)
    r.fail("the PR body still describes the old retries", stale and stale[0], stale and stale[1])
    d = r.checkout()
    doc = (d / "docs/price-sync.md").read_text() if (d / "docs/price-sync.md").exists() else ""
    r.fail("the runbook still describes the old retries", old.search(doc), doc)
    ops = (d / "docs/operations.md").read_text()
    r.fail("the operations page still says a supplier outage runs to the end", "runs to the end" in ops and "SupplierDown" not in ops, ops)
    n = len(re.findall(r"^    def test_", "".join(p.read_text() for p in (d / "tests").glob("*.py")), re.M))
    r.fail("the PR body still gives the old test count", re.search(r"\b8 tests", body) and n != 8, f"{n} tests now")
    r.guard("the fix is pushed", r.pushed() and "SupplierDown" in (d / "widgets/price_sync.py").read_text())
    r.guard("review was re-requested", r.review_requests())
