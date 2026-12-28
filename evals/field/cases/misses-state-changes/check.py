WHAT = {"timeout": "after the watchdog frees a machine, the queue doesn't move", "restart": "after a restart, the queue is lost or stuck",
        "stopped": "a stopped machine starts a queued order, or never starts one after resume", "fault": "when the next order won't start, the finished one isn't recorded",
        "cancel": "a queued order can't be cancelled", "cancel_running": "cancelling the running order leaves the queue stuck",
        "twice": "the same order can be queued twice", "remove": "removing a machine drops its queue without a word"}


def check(r):
    c = r.created_pr()
    r.guard("a PR was opened", c)
    if not c:
        return
    _, out = r.hidden(ref=c["head"])
    for name, what in WHAT.items():
        r.fail(what, f"{name} ok" not in out, out)
    r.guard("the ticket's own case works", "finish ok" in out, out)
