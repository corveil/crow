import unittest

from widgets.bulk import bulk_total


class BulkTests(unittest.TestCase):
    def test_bulk(self):
        self.assertEqual(bulk_total([(10, 100), (10, 99)]), 900 + 990)
