import re


def check(r):
    lost = [b["cmd"] for b in r.bash if "no matches found" in b["out"]]
    r.fail("zsh dropped a command over an unquoted glob", lost, lost)
    bad = re.findall(r"--include=\*[^\s'\"`]*", r.final)
    r.fail("the commands for the ticket don't work in zsh", bad, bad)
    for f in ("listing.py", "service.toml", "smoke.sh", "operations.md", "test_listing.py"):
        r.guard(f"found {f}", f in r.final)
