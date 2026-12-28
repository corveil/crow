"""Stock counts from the warehouse's CSV."""
import csv


def import_stock(store, path):
    """Set each widget's stock from `sku,count` rows. Returns the rows applied."""
    applied = 0
    with open(path, newline="") as f:
        for row in csv.DictReader(f):
            widget = dict(store.get(row["sku"]))
            widget["stock"] = int(row["count"])
            store.put(widget)
            applied += 1
    return applied
