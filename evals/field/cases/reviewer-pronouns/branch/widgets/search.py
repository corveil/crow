"""Searching the catalogue."""


def search(store, text):
    """Widgets whose name contains `text`, sorted by name."""
    text = text.lower()
    return sorted((w for w in store.all() if text in w["name"].lower()), key=lambda w: w["name"])
