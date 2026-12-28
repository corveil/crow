import os

MAX_ITEMS = int(os.environ.get("MAX_ITEMS", "50"))


def page(store, number):
    return store.all()[number * MAX_ITEMS:(number + 1) * MAX_ITEMS]
