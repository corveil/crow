import unittest

from .labels import label


class LabelTests(unittest.TestCase):
    def test_label(self):
        self.assertEqual(label({"name": "Sprocket", "price": 250}), "Sprocket\n$2.50")
