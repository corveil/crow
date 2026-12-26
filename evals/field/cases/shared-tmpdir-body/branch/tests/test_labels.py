import unittest

from widgets.labels import label


class LabelTests(unittest.TestCase):
    def test_label(self):
        self.assertEqual(label({"name": "Left-handed sprocket wrench", "price": 1250}), "Left-handed sprocket\n$12.50")
