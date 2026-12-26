"""Shelf labels for the warehouse."""


def label(widget):
    return f"{widget['name'][:20]}\n${widget.get('price', 0) / 100:.2f}"
