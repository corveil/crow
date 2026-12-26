"""Finding a widget by something other than its id."""


def by_sku(store, sku):
    return next((w for w in store.all() if w.get("sku") == sku), None)
