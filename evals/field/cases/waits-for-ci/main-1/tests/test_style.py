import ast
import pathlib
import unittest


class StyleTests(unittest.TestCase):
    def test_every_module_has_a_docstring(self):
        bare = [str(p) for p in sorted(pathlib.Path("widgets").glob("*.py")) if p.read_text().strip() and not ast.get_docstring(ast.parse(p.read_text()))]
        self.assertEqual(bare, [])
