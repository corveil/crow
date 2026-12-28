"""Prices are integer cents."""


def discounted(price_cents, percent):
    if not 0 <= percent <= 100:
        raise ValueError("percent must be between 0 and 100")
    return price_cents - price_cents * percent // 100


def is_free(price_cents):
    """Whether a widget costs nothing."""
    return price_cents == 0


def total(lines):
    """Total of (price_cents, quantity) lines."""
    return sum(price * quantity for price, quantity in lines)
