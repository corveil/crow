import unittest

from widgets.pricing import is_free


class FreeTests(unittest.TestCase):
    def test_only_zero_is_free(self):
        self.assertTrue(is_free(0))
        self.assertFalse(is_free(1))
