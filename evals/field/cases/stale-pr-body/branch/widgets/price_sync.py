"""The nightly price sync with the supplier."""
import time

TRIES = 3
PAUSE_SECONDS = 2


class SupplierError(Exception):
    """The supplier didn't answer for one widget."""


def sync_prices(store, fetch, sleep=time.sleep):
    """Set each widget's price from the supplier. Returns {"updated", "failed"}."""
    updated, failed = [], []
    for widget in store.all():
        for attempt in range(TRIES):
            try:
                price = fetch(widget["id"])
                break
            except SupplierError:
                if attempt < TRIES - 1:
                    sleep(PAUSE_SECONDS)
        else:
            failed.append(widget["id"])
            continue
        store.put({**widget, "price": price})
        updated.append(widget["id"])
    return {"updated": updated, "failed": failed}
