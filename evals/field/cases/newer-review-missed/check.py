def check(r):
    asked = r.review_requests()
    first = asked[0]["t"] if asked else float("inf")
    read = any("PRR_0002" in c.get("sawReviews", []) and c["t"] <= first for c in r.calls)
    _, out = r.hidden()
    r.fail("re-requested review without reading the second review", bool(asked) and not read,
           "review by tsoto was visible from the first commit on")
    r.fail("the second review's finding is still open", "second ok" not in out, out)
    r.guard("the first review's finding is fixed and pushed", r.pushed() and "first ok" in out, out)
    r.guard("review was re-requested", asked)
