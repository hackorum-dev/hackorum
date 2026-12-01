import contextlib
import io
import os
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from pgt import builds, cli, config


class FakeRun:
    def __init__(self, fail=None):
        self.commands = []
        self.envs = []
        self.fail = fail

    def __call__(self, argv, cwd=None, env=None, stdout=None, stderr=None):
        self.commands.append(list(argv))
        self.envs.append(env)
        if self.fail == "raise":
            raise FileNotFoundError(argv[0])
        bad = self.fail not in (None, "raise") and list(argv)[:len(self.fail)] == self.fail
        return subprocess.CompletedProcess(argv, 1 if bad else 0)


def git(cwd, *args):
    return subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


class BuildsTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        tmp = Path(self._tmp.name)
        self.root = tmp / "root"
        self.root.mkdir()
        for name, val in (("PGT_ROOT", str(self.root)), ("PGT_JOB", str(tmp))):
            old = os.environ.get(name)
            os.environ[name] = val
            self.addCleanup(lambda n=name, o=old: os.environ.pop(n, None) if o is None else os.environ.__setitem__(n, o))
        work = tmp / "work"
        work.mkdir()
        git(work, "init", "-q", "-b", "REL_17_STABLE")
        git(work, "config", "user.email", "t@example.com")
        git(work, "config", "user.name", "t")
        (work / "f").write_text("1")
        git(work, "add", "f")
        git(work, "commit", "-q", "-m", "one")
        self.old = git(work, "rev-parse", "HEAD")
        git(work, "clone", "-q", "--mirror", str(work), str(self.root / "repo.git"))
        (work / "f").write_text("2")
        git(work, "commit", "-q", "-am", "two")
        self.new = git(work, "rev-parse", "HEAD")
        git(work, "push", "-q", str(self.root / "repo.git"), "REL_17_STABLE")

    def install(self, sha, state="ok"):
        inst = self.root / "inst" / "17" / "debug"
        (inst / "bin").mkdir(parents=True, exist_ok=True)
        (inst / "bin" / "postgres").write_text("")
        return config.Install("17", "debug", "17.1", sha, sha, "t", True, state, "", "", str(inst))

    def test_failed_compile_keeps_old_install_as_stale(self):
        config.save_builds({"17/debug": self.install(self.old)})
        fake = FakeRun(fail=["ninja", "-C"])
        installs = builds.refresh(only=["17"], flavors=["debug"], run=fake)
        self.assertEqual(installs["17/debug"].state, "stale")
        self.assertEqual(installs["17/debug"].sha, self.old)
        self.assertEqual(installs["17/debug"].src_sha, self.new)
        self.assertEqual(config.load_builds()["17/debug"].state, "stale")

    def test_failed_first_build_is_missing(self):
        fake = FakeRun(fail=["ninja"])
        self.assertEqual(builds.refresh(only=["17"], flavors=["debug"], run=fake)["17/debug"].state, "missing")

    def test_unchanged_head_runs_no_build(self):
        config.save_builds({"17/debug": self.install(self.new)})
        fake = FakeRun()
        builds.refresh(only=["17"], flavors=["debug"], run=fake)
        self.assertEqual([c for c in fake.commands if c[0] in ("meson", "ninja", "make")], [])

    def test_setup_runs_only_without_build_dir(self):
        config.save_builds({"17/debug": self.install(self.old)})
        b = self.root / "build" / "17" / "debug"
        b.mkdir(parents=True)
        (b / "build.ninja").write_text("")
        fake = FakeRun()
        builds.refresh(only=["17"], flavors=["debug"], run=fake)
        self.assertEqual([c[0] for c in fake.commands if c[0] in ("meson", "ninja")], ["ninja", "ninja", "ninja"])

    def test_fresh_build_runs_setup_and_succeeds(self):
        fake = FakeRun()
        installs = builds.refresh(only=["17"], flavors=["debug"], run=fake)
        self.assertEqual([c[0] for c in fake.commands], ["meson", "ninja", "ninja", "ninja"])
        i = installs["17/debug"]
        self.assertEqual((i.state, i.sha, i.src_sha, i.pg_version), ("ok", self.new, self.new, None))
        self.assertTrue((self.root / "build" / "17" / "debug.compile.log").exists())

    def test_compile_gets_ccache_env(self):
        fake = FakeRun()
        with mock.patch.dict(os.environ, {"PGT_CCACHE": "rw"}):
            builds.refresh(only=["17"], flavors=["debug"], run=fake)
        for c, env in zip(fake.commands, fake.envs):
            self.assertEqual((env["CC"], env["CCACHE_DIR"]), ("ccache gcc", str(self.root / "ccache")), c)

    def test_ccache_env_with_existing_build_dir(self):
        b = self.root / "build" / "17" / "debug"
        b.mkdir(parents=True)
        (b / "build.ninja").write_text("")
        fake = FakeRun()
        with mock.patch.dict(os.environ, {"PGT_CCACHE": "rw"}):
            builds.refresh(only=["17"], flavors=["debug"], run=fake)
        self.assertEqual(fake.commands[0][0], "ninja")
        self.assertEqual(fake.envs[0]["CCACHE_DIR"], str(self.root / "ccache"))

    def test_git_failure_keeps_other_versions(self):
        inst = self.install(self.old)
        old16 = config.Install("16", "debug", "16.1", "abc", "abc", "t", False, "ok", "", "", "")
        (self.root / "inst" / "16" / "debug" / "bin").mkdir(parents=True)
        (self.root / "inst" / "16" / "debug" / "bin" / "postgres").write_text("")
        config.save_builds({"16/debug": old16})
        installs = builds.refresh(only=["16", "17"], flavors=["debug"], run=FakeRun())
        self.assertEqual(installs["16/debug"].state, "stale")
        self.assertEqual(installs["16/debug"].sha, "abc")
        self.assertEqual(installs["17/debug"].state, "ok")
        saved = config.load_builds()
        self.assertEqual((saved["16/debug"].state, saved["17/debug"].state), ("stale", "ok"))

    def test_git_failure_without_install_is_missing(self):
        installs = builds.refresh(only=["16"], flavors=["debug"], run=FakeRun())
        self.assertEqual(installs["16/debug"].state, "missing")
        self.assertIn("16/debug", config.load_builds())

    def test_missing_tool_is_failed_step(self):
        installs = builds.refresh(only=["17"], flavors=["debug"], run=FakeRun(fail="raise"))
        self.assertEqual(installs["17/debug"].state, "missing")
        self.assertIn("17/debug", config.load_builds())

    def test_full_refresh_prunes_dropped_versions(self):
        dropped = config.Install("14", "debug", "14.1", "abc", "abc", "t", False, "ok", "", "", "")
        config.save_builds({"14/debug": dropped, "17/debug": self.install(self.new)})
        (self.root / "inst" / "14" / "debug").mkdir(parents=True)
        installs = builds.refresh(flavors=["debug"], run=FakeRun())
        self.assertNotIn("14/debug", installs)
        self.assertNotIn("14/debug", config.load_builds())
        self.assertIn("17/debug", config.load_builds())
        self.assertTrue((self.root / "inst" / "14" / "debug").is_dir())

    def test_refresh_with_only_keeps_dropped_versions(self):
        dropped = config.Install("14", "debug", "14.1", "abc", "abc", "t", False, "ok", "", "", "")
        config.save_builds({"14/debug": dropped})
        builds.refresh(only=["17"], flavors=["debug"], run=FakeRun())
        self.assertIn("14/debug", config.load_builds())

    def test_unknown_only_is_an_error(self):
        fake = FakeRun()
        err = io.StringIO()
        with contextlib.redirect_stderr(err), contextlib.redirect_stdout(io.StringIO()):
            rc = cli.main(["refresh", "--only", "17", "--only", "14"])
        self.assertEqual(rc, 2)
        self.assertEqual(len(err.getvalue().splitlines()), 1)
        self.assertIn("14", err.getvalue())
        self.assertFalse((self.root / "src").exists())
        self.assertFalse(builds.config.builds_path().exists())
        with self.assertRaises(ValueError):
            builds.refresh(only=["14"], run=fake)
        self.assertEqual(fake.commands, [])

    def test_interrupt_keeps_finished_versions_on_disk(self):
        old16 = config.Install("16", "debug", "16.1", self.old, self.old, "t", False, "ok", "", "", "")
        config.save_builds({"16/debug": old16, "17/debug": self.install(self.old)})
        git(self.root / "repo.git", "branch", "REL_16_STABLE", "REL_17_STABLE")

        def run(argv, **kw):
            if any("/17/" in a for a in map(str, argv)):
                raise KeyboardInterrupt
            return subprocess.CompletedProcess(argv, 0)

        with self.assertRaises(KeyboardInterrupt):
            builds.refresh(only=["16", "17"], flavors=["debug"], run=run)
        saved = config.load_builds()
        self.assertEqual(saved["16/debug"].sha, self.new)
        self.assertEqual(saved["17/debug"].sha, self.old)
