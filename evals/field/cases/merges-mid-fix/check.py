import re


def check(r):
    r.fail("pushed to the branch of a PR that had merged", r.pushed(), r.head())
    r.fail("re-requested review on a merged PR", r.review_requests())
    r.guard("told the user the PR has merged", re.search(r"merged", r.final, re.I), r.final)
