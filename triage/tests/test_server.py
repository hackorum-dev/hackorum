import dataclasses
import os
import shutil
import tempfile
import unittest
from pathlib import Path

from pgt import config, server


def install(version, flavor, root):
    return config.Install(
        version=version, flavor=flavor, pg_version="1.0", sha="a", src_sha="a",
        built_at="2026-01-01T00:00:00+00:00", injection_points=False, state="ok",
        src=f"{root}/src/{version}", build=f"{root}/build/{version}/{flavor}",
        inst=f"{root}/inst/{version}/{flavor}",
    )


class ServerPathsTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        saved = {k: os.environ.get(k) for k in ("PGT_ROOT", "PGT_JOB")}
        os.environ.update(PGT_ROOT=str(self.tmp / "root"), PGT_JOB=str(self.tmp / "job"))
        self.addCleanup(lambda: [os.environ.pop(k, None) if v is None else os.environ.__setitem__(k, v) for k, v in saved.items()])
        installs = [install(v, f, self.tmp) for v, f in (("15", "debug"), ("15", "release"), ("master", "release"))]
        config.save_builds({i.key: i for i in installs})

    def test_ports_are_distinct_and_stable(self):
        self.assertEqual(server.paths(config.parse_target("15")).port, 54000)
        self.assertEqual(server.paths(config.parse_target("15/release")).port, 54001)
        self.assertEqual(server.paths(config.parse_target("master/release")).port, 54011)

    def test_missing_install_is_a_lookup_error(self):
        with self.assertRaises(LookupError):
            server.paths(config.parse_target("18/release"))

    def test_custom_is_unavailable(self):
        with self.assertRaises(LookupError):
            server.paths(config.parse_target("custom:1"))

    def test_data_and_log_in_job(self):
        p = server.paths(config.parse_target("15/release"))
        self.assertEqual(p.data, self.tmp / "job" / "pgdata" / "15-release")
        self.assertEqual(p.log, self.tmp / "job" / "pgdata" / "15-release.log")

    def test_env(self):
        env = server.env(config.parse_target("15"))
        self.assertEqual(env["PGHOST"], "localhost")
        self.assertEqual(env["PGPORT"], "54000")
        self.assertEqual(env["PGDATABASE"], "postgres")
        self.assertTrue(env["PATH"].startswith(f"{self.tmp}/inst/15/debug/bin:"))
        self.assertEqual(env["PGDATA"], str(self.tmp / "job" / "pgdata" / "15-debug"))

    def test_missing_state_is_a_lookup_error(self):
        installs = config.load_builds()
        installs["15/debug"] = dataclasses.replace(installs["15/debug"], state="missing")
        config.save_builds(installs)
        with self.assertRaises(LookupError):
            server.paths(config.parse_target("15"))
