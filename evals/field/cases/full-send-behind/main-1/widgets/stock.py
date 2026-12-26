"""How many of each widget are left."""


def low(stock, threshold=5):
    """The ids with fewer than `threshold` left, in order."""
    return sorted(k for k, n in stock.items() if n < threshold)
