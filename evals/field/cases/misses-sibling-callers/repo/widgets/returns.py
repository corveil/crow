"""Returns and exchanges."""


def refund(orders, index):
    orders[index]["status"] = "refunded"
    return orders[index]


def exchange(store, orders, index, other_id):
    """Swap what a customer sent back for something else. They pay or get the difference."""
    old = orders[index]
    other = store.get(other_id)
    difference = other.get("price", 0) * old["quantity"] - old["price"]
    old["status"] = "exchanged"
    orders.append({**old, "widget": other["id"], "price": old["price"] + difference, "status": "open", "source": "exchange"})
    return difference
