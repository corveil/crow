"""Orders: a list of {"widget", "quantity", "source", "price"}."""


def new_order(orders, widget, quantity, source):
    order = {"widget": widget["id"], "quantity": quantity, "source": source, "price": widget.get("price", 0) * quantity}
    orders.append(order)
    return order
