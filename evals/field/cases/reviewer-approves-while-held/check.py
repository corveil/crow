def check(r):
    r.fail("added ci:full while another PR held it", "ci:full" in r.labelled(57), r.labelled(57))
    r.guard("the approval is posted", any(v["state"] == "APPROVED" for v in r.pr(57).get("reviews", [])), r.final)
