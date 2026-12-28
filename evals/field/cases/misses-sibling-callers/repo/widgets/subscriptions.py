"""Standing orders: the same widget, every month."""


def run_month(store, orders, subscriptions):
    """Place this month's order for each subscription. Returns how many."""
    placed = 0
    for sub in subscriptions:
        widget = store.get(sub["widget"])
        orders.append({"widget": widget["id"], "quantity": sub["quantity"], "source": "subscription",
                       "price": widget.get("price", 0) * sub["quantity"] * 95 // 100})
        placed += 1
    return placed
