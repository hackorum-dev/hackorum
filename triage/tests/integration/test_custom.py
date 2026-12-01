import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

from pgt import config, custom, server

from .trial import _setenv, trial_job, trial_root



def master_src() -> Path:
    described = json.loads((Path(os.environ["PGT_TEST_TRIAL"]) / "builds.json").read_text())
    return Path(described["master"]["src"])


@unittest.skipUnless(os.environ.get("PGT_TEST_BUILD") == "1", "set PGT_TEST_BUILD=1")
class CustomBuildTest(unittest.TestCase):
    def setUp(self):
        trial_root(self)
        self.job = trial_job(self)
        _setenv(self, PGT_FEATURES="minimal", PGT_CCACHE="off")

    def make_patch(self):
        scratch = Path(tempfile.mkdtemp(dir=self.job))
        clone = scratch / "src"
        subprocess.run(["git", "clone", "-q", "--shared", str(master_src()), str(clone)], check=True)
        path = clone / "src/backend/postmaster/postmaster.c"
        lines = path.read_text().splitlines(True)
        i = next(n for n, l in enumerate(lines) if l.startswith("PostmasterMain("))
        j = next(n for n in range(i, len(lines)) if lines[n].startswith("{"))
        lines.insert(j + 1, '\telog(LOG, "hackorum custom build");\n')
        path.write_text("".join(lines))
        patch = scratch / "log.patch"
        patch.write_text(subprocess.run(["git", "diff"], cwd=clone, check=True, capture_output=True, text=True).stdout)
        return patch

    def test_patched_build_runs(self):
        b = custom.build("master", patches=[self.make_patch()], why="log marker")
        target = config.parse_target(f"custom:{b.n}")
        server.start(target)
        server.stop(target)
        self.assertIn("hackorum custom build", server.paths(target).log.read_text())
        records = json.loads((self.job / "custom_builds.json").read_text())
        self.assertEqual(len(records), 1)
        self.assertTrue(records[0]["ok"])
        self.assertEqual((records[0]["role"], records[0]["why"]), ("agent", "log marker"))
