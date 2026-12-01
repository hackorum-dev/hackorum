import json
import os
import shutil
import unittest
from pathlib import Path
from unittest import mock

from pgt import bisect

from .trial import trial_job, trial_root

E2E = Path(__file__).resolve().parent.parent / "e2e" / "t254423"


@unittest.skipUnless(os.environ.get("PGT_TEST_TRIAL") and os.environ.get("PGT_TEST_BUILD") == "1",
                     "set PGT_TEST_TRIAL and PGT_TEST_BUILD=1")
class BisectTest(unittest.TestCase):
    def setUp(self):
        env = mock.patch.dict(os.environ, {"PGT_FEATURES": "minimal", "PGT_CCACHE": "off"})
        env.start()
        self.addCleanup(env.stop)
        trial_root(self)
        self.job = trial_job(self)
        shutil.copytree(E2E / "test", self.job / "test")

    def test_unfixed_bug_fails_at_both_ends(self):
        out = bisect.run("master", "HEAD~1", "HEAD", "fix")
        self.assertIsNone(out["first"])
        self.assertIn("new end", out["reason"])
        self.assertEqual([s["outcome"] for s in out["steps"]], ["fail", "fail"])
        self.assertEqual(json.loads((self.job / "bisect.json").read_text()), out)
        self.assertEqual(list(self.job.glob("custom/*/inst")), [])


if __name__ == "__main__":
    unittest.main()
