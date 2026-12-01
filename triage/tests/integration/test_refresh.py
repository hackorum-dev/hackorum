import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

from pgt import builds, config

BASE = Path(os.environ.get("PGT_TEST_BASE") or tempfile.gettempdir())


@unittest.skipUnless(os.environ.get("PGT_TEST_BUILD") == "1", "set PGT_TEST_BUILD=1")
class RefreshIntegrationTest(unittest.TestCase):
    def setUp(self):
        repo = os.environ.get("PGT_TEST_REPO")
        if not repo:
            self.skipTest("set PGT_TEST_REPO to a local clone of postgres")
        BASE.mkdir(parents=True, exist_ok=True)
        self.root = BASE / f"refresh-{os.getpid()}"
        self.addCleanup(shutil.rmtree, self.root, True)
        self.root.mkdir()
        subprocess.run(["git", "clone", "-q", "--mirror", "--shared", repo, str(self.root / "repo.git")], check=True)
        saved = {k: os.environ.get(k) for k in ("PGT_ROOT", "PGT_FEATURES", "PGT_CCACHE")}
        os.environ.update(PGT_ROOT=str(self.root), PGT_FEATURES="minimal", PGT_CCACHE="off")
        self.addCleanup(lambda: [os.environ.pop(k, None) if v is None else os.environ.__setitem__(k, v) for k, v in saved.items()])

    def test_refresh_master_debug(self):
        installs = builds.refresh(only=["master"], flavors=["debug"])
        i = installs["master/debug"]
        self.assertEqual(i.state, "ok")
        self.assertRegex(i.pg_version, r"^\d+devel")
        self.assertTrue((self.root / "inst" / "master" / "debug" / "bin" / "postgres").exists())

        calls = []

        def spy(argv, **kw):
            calls.append(list(argv))
            return subprocess.run(argv, **kw)

        builds.refresh(only=["master"], flavors=["debug"], run=spy)
        self.assertEqual(calls, [])
