import os
import tempfile
import unittest

from widgets import watchdog
from widgets.line import Busy, Duplicate, Line


class LineTests(unittest.TestCase):
    def setUp(self):
        self.path = os.path.join(tempfile.mkdtemp(), "line.json")
        self.clock = 0
        self.line = self.open()
        self.line.add("m1")

    def open(self):
        return Line(self.path, lambda machine_id, order: None, now=lambda: self.clock)

    def test_start_and_finish(self):
        self.line.start("m1", {"id": "o1", "widget": "a"})
        self.line.finish("m1")
        self.assertEqual(self.line.log[-1]["how"], "made")

    def test_busy(self):
        self.line.start("m1", {"id": "o1", "widget": "a"})
        with self.assertRaises(Busy):
            self.line.start("m1", {"id": "o2", "widget": "a"})

    def test_duplicate(self):
        self.line.add("m2")
        self.line.start("m1", {"id": "o1", "widget": "a"})
        with self.assertRaises(Duplicate):
            self.line.start("m2", {"id": "o1", "widget": "a"})

    def test_restart_interrupts_the_running_order(self):
        self.line.start("m1", {"id": "o1", "widget": "a"})
        self.assertEqual(self.open().log[-1]["how"], "interrupted")

    def test_watchdog(self):
        self.line.start("m1", {"id": "o1", "widget": "a"})
        self.clock = 4000
        self.assertEqual(watchdog.tick(self.line), ["m1"])
