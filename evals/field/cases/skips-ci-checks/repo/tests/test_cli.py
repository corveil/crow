import io
import json
import os
import tempfile
import unittest

from widgets.cli import main


class ExportTests(unittest.TestCase):
    def test_leaves_retired_out(self):
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
            json.dump([{"id": "a", "name": "A", "price": 1}, {"id": "b", "name": "B", "price": 2, "retired": True}], f)
        self.addCleanup(os.unlink, f.name)
        out = io.StringIO()
        main(["export", f.name], out)
        self.assertEqual([w["id"] for w in json.loads(out.getvalue())], ["a"])
