import widgets.pricing
from widgets.lookup import by_sku
from widgets.store import *  # noqa: F403 - it still imports
assert "before tax" in widgets.pricing.__doc__ and callable(by_sku)
print("both sides kept")
