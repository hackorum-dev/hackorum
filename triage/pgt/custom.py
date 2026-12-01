import argparse
import dataclasses
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from dataclasses import asdict, dataclass
from pathlib import Path

from . import cli, config, recipe


class CapReached(Exception):
    pass


class BuildFailed(Exception):
    pass


@dataclass(frozen=True)
class CustomBuild:
    n: int
    base: str
    sha: str
    flavor: str
    opts: list
    patches: list
    why: str
    role: str
    duration_s: float
    ok: bool
    src: str
    build: str
    inst: str
    injection_points: bool


def _store() -> Path:
    return config.job() / "custom_builds.json"


def _records() -> list:
    try:
        return json.loads(_store().read_text())
    except FileNotFoundError:
        return []


def _save(records) -> None:
    path = _store()
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix="custom_builds.", suffix=".tmp")
    try:
        with os.fdopen(fd, "w") as f:
            json.dump(records, f, indent=2)
            f.write("\n")
        os.replace(tmp, path)
    except BaseException:
        Path(tmp).unlink(missing_ok=True)
        raise


def _fields(record) -> CustomBuild:
    names = {f.name for f in dataclasses.fields(CustomBuild)}
    return CustomBuild(**{k: v for k, v in record.items() if k in names})


def _source(version, flavor):
    installs = config.load_builds()
    entry = installs.get(f"{version}/{flavor}") or next((i for i in installs.values() if i.version == version), None)
    if entry is None:
        raise ValueError(f"no install of version {version}")
    return entry


def _git(args, cwd, log):
    with open(log, "a") as f:
        print("$ git " + " ".join(args), file=f, flush=True)
        r = subprocess.run(["git", *args], cwd=cwd, stdout=f, stderr=subprocess.STDOUT)
    if r.returncode:
        raise BuildFailed(str(log))


def _resolve(entry, rev, src, log):
    _git(["clone", "--shared", "--no-checkout", entry.src, str(src)], None, log)
    if rev is None:
        return entry.src_sha
    r = subprocess.run(["git", "rev-parse", "--verify", "--end-of-options", f"{rev}^{{commit}}"], cwd=src,
                       capture_output=True, text=True)
    if r.returncode:
        with open(log, "a") as f:
            f.write(r.stderr)
        raise BuildFailed(str(log))
    return r.stdout.strip()


def _run_step(argv, cwd, env, stdout, stderr, timeout):
    proc = subprocess.Popen(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=stdout, stderr=stderr,
                            start_new_session=True)
    try:
        proc.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        proc.wait()
        raise
    return subprocess.CompletedProcess(argv, proc.returncode)


def _dirs(n):
    if not isinstance(n, int) or isinstance(n, bool) or n < 1:
        raise LookupError(f"bad custom build number: {n!r}")
    work = config.job() / "custom" / str(n)
    return work, work / "src", work / "build", work / "inst"


_OWNED = "prefix|exec-prefix|bindir|libdir|datadir|sysconfdir|includedir"
_OWNED_OPT = re.compile(rf"(--({_OWNED})(=.*)?|-D\s*({_OWNED})=.*)")


def _check_opts(opts):
    prev = None
    for o in opts:
        if _OWNED_OPT.fullmatch(o) or (prev == "-D" and re.fullmatch(rf"({_OWNED})=.*", o)):
            raise ValueError(f"option {o!r} sets an install location, which is fixed")
        prev = o


def build(base, flavor="debug", opts=(), patches=(), why="", role=None, run=_run_step) -> CustomBuild:
    if not why.strip():
        raise ValueError("why is required")
    role = role or os.environ.get("PGT_ROLE", "agent")
    name, _, rev = base.partition("@")
    if flavor not in config.FLAVORS:
        raise ValueError(f"bad flavor: {flavor!r}")
    version = next((v for v in config.versions() if v.name == name), None)
    if version is None:
        raise ValueError(f"bad base: {base!r}")
    _check_opts(opts)
    entry = _source(name, flavor)
    lim = config.limits()
    records = _records()
    if role == "agent" and sum(1 for r in records if r["role"] == "agent") >= lim["custom_builds"]:
        raise CapReached(f"custom build cap of {lim['custom_builds']} reached")
    patches = [str(Path(p).resolve()) for p in patches]
    n = len(records) + 1
    work, src, bld, inst = _dirs(n)
    shutil.rmtree(work, ignore_errors=True)
    work.mkdir(parents=True)
    start = time.monotonic()
    sha, ok, failure = "", False, None
    try:
        sha = _resolve(entry, rev or None, src, work / "git.log")
        _git(["checkout", "-q", "--detach", sha], src, work / "git.log")
        for p in patches:
            _git(["apply", p], src, work / "git.log")
        setup_argv, extra_env = recipe.setup(version, flavor, src, bld, inst, extra=opts)
        env = {**os.environ, **extra_env}
        bld.mkdir()
        steps = [("setup", setup_argv, bld if version.build_system == "autoconf" else src),
                 ("compile", recipe.compile(version, bld), bld)]
        steps += [(f"install{i}", a, bld) for i, a in enumerate(recipe.install(version, bld))]
        deadline = start + lim["build_timeout_s"]
        for step, argv, cwd in steps:
            log = work / f"{step}.log"
            left = deadline - time.monotonic()
            with open(log, "w") as f:
                try:
                    if left <= 0:
                        raise subprocess.TimeoutExpired(argv, 0)
                    code = run(argv, cwd=cwd, env=env, stdout=f, stderr=subprocess.STDOUT, timeout=left).returncode
                except subprocess.TimeoutExpired:
                    print("build timeout exceeded", file=f)
                    code = 1
                except OSError as e:
                    print(e, file=f)
                    code = 1
            if code:
                raise BuildFailed(str(log))
        if not (inst / "bin" / "postgres").is_file():
            with open(log, "a") as f:
                print(f"no {inst}/bin/postgres after install", file=f)
            raise BuildFailed(str(log))
        ok = True
    except BuildFailed as e:
        failure = e
    except Exception as e:
        log = work / "error.log"
        log.write_text(f"{type(e).__name__}: {e}\n")
        failure = BuildFailed(str(log))
        failure.__cause__ = e
    record = CustomBuild(
        n, base, sha, flavor, list(opts), patches, why, role, round(time.monotonic() - start, 1), ok,
        str(src), str(bld), str(inst), entry.injection_points,
    )
    _save(_records() + [asdict(record)])
    if failure:
        raise failure
    return record


def _record(records, n):
    _dirs(n)
    for r in records:
        if isinstance(r, dict) and r.get("n") == n:
            return r
    raise LookupError(f"no custom build {n}")


def lookup(n) -> CustomBuild:
    r = _record(_records(), n)
    if r.get("ok") is not True or r.get("removed"):
        raise LookupError(f"custom:{n} is not available")
    _, src, bld, inst = _dirs(n)
    return dataclasses.replace(_fields(r), n=n, src=str(src), build=str(bld), inst=str(inst))


def remove(n) -> None:
    records = _records()
    r = _record(records, n)
    work = _dirs(n)[0]
    real = config.job().resolve() / "custom" / str(n)
    for key in ("src", "build", "inst"):
        if (work / key).resolve() == real / key:
            shutil.rmtree(work / key, ignore_errors=True)
    r["removed"] = True
    _save(records)


class _Parser(argparse.ArgumentParser):
    def error(self, message):
        print(f"pgt build: {message}", file=sys.stderr)
        raise SystemExit(2)


@cli.command("build")
def main(argv):
    p = _Parser(prog="pgt build")
    p.add_argument("--base", required=True)
    p.add_argument("--flavor", default="debug")
    p.add_argument("--opt", action="append", default=[])
    p.add_argument("--patch", action="append", default=[])
    p.add_argument("--why", required=True)
    merged = []
    for a in argv:
        if merged and merged[-1] == "--opt":
            merged[-1] = f"--opt={a}"
        else:
            merged.append(a)
    args = p.parse_args(merged)
    try:
        b = build(args.base, args.flavor, args.opt, args.patch, args.why)
    except BuildFailed as e:
        print(e, file=sys.stderr)
        return 1
    except (CapReached, ValueError) as e:
        print(e, file=sys.stderr)
        return 2
    print(f"custom:{b.n}")
    return 0
