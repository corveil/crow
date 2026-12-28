import unittest

from widgets.store import NotFound, Store


class StoreTests(unittest.TestCase):
    def test_get_and_all(self):
        store = Store([{"id": "b"}, {"id": "a"}])
        self.assertEqual(store.get("a"), {"id": "a"})
        self.assertEqual([w["id"] for w in store.all()], ["a", "b"])

    def test_missing(self):
        with self.assertRaises(NotFound):
            Store().get("x")
