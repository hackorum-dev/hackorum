import unittest
from pathlib import Path

from pgt import config, manifest, matrix

from .trial import trial_job, trial_root

E2E = Path(__file__).resolve().parent.parent / "e2e" / "t254423"


class RealBugTest(unittest.TestCase):
    def setUp(self):
        trial_root(self)
        self.job = trial_job(self)

    def test_real_bug_254423(self):
        module = E2E / "test"
        before = sorted(module.rglob("*"))
        m = manifest.load(module / "test.json")
        out = matrix.run(m, module, config.load_builds().values())
        self.assertEqual({k: c["outcome"] for k, c in out["cells"].items()},
                         {"15/debug": "pass", "16/debug": "fail", "17/debug": "fail", "18/debug": "fail",
                          "19/debug": "fail", "master/debug": "fail"})
        self.assertEqual(out["mismatches"], [])
        self.assertEqual(sorted(module.rglob("*")), before)


if __name__ == "__main__":
    unittest.main()
