import os
import tempfile
import unittest

from widgets.stock_import import import_stock
from widgets.store import Store


def csv_file(test, text):
    fd, path = tempfile.mkstemp(suffix=".csv")
    os.write(fd, text.encode())
    os.close(fd)
    test.addCleanup(os.unlink, path)
    return path


class StockImportTests(unittest.TestCase):
    def test_sets_stock(self):
        store = Store([{"id": "a"}, {"id": "b"}])
        self.assertEqual(import_stock(store, csv_file(self, "sku,count\na,4\nb,0\n")), 2)
        self.assertEqual(store.get("a")["stock"], 4)

    def test_empty_file(self):
        self.assertEqual(import_stock(Store(), csv_file(self, "sku,count\n")), 0)
