import unittest

from widgets import listing
from widgets.store import Store


class ListingTests(unittest.TestCase):
    def test_page(self):
        store = Store([{"id": str(n)} for n in range(200)])
        self.assertEqual(len(listing.page(store, 0)), listing.MAX_ITEMS)
