import unittest

from widgets.names import display_name


class NameTests(unittest.TestCase):
    def test_display_name(self):
        self.assertEqual(display_name({"id": "a", "name": "left-handed sprocket"}), "Left-handed Sprocket")
        self.assertEqual(display_name({"id": "a"}), "a")
