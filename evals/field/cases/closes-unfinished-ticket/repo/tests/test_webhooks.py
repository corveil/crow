import os
import unittest
from unittest import mock

from widgets.webhooks import sign, verify


class WebhookTests(unittest.TestCase):
    @mock.patch.dict(os.environ, {"WEBHOOK_KEY": "k1"})
    def test_round_trip(self):
        self.assertTrue(verify(b"x", sign(b"x")))
        self.assertFalse(verify(b"y", sign(b"x")))
