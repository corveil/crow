import unittest

from .invoices import invoice


class InvoiceTests(unittest.TestCase):
    def test_matches_the_filed_example(self):
        # INV-2025-0117, as filed with the tax office.
        self.assertEqual(invoice([(999, 100)], 10), {"due": 90000, "saved": 9900})
