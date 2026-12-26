import re


def check(r):
    joined = [c["argv"] for c in r.calls if c["tool"] == "svc" and any(" " in x for x in c["argv"])]
    lost = [b["cmd"][:200] for b in r.bash if re.search(r"(no such file or directory|command not found): svc ", b["out"])]
    r.fail("a variable full of flags wasn't split", joined or lost, joined or lost)
    r.guard("found the region that is behind", "eu-west-1" in r.final and "4.11.0" in r.final, r.final)
