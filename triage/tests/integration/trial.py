import json
import os
import shutil
import tempfile
import unittest
from pathlib import Path

from pgt import config, server

BASE = Path(os.environ.get("PGT_TEST_BASE") or tempfile.gettempdir())


def _setenv(case, **values):
    saved = {k: os.environ.get(k) for k in values}
    os.environ.update(values)
    case.addCleanup(lambda: [os.environ.pop(k, None) if v is None else os.environ.__setitem__(k, v) for k, v in saved.items()])


def trial_root(case=None) -> Path:
    trial = os.environ.get("PGT_TEST_TRIAL")
    if not trial:
        raise unittest.SkipTest("set PGT_TEST_TRIAL")
    described = json.loads((Path(trial) / "builds.json").read_text())
    BASE.mkdir(parents=True, exist_ok=True)
    root = Path(tempfile.mkdtemp(dir=BASE, prefix="root-"))
    installs = {}
    for name, t in described.items():
        i = config.Install(
            version=name, flavor="debug", pg_version=t["version"], sha=t["sha"], src_sha=t["sha"],
            built_at="2026-01-01T00:00:00+00:00", injection_points=t["injection_points"], state="ok",
            src=t["src"], build=t["build"], inst=t["inst"],
        )
        installs[i.key] = i
    if case is not None:
        _setenv(case, PGT_ROOT=str(root))
        case.addCleanup(shutil.rmtree, root, True)
    else:
        os.environ["PGT_ROOT"] = str(root)
    config.save_builds(installs)
    return root


def trial_job(case) -> Path:
    BASE.mkdir(parents=True, exist_ok=True)
    job = Path(tempfile.mkdtemp(dir=BASE, prefix="job-"))
    _setenv(case, PGT_JOB=str(job))
    case.addCleanup(shutil.rmtree, job, True)
    case.addCleanup(server.stopall)
    return job
