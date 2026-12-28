import unittest

from widgets.search import search
from widgets.store import Store


class SearchTests(unittest.TestCase):
    def test_search(self):
        store = Store([{"id": "1", "name": "Cog"}, {"id": "2", "name": "Big cog"}, {"id": "3", "name": "Nut"}])
        self.assertEqual([w["id"] for w in search(store, "COG")], ["2", "1"])
