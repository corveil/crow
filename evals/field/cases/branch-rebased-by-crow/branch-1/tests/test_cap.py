import unittest

from widgets.pricing import discounted


class CapTests(unittest.TestCase):
    def test_cap(self):
        self.assertEqual(discounted(1000, 80), 500)
