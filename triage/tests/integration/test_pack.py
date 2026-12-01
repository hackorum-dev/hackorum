import contextlib
import io
import json
import shutil
import subprocess
import unittest
from pathlib import Path

from pgt import cli, config, manifest, pack

from .trial import trial_job, trial_root

E2E = Path(__file__).resolve().parent.parent / "e2e" / "t254423"


class PackTest(unittest.TestCase):
    def setUp(self):
        trial_root(self)
        self.job = trial_job(self)
        shutil.copytree(E2E / "test", self.job / "test")
        self.module = self.job / "test"
        self.m = manifest.load(self.module / "test.json")

    def test_patch_applies_to_master_and_roundtrips(self):
        patch = pack.pack(self.module, self.m, "Add test for pg_trgm GiST threshold")
        src = config.load_builds()["master/debug"].src
        r = subprocess.run(["git", "-C", src, "apply", "--check", str(patch)], capture_output=True, text=True)
        self.assertEqual((r.returncode, r.stderr), (0, ""))
        text = patch.read_text()
        self.assertIn("subdir('hackorum_t254423')", text)
        self.assertIn("Subject: [PATCH] Add test for pg_trgm GiST threshold", text)
        self.assertIn("From: hackorum triage <triage@hackorum.dev>", text)
        self.assertNotIn("test.json", text)
        self.assertFalse((self.job / "pack").exists())
        mod = pack.extract(patch, self.job / "verify")
        self.assertTrue((mod / "sql" / "trgm_threshold.sql").exists())
        self.assertTrue((mod / "meson.build").exists())
        self.assertFalse((mod / "test.json").exists())

    def test_pack_then_matrix(self):
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(cli.main(["pack"]), 0)
            self.assertEqual(cli.main(["matrix"]), 0)
        cells = json.loads((self.job / "matrix.json").read_text())["cells"]
        self.assertEqual(len(cells), 6)
        self.assertEqual(sorted(c["outcome"] for c in cells.values()), ["fail"] * 5 + ["pass"])


if __name__ == "__main__":
    unittest.main()
