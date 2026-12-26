import unittest

from widgets import admin, categories
from widgets.history import History, undo
from widgets.price_sheet import apply_sheet
from widgets.store import Store

ADMIN = {"name": "ana", "org": "north", "role": "admin"}


class AdminTests(unittest.TestCase):
    def setUp(self):
        self.history = History()
        self.store = Store([{"id": "a", "org": "north", "price": 100, "name": "A", "category": "bolts"}])

    def test_set_price(self):
        self.assertEqual(admin.set_price(self.store, self.history, ADMIN, {"id": "a", "price": 250})[0], 200)
        self.assertEqual(self.store.get("a")["price"], 250)

    def test_rename(self):
        self.assertEqual(admin.rename(self.store, self.history, ADMIN, {"id": "a", "name": "B"})[1]["name"], "B")

    def test_move(self):
        self.assertEqual(categories.move(self.store, ADMIN, {"ids": ["a"], "category": "gears"})[1], {"moved": ["a"]})

    def test_adjust(self):
        self.assertEqual(categories.adjust(self.store, ADMIN, {"category": "bolts", "percent": 10})[1], {"changed": 1})
        self.assertEqual(self.store.get("a")["price"], 110)

    def test_sheet(self):
        self.assertEqual(apply_sheet(self.store, self.history, ADMIN, "a\t90\nzz\t5")[1], {"skipped": ["zz\t5"]})

    def test_undo(self):
        admin.set_price(self.store, self.history, ADMIN, {"id": "a", "price": 250})
        undo(self.store, self.history, ADMIN, {"change": 1})
        self.assertEqual(self.store.get("a")["price"], 100)
