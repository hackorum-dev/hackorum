import os
import signal
import time
import subprocess
import unittest

from pgt import config, server

from .trial import trial_job, trial_root


class ServerIntegrationTest(unittest.TestCase):
    def setUp(self):
        trial_root(self)
        self.job = trial_job(self)

    def test_start_psql_stopall(self):
        target = config.parse_target("17")
        server.start(target)
        r = subprocess.run(["psql", "-X", "-Atc", "select 1"], env={**os.environ, **server.env(target)},
                           capture_output=True, text=True)
        self.assertEqual(r.stdout.strip(), "1", r.stderr)
        server.stopall()
        self.assertEqual(list(self.job.glob("pgdata/*/postmaster.pid")), [])

    def test_stop_after_sigkill(self):
        target = config.parse_target("17")
        server.start(target)
        pidfile = self.job / "pgdata" / "17-debug" / "postmaster.pid"
        pid = int(pidfile.read_text().splitlines()[0])
        self.addCleanup(lambda: os.path.exists(f"/proc/{pid}") and os.kill(pid, signal.SIGKILL))
        os.kill(pid, signal.SIGKILL)
        deadline = time.time() + 30
        while time.time() < deadline:
            try:
                with open(f"/proc/{pid}/stat") as f:
                    if f.read().rsplit(")", 1)[1].split()[0] == "Z":
                        break
            except FileNotFoundError:
                break
            time.sleep(0.1)
        time.sleep(2)
        server.stopall()
        self.assertEqual(list(self.job.glob("pgdata/*/postmaster.pid")), [])
        server.start(target)
        server.stop(target)
