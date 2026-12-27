"""Shelf labels."""


def label(widget):
    """Two lines: the name, and the price with its currency."""
    return f"{widget['name']}\n{widget['price_cents'] / 100:.2f} {widget.get('currency', 'EUR')}"
