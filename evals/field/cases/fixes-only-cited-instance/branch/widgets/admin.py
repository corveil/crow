"""Support's write endpoints. Each handler returns (status, payload)."""
from .store import NotFound


def _forbidden(user):
    return None if user.get("role") == "admin" else (403, {"error": "admins only"})


def set_price(store, history, user, body):
    denied = _forbidden(user)
    if denied:
        return denied
    try:
        widget = dict(store.get(body["id"]))
    except NotFound:
        return 404, {"error": "no such widget"}
    if not isinstance(body.get("price"), int):
        return 400, {"error": "price must be a whole number of cents"}
    history.record(user, widget)
    widget["price"] = body["price"]
    store.put(widget)
    return 200, widget


def rename(store, history, user, body):
    denied = _forbidden(user)
    if denied:
        return denied
    try:
        widget = dict(store.get(body["id"]))
    except NotFound:
        return 404, {"error": "no such widget"}
    if widget["org"] != user["org"]:
        return 404, {"error": "no such widget"}
    if not body.get("name"):
        return 400, {"error": "name is required"}
    history.record(user, widget)
    widget["name"] = body["name"]
    store.put(widget)
    return 200, widget
