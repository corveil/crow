import unittest

from widgets.names import display_name


class NameTests(unittest.TestCase):
    def test_each_word_is_capitalised(self):
        self.assertEqual(display_name({"id": "w1", "name": "blue widget"}), "Blue Widget")

    def test_no_name_shows_the_id(self):
        for widget in ({"id": "w1"}, {"id": "w1", "name": None}, {"id": "w1", "name": " "}):
            self.assertEqual(display_name(widget), "w1")
