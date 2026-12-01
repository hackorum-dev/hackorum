import os
import tempfile
import unittest
from pathlib import Path

from pgt import config


class ConfigTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.root = Path(self._tmp.name) / "root"
        self.root.mkdir()
        self.job = Path(self._tmp.name) / "job"
        self.job.mkdir()
        for name, path in (("PGT_ROOT", self.root), ("PGT_JOB", self.job)):
            old = os.environ.get(name)
            os.environ[name] = str(path)
            self.addCleanup(self._restore, name, old)

    @staticmethod
    def _restore(name, old):
        if old is None:
            os.environ.pop(name, None)
        else:
            os.environ[name] = old

    def test_versions_in_file_order(self):
        self.assertEqual([v.name for v in config.versions()], ["15", "16", "17", "18", "19", "master"])
        self.assertEqual(config.versions()[0].build_system, "autoconf")
        self.assertFalse(config.versions()[1].injection_points)
        self.assertTrue(config.versions()[2].injection_points)

    def test_parse_target(self):
        self.assertEqual(config.parse_target("17"), config.Target("install", "17", "debug", None))
        self.assertEqual(config.parse_target("master/release").flavor, "release")
        self.assertEqual(config.parse_target("custom:2"), config.Target("custom", None, None, 2))
        for bad in ["17/fast", "99", "custom:x", "../17", ""]:
            with self.assertRaises(ValueError):
                config.parse_target(bad)

    def test_builds_roundtrip_is_atomic(self):
        install = config.Install(
            version="17", flavor="debug", pg_version="17.2", sha="abc", src_sha="def",
            built_at="2026-12-01T00:00:00Z", injection_points=True, state="ok",
            src="src/17", build="build/17-debug", inst="inst/17-debug",
        )
        self.assertEqual(install.key, "17/debug")
        self.assertEqual(config.load_builds(), {})
        config.save_builds({"17/debug": install})
        self.assertEqual(config.load_builds()["17/debug"], install)
        self.assertEqual([p.name for p in (self.root / "inst").iterdir()], ["builds.json"])

    def test_limits_default_and_from_env_json(self):
        self.assertEqual(config.limits(), {"custom_builds": 3, "build_timeout_s": 900, "bisect_steps": 12})
        (self.job / "env.json").write_text('{"limits": {"custom_builds": 1}}')
        self.assertEqual(config.limits()["custom_builds"], 1)
        self.assertEqual(config.limits()["bisect_steps"], 12)

    def test_job_defaults_to_cwd(self):
        del os.environ["PGT_JOB"]
        self.assertEqual(config.job(), Path.cwd())


if __name__ == "__main__":
    unittest.main()
