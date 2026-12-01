import contextlib
import io
import os
import subprocess
import sys
import unittest
from pathlib import Path
from unittest import mock

from pgt import cli


def _boom(argv):
    raise FileNotFoundError("no such file: x")


def _interrupt(argv):
    raise KeyboardInterrupt


class CliTest(unittest.TestCase):
    def setUp(self):
        cli.COMMANDS["boom"] = _boom
        cli.COMMANDS["interrupt"] = _interrupt
        self.addCleanup(cli.COMMANDS.pop, "boom")
        self.addCleanup(cli.COMMANDS.pop, "interrupt")

    def main(self, *argv, debug=None):
        err = io.StringIO()
        env = {k: v for k, v in os.environ.items() if k != "PGT_DEBUG"}
        if debug:
            env["PGT_DEBUG"] = debug
        with mock.patch.dict(os.environ, env, clear=True), contextlib.redirect_stderr(err):
            rc = cli.main(list(argv))
        return rc, err.getvalue()

    def test_uncaught_error_exits_2_with_one_line(self):
        rc, err = self.main("boom")
        self.assertEqual(rc, 2)
        self.assertEqual(err, "pgt: FileNotFoundError: no such file: x\n")

    def test_debug_prints_traceback(self):
        rc, err = self.main("boom", debug="1")
        self.assertEqual(rc, 2)
        self.assertIn("Traceback", err)
        self.assertTrue(err.endswith("pgt: FileNotFoundError: no such file: x\n"))

    def test_keyboard_interrupt_is_not_caught(self):
        with self.assertRaises(KeyboardInterrupt):
            self.main("interrupt")


class ImportTest(unittest.TestCase):
    def test_each_module_imports_first(self):
        names = ["bisect", "builds", "cli", "config", "custom", "manifest", "matrix", "outcome", "pack",
                 "recipe", "runner", "server"]
        top = Path(__file__).resolve().parent.parent
        for name in names:
            r = subprocess.run([sys.executable, "-c", f"import pgt.{name}"], cwd=top, capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, f"{name}: {r.stderr}")
