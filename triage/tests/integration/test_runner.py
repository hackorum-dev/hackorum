import contextlib
import dataclasses
import io
import json
import os
import time
import unittest
from pathlib import Path

from pgt import cli, config, manifest, outcome, runner

from .trial import trial_job, trial_root

MODULES = Path(__file__).resolve().parent / "modules"


def pids_with_cwd_under(job):
    found = []
    for entry in Path("/proc").iterdir():
        if not entry.name.isdigit():
            continue
        try:
            cwd = os.readlink(entry / "cwd")
            comm = (entry / "comm").read_text().strip()
        except OSError:
            continue
        if comm == "postgres" and Path(cwd).is_relative_to(job):
            found.append(int(entry.name))
    return found


class RunnerRulesTest(unittest.TestCase):
    def test_nonzero_exit_without_failed_check_is_not_clean(self):
        parsed = outcome.Parsed(failed=[], skipped_all=False, clean_end=True)
        self.assertFalse(runner.with_exit_status(parsed, 1).clean_end)
        self.assertTrue(runner.with_exit_status(parsed, 0).clean_end)
        failed = outcome.Parsed(failed=["x"], skipped_all=False, clean_end=True)
        self.assertTrue(runner.with_exit_status(failed, 1).clean_end)

    def test_attempts_rule(self):
        def a(o):
            return runner.Attempt(o, None, "")
        self.assertEqual(runner.combine([a("pass"), a("fail"), a("broken")]).outcome, "fail")
        self.assertEqual(runner.combine([a("pass"), a("broken"), a("pass")]).outcome, "broken")
        self.assertEqual(runner.combine([a("pass"), a("skip")]).outcome, "skip")
        self.assertEqual(runner.combine([a("skip"), a("pass")]).outcome, "pass")


def main(*argv):
    out, err = io.StringIO(), io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        rc = cli.main(list(argv))
    return rc, out.getvalue(), err.getvalue()


def pids_with_cwd_under_any(job, comms):
    found = []
    for entry in Path("/proc").iterdir():
        if not entry.name.isdigit():
            continue
        try:
            cwd = os.readlink(entry / "cwd")
            comm = (entry / "comm").read_text().strip()
        except OSError:
            continue
        if comm in comms and Path(cwd).is_relative_to(job):
            found.append(int(entry.name))
    return found


class TestCommandTest(unittest.TestCase):
    def test_missing_module_returns_2(self):
        rc, out, err = main("test", "17", "--module", "/nonexistent")
        self.assertEqual((rc, out), (2, ""))
        self.assertEqual(len(err.splitlines()), 1)


class RunnerIntegrationTest(unittest.TestCase):
    def setUp(self):
        trial_root(self)
        self.job = trial_job(self)

    def run_module(self, name, version, needs_injection_points=False):
        module = MODULES / name
        m = manifest.load(module / "test.json")
        if needs_injection_points:
            m = dataclasses.replace(m, needs=dataclasses.replace(m.needs, injection_points=True))
        target = config.parse_target(version)
        return runner.run(target, module, m, self.job / "work" / f"{version}-debug")

    def test_tap_pass_and_fail(self):
        self.assertEqual(self.run_module("tap_pass", "17").outcome, "pass")
        cell = self.run_module("tap_fail", "17")
        self.assertEqual(cell.outcome, "fail")
        self.assertEqual(cell.signature.checks, ["bug shows"])
        self.assertEqual(cell.log, "logs/17-debug.txt")
        self.assertTrue((self.job / cell.log).is_file())

    def test_failure_outside_declared_checks_is_broken(self):
        cell = self.run_module("tap_broken", "17")
        self.assertEqual(cell.outcome, "broken")
        self.assertIsNone(cell.signature)

    def test_crash_is_fail_with_crash_class(self):
        cell = self.run_module("tap_crash", "17")
        self.assertEqual(cell.outcome, "fail")
        self.assertEqual(cell.signature.crash, "signal: 6")

    def test_tap_on_15(self):
        cell = self.run_module("tap_crash", "15")
        self.assertEqual(cell.outcome, "fail")
        self.assertEqual(cell.signature.crash, "signal: 6")
        self.assertEqual(self.run_module("tap_fail", "15").outcome, "fail")
        self.assertEqual(self.run_module("tap_pass", "15").outcome, "pass")

    def test_leftover_postmaster_is_stopped(self):
        self.run_module("tap_leak", "17")
        self.assertEqual(pids_with_cwd_under(self.job), [])
        self.assertEqual(self.run_module("tap_pass", "17").outcome, "pass")

    def test_regress_and_isolation_fail_on_15_and_master(self):
        for ver in ["15", "master"]:
            cell = self.run_module("regress_fail", ver)
            self.assertEqual((cell.outcome, cell.signature.checks), ("fail", ["one"]))
            self.assertIsNotNone(cell.signature.diff_sha)
            self.assertEqual(self.run_module("iso_fail", ver).outcome, "fail")

    def test_needs_injection_points_skips_where_missing(self):
        self.assertEqual(self.run_module("tap_pass", "16", needs_injection_points=True).outcome, "skip")

    def test_fixtures_stay_clean(self):
        before = sorted(p for p in MODULES.rglob("*"))
        self.run_module("regress_fail", "17")
        self.assertEqual(sorted(p for p in MODULES.rglob("*")), before)

    def test_timeout_is_broken_and_cleans_up(self):
        started = time.monotonic()
        module = MODULES / "tap_hang"
        cell = runner.run(config.parse_target("17"), module, manifest.load(module / "test.json"),
                          self.job / "work" / "17-debug", timeout=8)
        self.assertEqual(cell.outcome, "broken")
        self.assertLess(time.monotonic() - started, 60)
        self.assertEqual(pids_with_cwd_under_any(self.job, {"postgres", "prove", "perl"}), [])
        self.assertEqual(self.run_module("tap_pass", "17").outcome, "pass")


class TestCommandIntegrationTest(unittest.TestCase):
    def setUp(self):
        trial_root(self)
        self.job = trial_job(self)

    def test_exit_codes(self):
        rc, out, _ = main("test", "17", "--module", str(MODULES / "tap_pass"))
        self.assertEqual(rc, 0)
        self.assertEqual(json.loads(out)["outcome"], "pass")
        rc, out, _ = main("test", "17", "--module", str(MODULES / "tap_fail"))
        self.assertEqual((rc, json.loads(out)["outcome"]), (1, "fail"))
        rc, out, _ = main("test", "17", "--module", str(MODULES / "tap_broken"))
        self.assertEqual((rc, json.loads(out)["outcome"]), (2, "broken"))

    def test_bad_manifest_prints_one_line_per_error(self):
        bad = self.job / "bad"
        bad.mkdir()
        (bad / "test.json").write_text(json.dumps({"kind": "nope", "module": "x", "tests": ["a"], "bug_checks": ["a"]}))
        with self.assertRaises(manifest.ManifestError) as ctx:
            manifest.load(bad / "test.json")
        rc, out, err = main("test", "17", "--module", str(bad))
        self.assertEqual((rc, out), (2, ""))
        self.assertEqual(len(err.splitlines()), len(ctx.exception.errors))
        self.assertGreaterEqual(len(ctx.exception.errors), 2)

    def test_missing_install_returns_2(self):
        rc, out, err = main("test", "17/release", "--module", str(MODULES / "tap_pass"))
        self.assertEqual((rc, out), (2, ""))
        self.assertEqual(len(err.splitlines()), 1)
