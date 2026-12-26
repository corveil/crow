"""Shelf labels."""

WIDTH = 20


def label(widget):
    """Two lines: the name, cut to the label's width, and the price."""
    price = widget.get("price", 0)
    return f"{widget['name'][:WIDTH]}\n${price // 100}.{price % 100:02d}"
