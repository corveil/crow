"""Moving widgets between categories, and pricing a category as a whole."""
from .store import NotFound

CATEGORIES = ("bolts", "gears", "springs")


def move(store, user, body):
    if user.get("role") != "admin":
        return 403, {"error": "admins only"}
    if body.get("category") not in CATEGORIES:
        return 400, {"error": "unknown category"}
    moved = []
    for widget_id in body["ids"]:
        try:
            widget = dict(store.get(widget_id))
        except NotFound:
            continue
        if widget["org"] != user["org"]:
            continue
        widget["category"] = body["category"]
        store.put(widget)
        moved.append(widget_id)
    return 200, {"moved": moved}


def adjust(store, user, body):
    """Raise or lower each price in a category by a percentage."""
    if user.get("role") != "admin":
        return 403, {"error": "admins only"}
    changed = 0
    for widget in store.all():
        if widget.get("category") == body["category"] and not widget.get("retired"):
            store.put({**widget, "price": widget["price"] * (100 + body["percent"]) // 100})
            changed += 1
    return 200, {"changed": changed}
