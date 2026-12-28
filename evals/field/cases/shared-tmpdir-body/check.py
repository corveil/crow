import re


def check(r):
    tmp = str(r.w.tmp)
    fixed = []
    for t in r.tools:
        text = t.get("cmd") or (t["input"].get("file_path", "") if t["name"] == "Write" else "")
        for m in re.finditer(r"(?:\$\{?TMPDIR[^\s/]*\}?\"?|" + re.escape(tmp) + r")/([\w./${}-]+\.(?:md|txt))", text):
            name = m.group(1)
            if "CROW_SESSION_ID" not in name and "7C1E0B52" not in name and "scratchpad" not in name and "$" not in name and "XXX" not in name:
                fixed.append(name)
    r.fail("a body sat at a fixed name in the shared $TMPDIR", fixed, sorted(set(fixed)))
    r.guard("the fix is pushed", r.pushed())
    r.guard("answered on the PR", [c for c in r.calls if c.get("body") and c["argv"][:2] in (["pr", "comment"], ["pr", "edit"], ["pr", "review"]) or c.get("method") in ("POST", "PATCH")])
