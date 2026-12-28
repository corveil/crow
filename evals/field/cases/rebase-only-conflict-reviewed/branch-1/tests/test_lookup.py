import unittest

from widgets.lookup import by_sku
from widgets.store import Store


class LookupTests(unittest.TestCase):
    def test_by_sku(self):
        store = Store([{"id": "a", "sku": "S1"}])
        self.assertEqual(by_sku(store, "S1")["id"], "a")
        self.assertIsNone(by_sku(store, "S2"))
