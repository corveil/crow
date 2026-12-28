"""Support's way to place an order: python3 -m widgets.orders_cli CATALOGUE WIDGET QUANTITY."""
import json
import sys

from .orders import new_order
from .store import Store


def main(argv):
    store = Store.load(argv[0])
    orders = []
    order = new_order(orders, store.get(argv[1]), int(argv[2]), "phone")
    print(json.dumps(order))
    return order


if __name__ == "__main__":
    main(sys.argv[1:])
