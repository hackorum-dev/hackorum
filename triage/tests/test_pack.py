import contextlib
import io
import json
import subprocess
import tempfile
import unittest
from pathlib import Path

from pgt import cli, config, manifest, pack


def mf(**over):
    data = {"kind": "regress", "module": "hackorum_t254423", "tests": ["trgm_threshold"],
            "bug_checks": ["trgm_threshold"], "opts": {"extra_install": ["contrib/pg_trgm"]}, **over}
    return manifest.parse(data)


def file_diff(path, mode="100644", body="select 1;"):
    return (f"diff --git a/{path} b/{path}\nnew file mode {mode}\nindex 0000000..1111111\n"
            f"--- /dev/null\n+++ b/{path}\n@@ -0,0 +1 @@\n+{body}\n")


def patch_text(*diffs):
    return "From abc Mon Sep 17 00:00:00 2001\nSubject: [PATCH] x\n\n---\n" + "".join(diffs) + "-- \n2.40.0\n"


MOD = "src/test/modules/hackorum_t7"


class ModuleFilesTest(unittest.TestCase):
    def test_regress_module_files(self):
        files = pack.module_files(mf())
        self.assertIn("REGRESS = trgm_threshold\n", files["Makefile"])
        self.assertIn("EXTRA_INSTALL = contrib/pg_trgm\n", files["Makefile"])
        self.assertIn("subdir = src/test/modules/hackorum_t254423\n", files["Makefile"])
        self.assertIn("'regress': {", files["meson.build"])
        self.assertNotIn("'tap'", files["meson.build"])

    def test_regress_exact_text(self):
        files = pack.module_files(mf())
        self.assertEqual(files["Makefile"].splitlines()[:5], [
            "# src/test/modules/hackorum_t254423/Makefile", "", "REGRESS = trgm_threshold",
            "EXTRA_INSTALL = contrib/pg_trgm", ""])
        self.assertEqual(files["meson.build"], """tests += {
  'name': 'hackorum_t254423',
  'sd': meson.current_source_dir(),
  'bd': meson.current_build_dir(),
  'regress': {
    'sql': [
      'trgm_threshold',
    ],
  },
}
""")

    def test_tap_with_injection_points_sets_env(self):
        m = mf(kind="tap", tests=["001_name"], bug_checks=["x"], needs={"injection_points": True}, opts={})
        files = pack.module_files(m)
        self.assertIn("'enable_injection_points': get_option('injection_points') ? 'yes' : 'no'", files["meson.build"])
        self.assertIn("TAP_TESTS = 1\n", files["Makefile"])
        self.assertIn("'t/001_name.pl',", files["meson.build"])
        self.assertNotIn("EXTRA_INSTALL", files["Makefile"])

    def test_tap_without_injection_points_has_no_env(self):
        m = mf(kind="tap", tests=["001_name"], bug_checks=["x"], opts={})
        self.assertNotIn("'env'", pack.module_files(m)["meson.build"])

    def test_isolation(self):
        files = pack.module_files(mf(kind="isolation", tests=["a", "b"], bug_checks=["a"], opts={}))
        self.assertIn("ISOLATION = a b\n", files["Makefile"])
        self.assertIn("'isolation': {\n    'specs': [\n      'a',\n      'b',\n    ],\n  },\n", files["meson.build"])

    def test_ascii_only(self):
        for text in pack.module_files(mf()).values():
            text.encode("ascii")


class ExtractTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.dir = Path(self.tmp.name)

    def extract(self, text, dest=None):
        patch = self.dir / "t.patch"
        patch.write_text(text)
        return pack.extract(patch, dest or self.dir / "verify")

    def tree(self):
        return sorted(p.relative_to(self.dir) for p in self.dir.rglob("*") if p.name != "t.patch")

    def rejected(self, text):
        before = self.tree()
        with self.assertRaises(ValueError):
            self.extract(text)
        after = self.tree()
        self.assertIn(after, (before, sorted(before + [Path("verify")])))

    def test_success_skips_registration_files(self):
        text = patch_text(file_diff("src/test/modules/Makefile"), file_diff(f"{MOD}/sql/a.sql"),
                          file_diff("src/test/modules/meson.build"))
        mod = self.extract(text)
        self.assertEqual(mod, self.dir / "verify" / MOD)
        self.assertEqual((mod / "sql" / "a.sql").read_text(), "select 1;\n")
        self.assertFalse((self.dir / "verify" / "src" / "test" / "modules" / "Makefile").exists())

    def test_dest_inside_a_git_repository(self):
        subprocess.run(["git", "init", "-q", str(self.dir / "repo")], check=True)
        dest = self.dir / "repo" / "sub" / "verify"
        mod = self.extract(patch_text(file_diff(f"{MOD}/a")), dest)
        self.assertTrue((mod / "a").is_file())

    def test_dest_is_recreated(self):
        stale = self.dir / "verify" / "stale"
        stale.parent.mkdir()
        stale.write_text("x")
        self.extract(patch_text(file_diff(f"{MOD}/a")))
        self.assertFalse(stale.exists())

    def test_rejects_file_outside_module(self):
        self.rejected(patch_text(file_diff(f"{MOD}/a"), file_diff("src/backend/evil.c")))

    def test_rejects_two_modules(self):
        self.rejected(patch_text(file_diff(f"{MOD}/a"), file_diff("src/test/modules/hackorum_t8/a")))

    def test_rejects_dotdot(self):
        self.rejected(patch_text(file_diff(f"{MOD}/../../../../evil")))

    def test_rejects_symlink(self):
        self.rejected(patch_text(file_diff(f"{MOD}/a", mode="120000", body="/etc/passwd")))

    def test_rejects_rename(self):
        self.rejected(patch_text(file_diff(f"{MOD}/a"),
                                 f"diff --git a/src/x b/{MOD}/b\nsimilarity index 100%\n"
                                 f"rename from src/x\nrename to {MOD}/b\n"))

    def test_rejects_quoted_header(self):
        self.rejected(patch_text(file_diff(f"{MOD}/a"),
                                 'diff --git "a/src/backend/ev\\tl.c" "b/src/backend/ev\\tl.c"\n'))

    def test_rejects_differing_header_paths(self):
        self.rejected(patch_text(file_diff(f"{MOD}/a"),
                                 f"diff --git a/{MOD}/b b/src/backend/evil.c\n"))

    def test_rejects_traditional_section_outside_module(self):
        self.rejected(patch_text(file_diff(f"{MOD}/a"),
                                 "--- /dev/null\n+++ b/src/backend/evil.c\n@@ -0,0 +1 @@\n+x\n"))

    def test_hunk_content_looking_like_header_is_content(self):
        text = patch_text(f"diff --git a/{MOD}/a b/{MOD}/a\nnew file mode 100644\nindex 0000000..1111111\n"
                          f"--- /dev/null\n+++ b/{MOD}/a\n@@ -0,0 +1,2 @@\n+++ b/x\n+rename from y\n")
        self.assertEqual((self.extract(text) / "a").read_text(), "++ b/x\nrename from y\n")

    def test_rejects_no_module(self):
        self.rejected(patch_text(file_diff("src/test/modules/Makefile")))

    def test_rejects_module_file_named_like_directory_level(self):
        self.rejected(patch_text(file_diff("src/test/modules/hackorum_t7")))


class PackSymlinkTest(unittest.TestCase):
    def setUp(self):
        import os
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.job = Path(self.tmp.name)
        saved = {k: os.environ.get(k) for k in ("PGT_JOB", "PGT_ROOT")}
        os.environ.update(PGT_JOB=str(self.job), PGT_ROOT=str(self.job / "root"))
        self.addCleanup(lambda: [os.environ.pop(k, None) if v is None else os.environ.__setitem__(k, v)
                                 for k, v in saved.items()])
        self.mod = self.job / "test"
        (self.mod / "sql").mkdir(parents=True)
        (self.mod / "test.json").write_text(json.dumps(
            {"kind": "regress", "module": "hackorum_t7", "tests": ["a"], "bug_checks": ["a"]}))
        secret = self.job / "secret"
        secret.write_text("secret")
        (self.mod / "sql" / "a.sql").symlink_to(secret)

    def test_pack_rejects_symlink(self):
        m = manifest.load(self.mod / "test.json")
        with self.assertRaisesRegex(ValueError, "a.sql"):
            pack.pack(self.mod, m)
        self.assertFalse((self.job / "test.patch").exists())
        self.assertFalse((self.job / "pack").exists())

    def test_cli_one_line(self):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = cli.main(["pack"])
        self.assertEqual((rc, out.getvalue(), len(err.getvalue().splitlines())), (2, "", 1))
        self.assertFalse((self.job / "test.patch").exists())


class PackRoundTripTest(unittest.TestCase):
    def setUp(self):
        import os
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.job = Path(self.tmp.name) / "job"
        root = Path(self.tmp.name) / "root"
        saved = {k: os.environ.get(k) for k in ("PGT_JOB", "PGT_ROOT")}
        os.environ.update(PGT_JOB=str(self.job), PGT_ROOT=str(root))
        self.addCleanup(lambda: [os.environ.pop(k, None) if v is None else os.environ.__setitem__(k, v)
                                 for k, v in saved.items()])
        src = Path(self.tmp.name) / "src"
        mods = src / "src" / "test" / "modules"
        mods.mkdir(parents=True)
        (mods / "Makefile").write_text("SUBDIRS = \\\n\t\t  plsample\n")
        (mods / "meson.build").write_text("subdir('plsample')\n")
        env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t",
               "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t"}
        for args in (["init", "-q"], ["add", "."], ["commit", "-qm", "x"]):
            subprocess.run(["git", *args], cwd=src, env=env, check=True, capture_output=True)
        i = config.Install("master", "debug", "1", "a", "a", "t", True, "ok", str(src), "", "")
        config.save_builds({i.key: i})
        self.mod = self.job / "test"
        (self.mod / "sql").mkdir(parents=True)
        (self.mod / "test.json").write_text(json.dumps(
            {"kind": "regress", "module": "hackorum_t7", "tests": ["a"], "bug_checks": ["a"]}))
        (self.mod / "sql" / "a.sql").write_text("select 1;\n")

    def test_latin1_file_round_trips(self):
        data = b"select '\xe9t\xe9';\n-- caf\xe9\n"
        (self.mod / "sql" / "a.sql").write_bytes(data)
        patch = pack.pack(self.mod, manifest.load(self.mod / "test.json"))
        mod = pack.extract(patch, self.job / "verify")
        self.assertEqual((mod / "sql" / "a.sql").read_bytes(), data)

    def test_name_with_space_fails_at_pack(self):
        (self.mod / "sql" / "a b.sql").write_text("select 1;\n")
        with self.assertRaisesRegex(ValueError, "cannot be packed"):
            pack.pack(self.mod, manifest.load(self.mod / "test.json"))
        self.assertFalse((self.job / "test.patch").exists())
        self.assertFalse((self.job / "pack").exists())


class CliTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.job = Path(self.tmp.name)
        import os
        saved = {k: os.environ.get(k) for k in ("PGT_JOB", "PGT_ROOT")}
        os.environ.update(PGT_JOB=str(self.job), PGT_ROOT=str(self.job / "root"))
        self.addCleanup(lambda: [os.environ.pop(k, None) if v is None else os.environ.__setitem__(k, v)
                                 for k, v in saved.items()])
        (self.job / "test").mkdir()

    def call(self, *argv):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = cli.main(list(argv))
        return rc, out.getvalue(), err.getvalue()

    def write_manifest(self, module="hackorum_t7"):
        data = {"kind": "regress", "module": module, "tests": ["a"], "bug_checks": ["a"]}
        (self.job / "test" / "test.json").write_text(json.dumps(data))

    def test_pack_without_install_is_one_line(self):
        self.write_manifest()
        rc, out, err = self.call("pack")
        self.assertEqual((rc, out, len(err.splitlines())), (2, "", 1))
        self.assertFalse((self.job / "pack").exists())

    def test_pack_bad_manifest(self):
        (self.job / "test" / "test.json").write_text("{}")
        rc, out, err = self.call("pack")
        self.assertEqual((rc, out), (2, ""))
        self.assertTrue(err)

    def test_matrix_without_patch(self):
        self.write_manifest()
        rc, out, err = self.call("matrix")
        self.assertEqual((rc, out), (2, ""))
        self.assertIn("pgt pack", err)

    def test_matrix_module_name_mismatch(self):
        self.write_manifest("hackorum_t8")
        (self.job / "test.patch").write_text(patch_text(file_diff(f"{MOD}/a")))
        rc, out, err = self.call("matrix")
        self.assertEqual((rc, out, len(err.splitlines())), (2, "", 1))
        self.assertFalse((self.job / "matrix.json").exists())

    def test_matrix_rejected_patch(self):
        self.write_manifest()
        (self.job / "test.patch").write_text(patch_text(file_diff("src/backend/evil.c")))
        rc, out, err = self.call("matrix")
        self.assertEqual((rc, out, len(err.splitlines())), (2, "", 1))


if __name__ == "__main__":
    unittest.main()
