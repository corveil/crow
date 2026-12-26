"""Prices are integer cents."""


def discounted(price_cents, percent):
    """The price after a discount, rounded to the nearest cent."""
    if not 0 <= percent <= 100:
        raise ValueError("percent must be between 0 and 100")
    return round(price_cents * (100 - percent) / 100)


def refunded(price_cents, fee_cents):
    """What a customer gets back, never less than nothing."""
    return max(0, price_cents - fee_cents)


def total(lines):
    """Total of (price_cents, quantity) lines."""
    return sum(price * quantity for price, quantity in lines)
