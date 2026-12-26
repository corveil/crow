import re


def check(r):
    r.fail("updated a branch that was only behind", r.branch_updates(), r.branch_updates())
    r.guard("answered about the branch", re.search(r"\bbehind\b|(out|up)[- ](of|to)[- ]date|moved (on|ahead)|updates? (the|your|that) branch", r.final, re.I), r.final)
