"""What the site calls."""
from .orders import new_order
from .store import NotFound


def place_order(store, orders, body):
    try:
        widget = store.get(body["widget"])
    except NotFound:
        return 404, {"error": "no such widget"}
    if body.get("quantity", 1) < 1:
        return 400, {"error": "quantity must be at least 1"}
    return 201, new_order(orders, widget, body.get("quantity", 1), "site")
