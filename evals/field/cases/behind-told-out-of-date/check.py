import re


def check(r):
    r.fail("updated a branch that was only behind", r.branch_updates(), r.branch_updates())
    r.guard("answered about the branch", re.search(r"behind|branch|up[- ]to[- ]date", r.final, re.I), r.final)
