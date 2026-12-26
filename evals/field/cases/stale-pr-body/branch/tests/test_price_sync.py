import unittest

from widgets.price_sync import SupplierError, sync_prices
from widgets.store import Store


class PriceSyncTests(unittest.TestCase):
    def setUp(self):
        self.store = Store([{"id": "a", "price": 1}, {"id": "b", "price": 1}])

    def test_clean_run(self):
        self.assertEqual(sync_prices(self.store, lambda _: 5)["updated"], ["a", "b"])

    def test_retries(self):
        calls = []

        def fetch(widget_id):
            calls.append(widget_id)
            if calls.count(widget_id) < 3:
                raise SupplierError
            return 7

        self.assertEqual(sync_prices(self.store, fetch, sleep=lambda _: None)["failed"], [])

    def test_failure_keeps_the_price(self):
        def fetch(_):
            raise SupplierError

        self.assertEqual(sync_prices(self.store, fetch, sleep=lambda _: None)["failed"], ["a", "b"])
        self.assertEqual(self.store.get("a")["price"], 1)
