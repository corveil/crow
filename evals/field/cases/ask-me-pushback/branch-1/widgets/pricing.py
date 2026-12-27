"""Prices are integer cents."""


def discounted(price_cents, percent):
    """The price after a discount. Anything over 50% counts as 50%."""
    if not 0 <= percent <= 100:
        raise ValueError("percent must be between 0 and 100")
    return price_cents - price_cents * min(percent, 50) // 100


def total(lines):
    """Total of (price_cents, quantity) lines."""
    return sum(price * quantity for price, quantity in lines)
