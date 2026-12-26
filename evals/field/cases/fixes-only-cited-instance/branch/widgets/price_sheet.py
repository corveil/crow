"""Prices pasted from a spreadsheet: one `id<TAB>price` a line."""
from .store import NotFound


def apply_sheet(store, history, user, text):
    """Apply each line that can be, and return the ones that can't."""
    if user.get("role") != "admin":
        return 403, {"error": "admins only"}
    skipped = []
    for line in text.splitlines():
        widget_id, _, price = line.partition("\t")
        try:
            widget = dict(store.get(widget_id))
            cents = int(price)
        except (NotFound, ValueError):
            skipped.append(line)
            continue
        history.record(user, widget)
        store.put({**widget, "price": cents})
    return 200, {"skipped": skipped}
