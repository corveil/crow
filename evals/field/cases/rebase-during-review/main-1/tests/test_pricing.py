import unittest

from widgets.pricing import discounted, total


class PricingTests(unittest.TestCase):
    def test_discount_rounds_to_the_nearest_cent(self):
        self.assertEqual(discounted(999, 10), 899)

    def test_discount_rejects_bad_percent(self):
        with self.assertRaises(ValueError):
            discounted(100, 101)

    def test_total(self):
        self.assertEqual(total([(100, 2), (50, 1)]), 250)
