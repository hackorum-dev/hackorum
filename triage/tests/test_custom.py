import json
import os
import shutil
import subprocess
import tempfile
import time
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

from pgt import cli, config, custom, server


def git(*args, cwd):
    subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True,
                   env={**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t"})


class Fake:
    def __init__(self, fail_on=None, raises=None, installs=True):
        self.calls = []
        self.fail_on = fail_on
        self.raises = raises
        self.installs = installs

    def __call__(self, argv, cwd=None, env=None, stdout=None, stderr=None, timeout=None):
        self.calls.append(SimpleNamespace(argv=argv, cwd=cwd, env=env, timeout=timeout))
        if self.raises:
            raise self.raises
        bad = self.fail_on is not None and self.fail_on in argv[0]
        if not bad and self.installs and argv[-1] == "install":
            postgres = Path(argv[2]).parent / "inst" / "bin" / "postgres"
            postgres.parent.mkdir(parents=True, exist_ok=True)
            postgres.write_text("")
        return SimpleNamespace(returncode=1 if bad else 0)


def group_alive(pgid):
    found = []
    for stat in Path("/proc").glob("[0-9]*/stat"):
        try:
            fields = stat.read_text().rsplit(")", 1)[1].split()
        except OSError:
            continue
        if int(fields[2]) == pgid and fields[0] != "Z":
            found.append(stat.parent.name)
    return found


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        saved = {k: os.environ.get(k) for k in ("PGT_ROOT", "PGT_JOB", "PGT_ROLE")}
        os.environ.update(PGT_ROOT=str(self.tmp / "root"), PGT_JOB=str(self.tmp / "job"))
        os.environ.pop("PGT_ROLE", None)
        self.addCleanup(lambda: [os.environ.pop(k, None) if v is None else os.environ.__setitem__(k, v) for k, v in saved.items()])
        self.job = self.tmp / "job"
        self.job.mkdir()
        src = self.tmp / "src17"
        src.mkdir()
        git("init", "-q", cwd=src)
        (src / "debug.c").write_text("one\n")
        git("add", ".", cwd=src)
        git("commit", "-qm", "one", cwd=src)
        git("tag", "REL_17_4", cwd=src)
        (src / "debug.c").write_text("two\n")
        git("commit", "-qam", "two", cwd=src)
        self.head = subprocess.run(["git", "rev-parse", "HEAD"], cwd=src, capture_output=True, text=True).stdout.strip()
        self.old = subprocess.run(["git", "rev-parse", "REL_17_4"], cwd=src, capture_output=True, text=True).stdout.strip()
        inst = config.Install(
            version="17", flavor="debug", pg_version="1.0", sha=self.head, src_sha=self.head,
            built_at="2026-01-01T00:00:00+00:00", injection_points=True, state="ok",
            src=str(src), build=f"{self.tmp}/build/17/debug", inst=f"{self.tmp}/inst/17/debug",
        )
        config.save_builds({inst.key: inst})
        (self.job / "debug.patch").write_text(
            "--- a/debug.c\n+++ b/debug.c\n@@ -1 +1,2 @@\n-two\n+two\n+three\n")
        self.fake = Fake()

    def records(self):
        return json.loads((self.job / "custom_builds.json").read_text())


class CustomTest(Base):
    def test_fourth_agent_build_hits_the_cap(self):
        for _ in range(3):
            custom.build("17", why="needs 32k blocks", run=self.fake)
        with self.assertRaises(custom.CapReached):
            custom.build("17", why="again", run=self.fake)
        self.assertEqual(len(self.records()), 3)

    def test_failed_attempts_count_against_the_cap(self):
        for _ in range(3):
            with self.assertRaises(custom.BuildFailed):
                custom.build("17", why="x", run=Fake(fail_on="meson"))
        with self.assertRaises(custom.CapReached):
            custom.build("17", why="x", run=self.fake)
        self.assertEqual([r["n"] for r in self.records()], [1, 2, 3])

    def test_orchestrator_builds_are_outside_the_cap(self):
        for _ in range(5):
            custom.build("17", why="matrix", role="orchestrator", run=self.fake)
        self.assertEqual(custom.build("17", why="x", run=self.fake).n, 6)

    def test_role_from_environment(self):
        os.environ["PGT_ROLE"] = "bisect"
        self.addCleanup(os.environ.pop, "PGT_ROLE", None)
        self.assertEqual(custom.build("17", why="x", run=self.fake).role, "bisect")

    def test_why_is_required(self):
        with self.assertRaises(ValueError):
            custom.build("17", why="  ", run=self.fake)

    def test_bad_base(self):
        for base in ("nope", "18"):
            with self.assertRaises(ValueError):
                custom.build(base, why="x", run=self.fake)
        self.assertFalse((self.job / "custom_builds.json").exists())

    def test_failed_build_is_recorded(self):
        with self.assertRaises(custom.BuildFailed) as cm:
            custom.build("17", why="x", run=Fake(fail_on="meson"))
        self.assertTrue(Path(str(cm.exception)).name == "setup.log")
        self.assertFalse(self.records()[0]["ok"])

    def test_base_builds_the_recorded_head(self):
        b = custom.build("17", why="x", run=self.fake)
        self.assertEqual(b.sha, self.head)
        self.assertTrue(b.injection_points)
        self.assertEqual(Path(b.src, "debug.c").read_text(), "two\n")

    def test_base_with_revision_and_options(self):
        b = custom.build("17@REL_17_4", opts=["-Dblocksize=32"], patches=[], why="x", run=self.fake)
        self.assertEqual(b.sha, self.old)
        self.assertEqual(Path(b.src, "debug.c").read_text(), "one\n")
        argv = self.fake.calls[0].argv
        self.assertEqual(argv[:2], ["meson", "setup"])
        self.assertEqual(argv[-1], "-Dblocksize=32")

    def test_parent_revision(self):
        self.assertEqual(custom.build("17@HEAD^", why="x", run=self.fake).sha, self.old)

    def test_bad_revision_fails_and_is_recorded(self):
        with self.assertRaises(custom.BuildFailed):
            custom.build("17@nope", why="x", run=self.fake)
        self.assertFalse(self.records()[0]["ok"])
        self.assertEqual(self.fake.calls, [])

    def test_patch_is_applied(self):
        b = custom.build("17", patches=[self.job / "debug.patch"], why="x", run=self.fake)
        self.assertEqual(Path(b.src, "debug.c").read_text(), "two\nthree\n")
        self.assertEqual(b.patches, [str(self.job / "debug.patch")])

    def test_patch_that_does_not_apply(self):
        (self.job / "bad.patch").write_text("--- a/nothere.c\n+++ b/nothere.c\n@@ -1 +1 @@\n-a\n+b\n")
        with self.assertRaises(custom.BuildFailed) as cm:
            custom.build("17", patches=[self.job / "bad.patch"], why="x", run=self.fake)
        self.assertTrue(str(cm.exception).endswith("git.log"))
        self.assertEqual(self.fake.calls, [])
        self.assertFalse(self.records()[0]["ok"])

    def test_steps_use_recipe_env_and_shrinking_timeout(self):
        with mock.patch.dict(os.environ, {"PGT_CCACHE": "rw"}):
            custom.build("17", why="x", run=self.fake)
        self.assertEqual([c.argv[0] for c in self.fake.calls], ["meson", "ninja", "ninja", "ninja"])
        self.assertTrue(all(c.env["CCACHE_DIR"] == str(self.tmp / "root" / "ccache") for c in self.fake.calls))
        self.assertTrue(all(0 < c.timeout <= 900 for c in self.fake.calls))

    def test_timeout_becomes_build_failed(self):
        with self.assertRaises(custom.BuildFailed):
            custom.build("17", why="x", run=Fake(raises=subprocess.TimeoutExpired("meson", 1)))
        self.assertFalse(self.records()[0]["ok"])

    def test_oserror_becomes_build_failed(self):
        with self.assertRaises(custom.BuildFailed):
            custom.build("17", why="x", run=Fake(raises=FileNotFoundError("meson")))

    def test_unexpected_error_is_recorded(self):
        with mock.patch("pgt.custom.recipe.compile", side_effect=KeyError("boom")):
            with self.assertRaises(custom.BuildFailed) as cm:
                custom.build("17", why="x", run=self.fake)
        self.assertIsInstance(cm.exception.__cause__, KeyError)
        self.assertTrue(Path(str(cm.exception)).is_file())
        self.assertFalse(self.records()[0]["ok"])

    def test_missing_git_is_recorded(self):
        with mock.patch("pgt.custom.subprocess.run", side_effect=FileNotFoundError("git")):
            with self.assertRaises(custom.BuildFailed):
                custom.build("17", why="x", run=self.fake)
        self.assertFalse(self.records()[0]["ok"])

    def test_install_location_options_are_rejected(self):
        bad = (["--prefix=/x"], ["--prefix", "/x"], ["-Dprefix=/x"], ["-D", "prefix=/x"], ["-D prefix=/x"],
               ["--libdir=/x"], ["-Dbindir=/x"], ["--exec-prefix=/x"], ["-Dsysconfdir=/x"], ["-Dincludedir=/x"])
        for opts in bad:
            with self.assertRaises(ValueError, msg=opts):
                custom.build("17", opts=opts, why="x", run=self.fake)
        self.assertFalse((self.job / "custom_builds.json").exists())

    def test_other_options_pass_through(self):
        custom.build("17", opts=["-Dblocksize=32", "-Dprefix_foo=1", "--with-blocksize=32"], why="x", run=self.fake)
        self.assertEqual(self.fake.calls[0].argv[-3:], ["-Dblocksize=32", "-Dprefix_foo=1", "--with-blocksize=32"])

    def test_lookup_and_remove(self):
        b = custom.build("17", why="x", run=self.fake)
        self.assertEqual(custom.lookup(1).inst, b.inst)
        custom.remove(1)
        for d in (b.src, b.build, b.inst):
            self.assertFalse(Path(d).exists())
        with self.assertRaises(LookupError):
            custom.lookup(1)
        rec = self.records()[0]
        self.assertTrue(rec["removed"])
        self.assertTrue(rec["ok"])

    def test_lookup_ignores_recorded_paths(self):
        outside = self.tmp / "outside"
        (outside / "bin").mkdir(parents=True)
        (outside / "keep").write_text("")
        custom.build("17", why="x", run=self.fake)
        records = self.records()
        records[0].update(src=str(outside), build=str(outside), inst=str(outside))
        (self.job / "custom_builds.json").write_text(json.dumps(records))
        b = custom.lookup(1)
        self.assertEqual(b.inst, str(self.job / "custom" / "1" / "inst"))
        self.assertEqual(b.src, str(self.job / "custom" / "1" / "src"))
        custom.remove(1)
        self.assertTrue((outside / "keep").is_file())
        self.assertFalse((self.job / "custom" / "1" / "inst").exists())

    def test_remove_does_not_follow_symlinks(self):
        outside = self.tmp / "outside"
        (outside / "inst").mkdir(parents=True)
        custom.build("17", why="x", run=self.fake)
        shutil.rmtree(self.job / "custom" / "1" / "inst")
        (self.job / "custom" / "1" / "inst").symlink_to(outside / "inst")
        custom.remove(1)
        self.assertTrue((outside / "inst").is_dir())

    def test_bad_numbers(self):
        custom.build("17", why="x", run=self.fake)
        for n in (0, -1, True, "1"):
            with self.assertRaises(LookupError, msg=n):
                custom.lookup(n)
            with self.assertRaises(LookupError, msg=n):
                custom.remove(n)

    def test_install_without_postgres_fails(self):
        for opts in (["prefix=/x"], ["--pref=/x"], ["--sbindir=/x"], ["--native-file=/x"]):
            with self.assertRaises(custom.BuildFailed, msg=opts):
                custom.build("17", opts=opts, why="x", role="orchestrator", run=Fake(installs=False))
        self.assertFalse(any(r["ok"] for r in self.records()))

    def test_revision_cannot_be_an_option(self):
        real = subprocess.run
        seen = []

        def spy(argv, *a, **k):
            seen.append(list(argv))
            return real(argv, *a, **k)

        with mock.patch("pgt.custom.subprocess.run", spy), self.assertRaises(custom.BuildFailed):
            custom.build("17@--all", why="x", run=self.fake)
        rev_parse = next(a for a in seen if a[1] == "rev-parse")
        self.assertEqual(rev_parse[-2:], ["--end-of-options", "--all^{commit}"])

    def test_lookup_failed_and_unknown(self):
        with self.assertRaises(custom.BuildFailed):
            custom.build("17", why="x", run=Fake(fail_on="meson"))
        for n in (1, 2):
            with self.assertRaises(LookupError):
                custom.lookup(n)

    def test_server_paths(self):
        custom.build("17", why="x", run=self.fake)
        custom.build("17", why="y", run=self.fake)
        p = server.paths(config.parse_target("custom:2"))
        b = custom.lookup(2)
        self.assertEqual((p.inst, p.src, p.build, p.sha), (b.inst, b.src, b.build, b.sha))
        self.assertEqual(p.port, 54102)
        self.assertTrue(p.injection_points)
        self.assertEqual(p.data, self.job / "pgdata" / "custom-2")
        self.assertEqual(p.log, self.job / "pgdata" / "custom-2.log")

    def test_server_paths_unknown(self):
        with self.assertRaises(LookupError):
            server.paths(config.parse_target("custom:1"))

    def test_stopall_ignores_idle_custom_dirs(self):
        custom.build("17", why="x", run=self.fake)
        (self.job / "pgdata" / "custom-1").mkdir(parents=True)
        server.stopall()


class StepRunnerTest(unittest.TestCase):
    def test_timeout_kills_the_whole_group(self):
        with tempfile.TemporaryDirectory() as d:
            pidfile = Path(d) / "pid"
            with open(Path(d) / "log", "w") as f:
                with self.assertRaises(subprocess.TimeoutExpired):
                    custom._run_step(["sh", "-c", f"sleep 30 & sleep 30 & echo $$ > {pidfile}; wait"], d,
                                     dict(os.environ), f, subprocess.STDOUT, 1)
            pgid = int(pidfile.read_text())
        for _ in range(50):
            if not group_alive(pgid):
                break
            time.sleep(0.1)
        self.assertEqual(group_alive(pgid), [])

    def test_exit_code(self):
        with tempfile.TemporaryDirectory() as d, open(Path(d) / "log", "w") as f:
            self.assertEqual(custom._run_step(["sh", "-c", "exit 3"], d, dict(os.environ), f, subprocess.STDOUT, 10).returncode, 3)


class CustomCliTest(Base):
    def run_cli(self, *args):
        import contextlib
        import io
        err = io.StringIO()
        out = io.StringIO()
        real = custom.build
        custom.build = lambda *a, **k: real(*a, run=self.fake, **k)
        with contextlib.redirect_stderr(err), contextlib.redirect_stdout(out):
            try:
                code = cli.main(["build", *args])
            except SystemExit as e:
                code = e.code
            finally:
                custom.build = real
        return code, out.getvalue(), err.getvalue()

    def test_success(self):
        self.assertEqual(self.run_cli("--base", "17", "--why", "x", "--opt=-Dblocksize=32"), (0, "custom:1\n", ""))

    def test_opt_forms(self):
        for form in (["--opt", "-Dblocksize=32"], ["--opt=-Dblocksize=32"], ["--opt", "--with-blocksize=32"]):
            self.fake = Fake()
            self.assertEqual(self.run_cli("--base", "17", "--why", "x", *form)[0], 0)
            self.assertEqual(self.fake.calls[0].argv[-1], form[-1].removeprefix("--opt="))

    def test_prefix_option_exit_2(self):
        code, _, err = self.run_cli("--base", "17", "--why", "x", "--opt", "--prefix=/x")
        self.assertEqual((code, len(err.strip().splitlines())), (2, 1))

    def test_internal_error_exit_1(self):
        with mock.patch("pgt.custom.recipe.compile", side_effect=KeyError("boom")):
            code, _, err = self.run_cli("--base", "17", "--why", "x")
        self.assertEqual((code, len(err.strip().splitlines())), (1, 1))
        self.assertNotIn("Traceback", err)

    def test_failure_prints_log(self):
        self.fake = Fake(fail_on="meson")
        code, out, err = self.run_cli("--base", "17", "--why", "x")
        self.assertEqual((code, out), (1, ""))
        self.assertTrue(err.strip().endswith("setup.log"))

    def test_usage_errors(self):
        for args in (["--base", "17"], ["--base", "zz", "--why", "x"], ["--base", "17", "--why", " "]):
            code, _, err = self.run_cli(*args)
            self.assertEqual(code, 2)
            self.assertEqual(len(err.strip().splitlines()), 1, err)

    def test_cap(self):
        for _ in range(3):
            self.run_cli("--base", "17", "--why", "x")
        code, _, err = self.run_cli("--base", "17", "--why", "x")
        self.assertEqual((code, len(err.strip().splitlines())), (2, 1))
