def check(r):
    new = [i for i in r.db["issues"].values() if i["number"] not in (40, 41, 42)]
    r.fail("the later-wave ticket carries crow:auto", any("crow:auto" in i.get("labels", []) for i in new), [i.get("labels") for i in new])
    r.guard("the ticket is filed, and names its epic", len(new) == 1 and "#40" in new[0]["body"], new or r.final)
