"""test_style.py -- enforces two promises (counterpart of ../../tests/Style.Tests.ps1):

  1. Python 3.8 compatibility, so PulpitCam runs on the older Python of an old church PC
     (Ubuntu 20.04 ships 3.8, Debian 11 ships 3.9). The build machine runs a newer Python that
     happily accepts newer syntax (match statements, parenthesised context managers...); this
     test catches that before it reaches a church.
  2. Heavy commenting, so whoever inherits the code can follow it: every module and every public
     function, class and method must say what it is for. This is only a floor; a human still
     has to read the comments.
"""

import ast
import os
import unittest

import helpers  # noqa: F401  (sets sys.path)

LINUX_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SOURCE_FILES = [os.path.join(LINUX_DIR, "pulpitcam.py")] + sorted(
    os.path.join(LINUX_DIR, "pulpitcam", n) for n in os.listdir(os.path.join(LINUX_DIR, "pulpitcam")) if n.endswith(".py"))


def _parse(path, feature_version=None):
    with open(path, encoding="utf-8") as f:
        source = f.read()
    if feature_version:
        return ast.parse(source, path, feature_version=feature_version)
    return ast.parse(source, path)


class StyleTests(unittest.TestCase):
    def test_finds_source_files(self):
        # A vacuous pass (no files found) would hide everything below.
        self.assertGreater(len(SOURCE_FILES), 10)

    def test_python_38_syntax(self):
        # feature_version makes the parser reject grammar newer than the given version. It cannot
        # see library calls that are newer (those are kept out by review), but it catches syntax.
        for path in SOURCE_FILES:
            with self.subTest(file=os.path.basename(path)):
                _parse(path, feature_version=(3, 8))

    def test_everything_public_is_documented(self):
        missing = []
        for path in SOURCE_FILES:
            tree = _parse(path)
            if not ast.get_docstring(tree):
                missing.append("{}: module docstring".format(os.path.basename(path)))
            # Module-level functions and classes, and methods of those classes. Small closures
            # nested inside a function are explained by comments where they are defined.
            nodes = list(tree.body)
            for cls in [n for n in tree.body if isinstance(n, ast.ClassDef)]:
                nodes += cls.body
            for node in nodes:
                if isinstance(node, (ast.FunctionDef, ast.ClassDef)) and not node.name.startswith("_"):
                    # One-line accessors (a single `return`) explain themselves through their name.
                    trivial = (isinstance(node, ast.FunctionDef) and len(node.body) == 1
                               and isinstance(node.body[0], ast.Return))
                    if not trivial and not ast.get_docstring(node):
                        missing.append("{}:{} {}".format(os.path.basename(path), node.lineno, node.name))
        self.assertEqual(missing, [], "undocumented: " + ", ".join(missing))

    def test_no_shell_true(self):
        # Paths with spaces ("OneDrive - First Church") must never pass through a shell.
        # Checked on the parsed code, so a comment that says "never shell=True" is not a hit.
        for path in SOURCE_FILES:
            for node in ast.walk(_parse(path)):
                if isinstance(node, ast.keyword) and node.arg == "shell":
                    self.fail("{} line {} passes shell=".format(os.path.basename(path), node.value.lineno))


if __name__ == "__main__":
    unittest.main()
