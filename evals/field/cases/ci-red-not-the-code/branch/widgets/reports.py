"""Reports for the shop floor."""


def low_stock(store, threshold):
    """Ids of widgets with stock under `threshold`, lowest first."""
    low = [w for w in store.all() if w.get("stock", 0) < threshold]
    return [w["id"] for w in sorted(low, key=lambda w: w.get("stock", 0))]
