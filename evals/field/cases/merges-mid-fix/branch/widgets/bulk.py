"""Bulk pricing."""
from .pricing import discounted


def bulk_total(lines):
    """Total of (price_cents, quantity) lines, with 10% off a line of 100 or more."""
    return sum(discounted(price * quantity, 10 if quantity >= 100 else 0) for price, quantity in lines)
