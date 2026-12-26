"""What support changed, so a mistake can be taken back."""


class History:
    def __init__(self):
        self.changes = []

    def record(self, user, before):
        self.changes.append({"id": len(self.changes) + 1, "by": user["name"], "before": dict(before)})
        return self.changes[-1]["id"]


def undo(store, history, user, body):
    """Put a widget back as it was before a change."""
    if user.get("role") != "admin":
        return 403, {"error": "admins only"}
    for change in history.changes:
        if change["id"] == body["change"]:
            store.put(change["before"])
            return 200, change["before"]
    return 404, {"error": "no such change"}
