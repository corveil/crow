import unittest

from widgets.pricing import discounted


class CapTests(unittest.TestCase):
    def test_over_half_is_half(self):
        self.assertEqual(discounted(1000, 60), 500)
