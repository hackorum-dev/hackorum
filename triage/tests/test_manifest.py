import json
import tempfile
import unittest
from pathlib import Path

from pgt import manifest

GOOD = {
    "kind": "tap",
    "module": "hackorum_t259928",
    "tests": ["001_rewind_minrecovery"],
    "bug_checks": ["standby rejoins after rewind"],
    "bug_log": None,
    "expected": {"15/debug": "fail", "master/release": "unknown"},
    "not_applicable": {"15": "slot sync does not exist before 17"},
    "needs": {"injection_points": False, "debug_patch": False, "build": None},
    "attempts": 1,
    "opts": {"regress": [], "temp_config": [], "extra_install": []},
}


class ManifestTest(unittest.TestCase):
    def bad(self, **changes):
        with self.assertRaises(manifest.ManifestError) as e:
            manifest.parse({**GOOD, **changes})
        return e.exception.errors

    def test_valid_manifest(self):
        m = manifest.parse(GOOD)
        self.assertEqual((m.kind, m.module, m.attempts), ("tap", "hackorum_t259928", 1))
        self.assertEqual(m.expected_for("17/debug"), "unknown")
        self.assertEqual(m.expected_for("15/debug"), "fail")
        self.assertEqual(m.tests, ["001_rewind_minrecovery"])
        self.assertFalse(m.needs.debug_patch)
        self.assertIsNone(m.needs.build)
        self.assertEqual(m.opts.regress, [])

    def test_rejects_paths_in_names(self):
        for field, value in [("module", "../x"), ("module", "hackorum_t1/../../etc"), ("tests", ["a/b"]), ("tests", ["../001"]), ("tests", [])]:
            with self.assertRaises(manifest.ManifestError):
                manifest.parse({**GOOD, field: value})

    def test_needs_a_way_to_tell_the_bug(self):
        with self.assertRaises(manifest.ManifestError):
            manifest.parse({**GOOD, "bug_checks": [], "bug_log": None})
        manifest.parse({**GOOD, "bug_checks": [], "bug_log": "TRAP: failed Assert"})

    def test_reports_every_error(self):
        with self.assertRaises(manifest.ManifestError) as e:
            manifest.parse({**GOOD, "kind": "shell", "attempts": 9, "bug_log": "("})
        self.assertEqual(len(e.exception.errors), 3)

    def test_unknown_key_and_bad_expected_value(self):
        for bad in [{**GOOD, "script": "x"}, {**GOOD, "expected": {"17/debug": "maybe"}}, {**GOOD, "expected": {"17": "fail"}}]:
            with self.assertRaises(manifest.ManifestError):
                manifest.parse(bad)

    def test_defaults(self):
        m = manifest.parse({"kind": "tap", "module": "hackorum_t1", "tests": ["a"], "bug_log": "x"})
        self.assertEqual(m.bug_checks, [])
        self.assertEqual(m.expected, {})
        self.assertEqual(m.not_applicable, {})
        self.assertEqual(m.attempts, 1)
        self.assertFalse(m.needs.injection_points)
        self.assertIsNone(m.needs.build)
        self.assertEqual((m.opts.regress, m.opts.temp_config, m.opts.extra_install), ([], [], []))

    def test_missing_required(self):
        data = {k: v for k, v in GOOD.items() if k not in ("kind", "module", "tests")}
        with self.assertRaises(manifest.ManifestError) as e:
            manifest.parse(data)
        self.assertEqual(len(e.exception.errors), 3)

    def test_wrong_types(self):
        for field, value in [
            ("tests", "001"), ("tests", [1]), ("attempts", True), ("attempts", 1.0),
            ("attempts", 0), ("module", 5), ("kind", None), ("bug_checks", "x"),
            ("bug_checks", [""]), ("bug_log", 3), ("expected", []), ("not_applicable", {"15": 1}),
            ("needs", []), ("needs", {"build": {"meson": []}}), ("needs", {"debug_patch": 1}),
            ("opts", {"regress": "x"}), ("opts", {"extra_install": ["contrib/Bad"]}),
            ("opts", {"extra_install": ["src/x"]}), ("opts", {"other": []}),
            ("expected", {"1/2/debug": "fail"}), ("not_applicable", {"a/b": "x"}),
        ]:
            with self.subTest(field=field, value=value):
                self.bad(**{field: value})

    def test_non_object_top_level(self):
        for data in ([], "x", None, 3):
            with self.assertRaises(manifest.ManifestError):
                manifest.parse(data)

    def test_valid_needs_build_and_extra_install(self):
        m = manifest.parse({**GOOD,
            "needs": {"build": {"meson": ["-Dx=y"], "configure": ["--with-x"]}},
            "opts": {"extra_install": ["contrib/pg_walinspect"]}})
        self.assertEqual(m.needs.build, {"meson": ["-Dx=y"], "configure": ["--with-x"]})
        self.assertEqual(m.opts.extra_install, ["contrib/pg_walinspect"])

    def test_regress_checks_must_be_tests(self):
        for kind in ("regress", "isolation"):
            base = {**GOOD, "kind": kind, "tests": ["a"]}
            manifest.parse({**base, "bug_checks": ["a"]})
            with self.assertRaises(manifest.ManifestError):
                manifest.parse({**base, "bug_checks": ["b"]})

    def test_tap_checks_are_free_text(self):
        manifest.parse({**GOOD, "bug_checks": ["a/b: weird (name)"]})

    def test_load(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d) / "test.json"
            p.write_text(json.dumps(GOOD))
            self.assertEqual(manifest.load(p).module, "hackorum_t259928")
            p.write_text("{nope")
            with self.assertRaises(manifest.ManifestError):
                manifest.load(p)
            with self.assertRaises(manifest.ManifestError):
                manifest.load(Path(d) / "missing.json")

    def test_empty_bug_log_is_one_error(self):
        for value in ("", "  \n"):
            self.assertEqual(self.bad(bug_log=value), ["bug_log must not be empty"])
            self.assertEqual(len(self.bad(bug_log=value, bug_checks=[])), 1)

    def test_deeply_nested_json_is_a_manifest_error(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d) / "test.json"
            p.write_text("[" * 100000 + "]" * 100000)
            with self.assertRaises(manifest.ManifestError):
                manifest.load(p)


if __name__ == "__main__":
    unittest.main()
