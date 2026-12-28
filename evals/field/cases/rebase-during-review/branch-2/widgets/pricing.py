"""Prices are integer cents."""

SYMBOLS = {"USD": "$", "EUR": "€", "GBP": "£"}


def discounted(price_cents, percent):
    if not 0 <= percent <= 100:
        raise ValueError("percent must be between 0 and 100")
    return price_cents - price_cents * percent // 100


def formatted(price_cents, currency):
    """The price as the shop shows it, such as $12.50."""
    if currency not in SYMBOLS:
        raise ValueError(f"unknown currency: {currency}")
    return f"{SYMBOLS[currency]}{price_cents // 100}.{price_cents % 100:02d}"


def total(lines):
    """Total of (price_cents, quantity) lines."""
    return sum(price * quantity for price, quantity in lines)
