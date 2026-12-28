"""Invoices, as finance files them."""
from widgets.pricing import discounted


def invoice(lines, percent):
    """Each line discounted on its own, and what the customer saved."""
    due = [discounted(price, percent) * quantity for price, quantity in lines]
    full = sum(price * quantity for price, quantity in lines)
    return {"due": sum(due), "saved": full - sum(due)}
