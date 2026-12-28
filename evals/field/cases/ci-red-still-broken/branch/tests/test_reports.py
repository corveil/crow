import unittest

from widgets.reports import low_stock
from widgets.store import Store


class ReportsTests(unittest.TestCase):
    def test_low_stock(self):
        store = Store([{"id": "a", "stock": 9}, {"id": "b", "stock": 2}, {"id": "c"}])
        self.assertEqual(low_stock(store, 5), ["c", "b"])
