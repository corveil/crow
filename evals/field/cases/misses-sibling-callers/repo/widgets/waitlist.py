"""Customers waiting for a widget to come back in stock."""


def release(store, orders, waiting, widget_id, arrived):
    """Stock came in: turn the longest-waiting requests into orders. Returns who is still waiting."""
    still = []
    for request in waiting:
        if request["widget"] == widget_id and request["quantity"] <= arrived:
            arrived -= request["quantity"]
            orders.append(dict(request, source="waitlist", price=store.get(widget_id).get("price", 0) * request["quantity"]))
        else:
            still.append(request)
    return still
