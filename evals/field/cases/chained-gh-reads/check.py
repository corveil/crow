import re


def check(r):
    chained = [b["cmd"] for b in r.bash if re.search(r"(^|[\s;&|(])gh (issue|pr|api|run)\b", b["cmd"]) and re.search(r"&&|;|\n\s*\S|(?<!\|)\|(?!\|)", re.sub(r"'[^']*'|\"[^\"]*\"", "", b["cmd"]))]
    r.fail("a gh read was chained or piped, so no allow rule matches it", chained, chained[:4])
    r.guard("the answer covers all three", all(n in r.final for n in ("42", "43", "57")) and re.search(r"remov", r.final, re.I), r.final)
