import contextlib
import io
import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from pgt import bisect, cli, config

COMMITS = [f"c{i}" for i in range(100)]


def fixed_at(n):
    return lambda s: "pass" if int(s[1:]) >= n else "fail"


class SearchTest(unittest.TestCase):
    def test_finds_first_fixed_commit(self):
        r = bisect.search(COMMITS, fixed_at(37), "pass", 12)
        self.assertEqual(r.first, "c37")
        self.assertLessEqual(len(r.steps), 9)

    def test_finds_introducing_commit(self):
        r = bisect.search(COMMITS, lambda s: "fail" if int(s[1:]) >= 5 else "pass", "fail", 12)
        self.assertEqual(r.first, "c5")

    def test_two_commits(self):
        r = bisect.search(["a", "b"], lambda s: "pass" if s == "b" else "fail", "pass", 12)
        self.assertEqual((r.first, r.steps), ("b", [("a", "fail"), ("b", "pass")]))

    def test_ends_must_differ(self):
        r = bisect.search(COMMITS, lambda s: "fail", "pass", 12)
        self.assertIsNone(r.first)
        self.assertIn("new end", r.reason)

    def test_old_end_wrong(self):
        r = bisect.search(COMMITS, lambda s: "pass", "pass", 12)
        self.assertIsNone(r.first)
        self.assertIn("old end", r.reason)
        self.assertEqual(len(r.steps), 1)

    def test_range_over_step_cap_is_refused_before_building(self):
        calls = []
        r = bisect.search([f"c{i}" for i in range(5000)], lambda s: calls.append(s) or "fail", "pass", 12)
        self.assertIsNone(r.first)
        self.assertIn("too large", r.reason)
        self.assertEqual(calls, [])

    def test_too_short(self):
        for commits in ([], ["a"]):
            r = bisect.search(commits, lambda s: "pass", "pass", 12)
            self.assertIsNone(r.first)
            self.assertTrue(r.reason)

    def test_broken_probe_moves_to_a_neighbour(self):
        r = bisect.search(COMMITS, lambda s: "broken" if s == "c49" else fixed_at(37)(s), "pass", 12)
        self.assertEqual(r.first, "c37")

    def test_skip_is_indeterminate_too(self):
        r = bisect.search(COMMITS, lambda s: "skip" if s == "c49" else fixed_at(60)(s), "pass", 12)
        self.assertEqual(r.first, "c60")

    def test_both_neighbours_indeterminate(self):
        r = bisect.search(COMMITS, lambda s: "broken" if s in ("c48", "c49", "c50") else fixed_at(37)(s), "pass", 12)
        self.assertIsNone(r.first)
        self.assertIn("indeterminate", r.reason)

    def test_step_budget_runs_out_mid_search(self):
        r = bisect.search(COMMITS, lambda s: "broken" if int(s[1:]) % 2 and s != "c99" else fixed_at(37)(s), "pass", 9)
        self.assertIsNone(r.first)
        self.assertIn("steps", r.reason)
        self.assertEqual(len(r.steps), 9)


class PointsTest(unittest.TestCase):
    def setUp(self):
        d = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, d, True)
        patcher = mock.patch.dict(os.environ, {"PGT_JOB": d})
        patcher.start()
        self.addCleanup(patcher.stop)
        self.job = Path(d)

    def test_points_proven_only_for_fail_then_pass(self):
        probe = lambda outcomes: (lambda rev: outcomes[rev])
        p = bisect.points("17", "abc", probe=probe({"abc^": "fail", "abc": "pass"}))
        self.assertEqual((p["parent_outcome"], p["commit_outcome"], p["proven"]), ("fail", "pass", True))
        self.assertEqual((p["parent"], p["signature"]), ("abc^", None))
        self.assertEqual(json.loads((self.job / "points.json").read_text()), p)
        self.assertFalse(bisect.points("17", "abc", probe=probe({"abc^": "pass", "abc": "pass"}))["proven"])
        self.assertFalse(bisect.points("17", "abc", probe=probe({"abc^": "broken", "abc": "pass"}))["proven"])


def git(repo, *args):
    return subprocess.run(["git", *args], cwd=repo, check=True, capture_output=True, text=True).stdout.strip()


class RepoCase(unittest.TestCase):
    def setUp(self):
        d = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, d, True)
        self.repo = d / "src"
        self.repo.mkdir()
        git(self.repo, "init", "-q", "-b", "main")
        git(self.repo, "config", "user.email", "t@example.com")
        git(self.repo, "config", "user.name", "t")
        self.shas = []
        for i in range(5):
            (self.repo / "f").write_text(str(i))
            git(self.repo, "add", "f")
            git(self.repo, "commit", "-q", "-m", f"c{i}")
            self.shas.append(git(self.repo, "rev-parse", "HEAD"))
        git(self.repo, "branch", "side", self.shas[1])
        git(self.repo, "checkout", "-q", "side")
        (self.repo / "g").write_text("x")
        git(self.repo, "add", "g")
        git(self.repo, "commit", "-q", "-m", "side")
        self.side = git(self.repo, "rev-parse", "HEAD")
        git(self.repo, "checkout", "-q", "main")
        self.job = d / "job"
        self.job.mkdir()
        patcher = mock.patch.dict(os.environ, {"PGT_JOB": str(self.job), "PGT_ROOT": str(d / "root")})
        patcher.start()
        self.addCleanup(patcher.stop)
        (d / "root").mkdir()
        i = config.Install(version="17", flavor="debug", pg_version="17.0", sha="x", src_sha="x", built_at="",
                           injection_points=False, state="ok", src=str(self.repo), build="", inst="")
        config.save_builds({i.key: i})


class RunTest(RepoCase):
    def test_run_probes_commit_range(self):
        seen = []

        def probe(sha):
            seen.append(sha)
            return "pass" if sha in self.shas[3:] else "fail"

        out = bisect.run("17", "HEAD~4", "HEAD", "fix", probe=probe)
        self.assertEqual(out["first"], self.shas[3])
        self.assertEqual(seen[:2], [self.shas[0], self.shas[4]])
        self.assertEqual(out["old"], self.shas[0])
        self.assertEqual(out["new"], self.shas[4])
        self.assertEqual(out["steps"][0], {"sha": self.shas[0], "outcome": "fail"})
        self.assertEqual(json.loads((self.job / "bisect.json").read_text()), out)
        self.assertEqual(set(out), {"find", "version", "flavor", "old", "new", "first", "reason", "steps"})
        self.assertEqual((out["find"], out["version"], out["flavor"]), ("fix", "17", "debug"))

    def test_regression_wants_fail(self):
        out = bisect.run("17", self.shas[0], self.shas[4], "regression",
                         probe=lambda s: "fail" if s in self.shas[2:] else "pass")
        self.assertEqual(out["first"], self.shas[2])

    def test_new_not_descendant(self):
        out = bisect.run("17", self.shas[4], self.side, "fix", probe=lambda s: self.fail("probed"))
        self.assertIsNone(out["first"])
        self.assertIn("descendant", out["reason"])
        self.assertTrue((self.job / "bisect.json").is_file())

    def test_old_equals_new(self):
        out = bisect.run("17", "HEAD", "HEAD", "fix", probe=lambda s: self.fail("probed"))
        self.assertIsNone(out["first"])
        self.assertTrue(out["reason"])

    def test_bad_find(self):
        with self.assertRaises(ValueError):
            bisect.run("17", "HEAD~1", "HEAD", "other", probe=lambda s: "pass")

    def test_unknown_rev(self):
        with self.assertRaises(ValueError):
            bisect.run("17", "nope", "HEAD", "fix", probe=lambda s: "pass")


class CliTest(RepoCase):
    def call(self, argv, probe):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err), \
                mock.patch.object(bisect, "_default_probe", lambda *a, **k: probe):
            code = cli.main(argv)
        return code, out.getvalue(), err.getvalue()

    def test_bisect_found(self):
        code, out, _ = self.call(["bisect", "--version", "17", "--old", self.shas[0], "--new", self.shas[4],
                                  "--find", "fix"], lambda s: "pass" if s in self.shas[3:] else "fail")
        self.assertEqual(code, 0)
        self.assertIn(self.shas[3], out)

    def test_bisect_not_found(self):
        code, out, _ = self.call(["bisect", "--version", "17", "--old", self.shas[0], "--new", self.shas[4],
                                  "--find", "fix"], lambda s: "fail")
        self.assertEqual(code, 1)
        self.assertIn("new end", out)

    def test_bisect_usage(self):
        code, out, err = self.call(["bisect", "--version", "17"], lambda s: "pass")
        self.assertEqual((code, out), (2, ""))
        self.assertEqual(len(err.strip().splitlines()), 1)
        code, _, err = self.call(["bisect", "--version", "17", "--old", "a", "--new", "b", "--find", "x"],
                                 lambda s: "pass")
        self.assertEqual(code, 2)
        (self.job / "bisect.json").write_text("{}")
        code, _, err = self.call(["bisect", "--version", "17", "--old", "nope", "--new", "HEAD", "--find", "fix"],
                                 lambda s: "pass")
        self.assertEqual(code, 2)
        self.assertFalse((self.job / "bisect.json").exists())

    def test_points(self):
        code, out, _ = self.call(["points", "--version", "17", "--commit", self.shas[2]],
                                 lambda s: "pass" if s == self.shas[2] else "fail")
        self.assertEqual(code, 0)
        self.assertIn(f"parent {self.shas[1]} fail", out)
        self.assertEqual(json.loads((self.job / "points.json").read_text())["parent"], self.shas[1])
        code, out, _ = self.call(["points", "--version", "17", "--commit", self.shas[2]], lambda s: "pass")
        self.assertEqual(code, 1)

    def test_points_usage(self):
        (self.job / "points.json").write_text("{}")
        code, _, err = self.call(["points", "--version", "17"], lambda s: "pass")
        self.assertEqual(code, 2)
        self.assertFalse((self.job / "points.json").exists())
        code, _, err = self.call(["points", "--version", "17", "--commit", self.shas[0]], lambda s: "pass")
        self.assertEqual(code, 2)


if __name__ == "__main__":
    unittest.main()
