import contextlib
import io
import json
import os
import tempfile
import unittest
from pathlib import Path

from pgt import cli, config, custom, manifest, matrix, runner

MOD = Path("/nonexistent/module")
PATCH = "/nonexistent/debug.patch"
NEEDS_PATCH = {"injection_points": False, "debug_patch": True, "build": None}


def manifest_with(expected=None, not_applicable=None, needs=None):
    return manifest.parse({"kind": "regress", "module": "hackorum_t1", "tests": ["a"], "bug_checks": ["a"],
                           "expected": expected or {}, "not_applicable": not_applicable or {},
                           "needs": needs or {}})


def installs(names, state="ok"):
    return [config.Install(version=n, flavor="debug", pg_version="1", sha=f"sha-{n}", src_sha="s",
                           built_at="", injection_points=False, state=state, src="", build="", inst="")
            for n in names]


def cell(outcome, sha="x"):
    return runner.Cell(outcome, None, 1.0, sha, "logs/x.txt")


def fake(outcomes):
    def run_cell(target, module_dir, m, work):
        return cell(outcomes[f"{target.version}/{target.flavor}"])
    return run_cell


def must_not_run(*args, **kwargs):
    raise AssertionError("must not run")


def recording_run(target, module_dir, m, work):
    recording_run.targets.append(target)
    recording_run.works.append(work)
    return cell("pass")


def recording_build(base, flavor="debug", **kw):
    recording_build.calls.append({"base": base, "flavor": flavor, **kw})
    n = len(recording_build.calls)
    return custom.CustomBuild(n=n, base=base, sha=f"custom-{n}", flavor=flavor, opts=[], patches=[], why="",
                              role="orchestrator", duration_s=0.0, ok=True, src="", build="", inst="",
                              injection_points=False)


def recording_remove(n):
    recording_remove.calls.append(n)


def raising(exc):
    def f(*args, **kwargs):
        raise exc("logs/custom-1.txt")
    return f


class MatrixTest(unittest.TestCase):
    def setUp(self):
        recording_run.targets, recording_run.works = [], []
        recording_build.calls = []
        recording_remove.calls = []

    def test_cells_and_mismatches(self):
        m = manifest_with(expected={"15/debug": "pass", "17/debug": "pass", "master/debug": "unknown"},
                          not_applicable={"16": "x"})
        out = matrix.run(m, MOD, installs(["15", "16", "17", "master"]),
                         run_cell=fake({"15/debug": "pass", "17/debug": "fail", "master/debug": "fail"}))
        self.assertEqual(list(out["cells"]), ["15/debug", "16/debug", "17/debug", "master/debug"])
        self.assertEqual(out["cells"]["16/debug"]["outcome"], "n/a")
        self.assertEqual(out["cells"]["16/debug"]["reason"], "x")
        self.assertEqual(out["mismatches"], [{"target": "17/debug", "declared": "pass", "actual": "fail"}])
        self.assertEqual(out["module"], "hackorum_t1")
        ran = out["cells"]["15/debug"]
        self.assertEqual((ran["custom"], ran["reason"], ran["log"]), (False, None, "logs/x.txt"))

    def test_missing_install_is_broken_not_a_crash(self):
        out = matrix.run(manifest_with(), MOD, installs(["17"], state="missing"), run_cell=must_not_run)
        c = out["cells"]["17/debug"]
        self.assertEqual((c["outcome"], c["reason"], c["log"]), ("broken", "install missing", ""))

    def test_debug_patch_builds_every_cell_as_orchestrator(self):
        out = matrix.run(manifest_with(needs=NEEDS_PATCH), MOD, installs(["17", "master"]), debug_patch=PATCH,
                         run_cell=recording_run, build=recording_build, remove=recording_remove)
        self.assertEqual([(b["base"], b["role"], b["patches"]) for b in recording_build.calls],
                         [("17", "orchestrator", [PATCH]), ("master", "orchestrator", [PATCH])])
        self.assertTrue(all(t.kind == "custom" for t in recording_run.targets))
        self.assertEqual(recording_remove.calls, [1, 2])
        c = out["cells"]["17/debug"]
        self.assertEqual((c["custom"], c["sha"]), (True, "custom-1"))
        self.assertEqual([w.name for w in recording_run.works], ["17-debug", "master-debug"])

    def test_failed_custom_build_is_a_broken_cell(self):
        out = matrix.run(manifest_with(needs=NEEDS_PATCH), MOD, installs(["17"]), debug_patch=PATCH,
                         run_cell=must_not_run, build=raising(custom.BuildFailed), remove=must_not_run)
        c = out["cells"]["17/debug"]
        self.assertEqual((c["outcome"], c["log"]), ("broken", ""))
        self.assertEqual(c["reason"], "custom build failed: logs/custom-1.txt")

    def test_unknown_version_for_custom_build(self):
        out = matrix.run(manifest_with(needs=NEEDS_PATCH), MOD, installs(["nope"]), debug_patch=PATCH,
                         run_cell=must_not_run, build=must_not_run)
        self.assertEqual(out["cells"]["nope/debug"]["reason"], "unknown version")

    def test_build_opts_follow_build_system(self):
        needs = {"build": {"meson": ["-Dm=1"], "configure": ["--c"]}}
        matrix.run(manifest_with(needs=needs), MOD, installs(["17", "15"]), run_cell=recording_run,
                   build=recording_build, remove=recording_remove)
        by = {b["base"]: (b["opts"], b["patches"]) for b in recording_build.calls}
        self.assertEqual(by, {"17": (["-Dm=1"], []), "15": (["--c"], [])})

    def test_cell_error_is_broken_remove_runs_and_next_cell_runs(self):
        def flaky(target, module_dir, m, work):
            if target.n == 1:
                raise RuntimeError("boom\nsecond line " + "x" * 300)
            return cell("pass")
        out = matrix.run(manifest_with(needs=NEEDS_PATCH), MOD, installs(["17", "master"]), debug_patch=PATCH,
                         run_cell=flaky, build=recording_build, remove=recording_remove)
        self.assertEqual(recording_remove.calls, [1, 2])
        c = out["cells"]["17/debug"]
        self.assertEqual((c["outcome"], c["signature"], c["log"]), ("broken", None, ""))
        self.assertTrue(c["reason"].startswith("cell error: RuntimeError: boom second line"))
        self.assertLessEqual(len(c["reason"]), len("cell error: ") + 200)
        self.assertNotIn("\n", c["reason"])
        self.assertEqual(out["cells"]["master/debug"]["outcome"], "pass")

    def test_build_raising_other_exception_is_cell_error(self):
        out = matrix.run(manifest_with(needs=NEEDS_PATCH), MOD, installs(["17", "master"]), debug_patch=PATCH,
                         run_cell=must_not_run, build=raising(custom.CapReached), remove=must_not_run)
        self.assertEqual({c["outcome"] for c in out["cells"].values()}, {"broken"})
        self.assertTrue(out["cells"]["17/debug"]["reason"].startswith("cell error: CapReached:"))

    def test_run_cell_error_without_custom_build(self):
        out = matrix.run(manifest_with(expected={"15/debug": "pass"}), MOD, installs(["15", "17"]),
                         run_cell=raising(LookupError))
        self.assertEqual(out["cells"]["15/debug"]["outcome"], "broken")
        self.assertEqual(out["mismatches"], [{"target": "15/debug", "declared": "pass", "actual": "broken"}])

    def test_stale_install_runs(self):
        out = matrix.run(manifest_with(), MOD, installs(["17"], state="stale"), run_cell=fake({"17/debug": "pass"}))
        self.assertEqual(out["cells"]["17/debug"]["outcome"], "pass")

    def test_broken_against_declared_fail_is_mismatch(self):
        out = matrix.run(manifest_with(expected={"17/debug": "fail"}), MOD, installs(["17"]),
                         run_cell=fake({"17/debug": "broken"}))
        self.assertEqual(out["mismatches"], [{"target": "17/debug", "declared": "fail", "actual": "broken"}])

    def test_na_never_mismatches(self):
        out = matrix.run(manifest_with(expected={"17/debug": "fail"}, not_applicable={"17": "r"}), MOD,
                         installs(["17"]), run_cell=must_not_run)
        self.assertEqual(out["mismatches"], [])


class MatrixCliTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.job = Path(self.tmp.name)
        saved = {k: os.environ.get(k) for k in ("PGT_JOB", "PGT_ROOT")}
        os.environ.update(PGT_JOB=str(self.job), PGT_ROOT=str(self.job / "root"))
        self.addCleanup(lambda: [os.environ.pop(k, None) if v is None else os.environ.__setitem__(k, v)
                                 for k, v in saved.items()])
        self.mod = self.job / "mod"
        self.mod.mkdir()

    def write_manifest(self, **extra):
        data = {"kind": "regress", "module": "hackorum_t1", "tests": ["a"], "bug_checks": ["a"], **extra}
        (self.mod / "test.json").write_text(json.dumps(data))

    def call(self, *argv):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = cli.main(["matrix", *argv])
        return rc, out.getvalue(), err.getvalue()

    def save(self, names, state="ok"):
        config.save_builds({i.key: i for i in installs(names, state)})

    def test_exit_0_and_file_written(self):
        self.write_manifest(not_applicable={"17": "r"})
        self.save(["17"])
        rc, out, err = self.call("--module", str(self.mod))
        self.assertEqual((rc, err), (0, ""))
        self.assertEqual(out.splitlines()[0], "17/debug n/a")
        data = json.loads((self.job / "matrix.json").read_text())
        self.assertEqual(data["mismatches"], [])

    def test_exit_3_on_mismatch(self):
        self.write_manifest(expected={"17/debug": "pass"})
        self.save(["17"], state="missing")
        rc, out, err = self.call("--module", str(self.mod))
        self.assertEqual(rc, 3)
        self.assertIn("17/debug broken", out)
        self.assertIn("17/debug declared pass actual broken", out)

    def test_exit_2_on_bad_manifest(self):
        (self.mod / "test.json").write_text("{}")
        rc, out, err = self.call("--module", str(self.mod))
        self.assertEqual((rc, out), (2, ""))
        self.assertGreaterEqual(len(err.splitlines()), 1)
        self.assertFalse((self.job / "matrix.json").exists())

    def test_exit_2_removes_old_result(self):
        (self.job / "matrix.json").write_text("{}")
        (self.mod / "test.json").write_text("{}")
        rc, _, _ = self.call("--module", str(self.mod))
        self.assertEqual(rc, 2)
        self.assertFalse((self.job / "matrix.json").exists())

    def test_exit_2_on_missing_debug_patch(self):
        self.write_manifest(needs={"debug_patch": True})
        self.save(["17"])
        rc, out, err = self.call("--module", str(self.mod))
        self.assertEqual((rc, out, len(err.splitlines())), (2, "", 1))


if __name__ == "__main__":
    unittest.main()
