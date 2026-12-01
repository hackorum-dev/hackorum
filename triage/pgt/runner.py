import dataclasses
import json
import os
import shutil
import signal
import subprocess
import sys
import time
from dataclasses import dataclass
from pathlib import Path

from . import cli, config, manifest as manifest_mod, outcome, server

TIMEOUT_S = 1800


@dataclass
class Cell:
    outcome: str
    signature: outcome.Signature | None
    duration_s: float
    sha: str
    log: str

    def to_json(self):
        return {"outcome": self.outcome,
                "signature": self.signature.to_json() if self.signature else None,
                "duration_s": self.duration_s, "sha": self.sha, "log": self.log}


@dataclass
class Attempt:
    outcome: str
    signature: outcome.Signature | None
    output: str


def with_exit_status(parsed, returncode):
    if returncode != 0 and not parsed.failed:
        return dataclasses.replace(parsed, clean_end=False)
    return parsed


def combine(attempts):
    for a in attempts:
        if a.outcome == "fail":
            return a
    for a in attempts:
        if a.outcome == "broken":
            return a
    return attempts[-1]


def _tap_command(p, module, manifest, work):
    env = {
        "PATH": f"{p.inst}/bin:{os.environ.get('PATH', '')}",
        "PERL5LIB": f"{p.src}/src/test/perl",
        "PG_REGRESS": f"{p.build}/src/test/regress/pg_regress",
        "TESTDIR": str(work),
        "TESTLOGDIR": str(work / "log"),
        "TESTDATADIR": str(work / "data"),
        "top_builddir": p.build,
        "with_ssl": "no",
        "with_gssapi": "no",
        "with_krb_srvnam": "postgres",
        "enable_injection_points": "yes" if p.injection_points else "no",
    }
    argv = ["prove", "-v", *(str(module / "t" / f"{t}.pl") for t in manifest.tests)]
    return argv, env


def _regress_command(p, module, manifest, work):
    program = "regress/pg_regress" if manifest.kind == "regress" else "isolation/pg_isolation_regress"
    argv = [f"{p.build}/src/test/{program}", f"--inputdir={module}", f"--outputdir={work}",
            f"--bindir={p.inst}/bin", f"--temp-instance={work}/tmp_check", f"--port={p.port + 200}",
            *manifest.opts.regress]
    if manifest.opts.temp_config:
        conf = work / "temp.conf"
        conf.write_text("\n".join(manifest.opts.temp_config) + "\n")
        argv.append(f"--temp-config={conf}")
    argv.extend(manifest.tests)
    return argv, {"PATH": f"{p.inst}/bin:{os.environ.get('PATH', '')}"}


def _command(p, module, manifest, work):
    if manifest.kind == "tap":
        return _tap_command(p, module, manifest, work)
    return _regress_command(p, module, manifest, work)


def _execute(argv, env, cwd, timeout):
    outfile = cwd / "output.txt"
    with open(outfile, "wb") as f:
        proc = subprocess.Popen(argv, cwd=cwd, env={**os.environ, **env}, stdin=subprocess.DEVNULL,
                                stdout=f, stderr=subprocess.STDOUT, start_new_session=True)
        try:
            proc.wait(timeout=timeout)
            timed_out = False
        except subprocess.TimeoutExpired:
            os.killpg(proc.pid, signal.SIGKILL)
            proc.wait()
            timed_out = True
    return (None if timed_out else proc.returncode), outfile.read_text(errors="replace"), timed_out


def _alive(pid):
    try:
        with open(f"/proc/{pid}/stat") as f:
            return f.read().rsplit(")", 1)[1].split()[0] != "Z"
    except (FileNotFoundError, ProcessLookupError):
        return False


def _cleanup(p, work):
    env = {**os.environ, "PATH": f"{p.inst}/bin:{os.environ.get('PATH', '')}"}
    for pidfile in work.rglob("postmaster.pid"):
        try:
            pid = int(pidfile.read_text().splitlines()[0])
        except (OSError, ValueError, IndexError):
            pid = None
        subprocess.run(["pg_ctl", "stop", "-m", "immediate", "-D", str(pidfile.parent)], env=env,
                       stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if pid and _alive(pid):
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass


def _read(path):
    try:
        return path.read_text(errors="replace")
    except FileNotFoundError:
        return ""


def _attempt(p, module, manifest, work, timeout):
    work.mkdir(parents=True)
    (work / "log").mkdir()
    (work / "data").mkdir()
    argv, env = _command(p, module, manifest, work)
    try:
        rc, out, timed_out = _execute(argv, env, work, timeout)
    finally:
        _cleanup(p, work)
    if timed_out:
        return Attempt("broken", None, out + f"\npgt: killed after {timeout}s\n")
    logs = [_read(f) for d in ("log", "tmp_check/log") for f in sorted((work / d).glob("*.log"))]
    diffs = _read(work / "regression.diffs")
    parse = outcome.parse_tap if manifest.kind == "tap" else outcome.parse_regress
    parsed = with_exit_status(parse(out), rc)
    crash = outcome.crash(logs)
    result = outcome.classify(parsed, crash, outcome.bug_log_hit(manifest, logs), manifest)
    sig = outcome.signature(parsed, crash, diffs, out) if result == "fail" else None
    return Attempt(result, sig, out)


def log_name(target):
    if target.kind == "custom":
        return f"logs/custom-{target.n}.txt"
    return f"logs/{target.version}-{target.flavor}.txt"


def run(target, module_dir, manifest, work, timeout=TIMEOUT_S) -> Cell:
    p = server.paths(target)
    log = log_name(target)
    if manifest.needs.injection_points and not p.injection_points:
        return Cell("skip", None, 0.0, p.sha, "")
    work = Path(work)
    shutil.rmtree(work, ignore_errors=True)
    started = time.monotonic()
    attempts = []
    output = []
    for n in range(1, manifest.attempts + 1):
        a = _attempt(p, Path(module_dir).resolve(), manifest, work / str(n), timeout)
        attempts.append(a)
        output.append(f"==== attempt {n}: {a.outcome} ====\n{a.output}")
        if a.outcome == "fail":
            break
    final = combine(attempts)
    path = config.job() / log
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("\n".join(output))
    return Cell(final.outcome, final.signature, round(time.monotonic() - started, 1), p.sha, log)


@cli.command("test")
def test_command(argv) -> int:
    args = list(argv)
    module = None
    if "--module" in args:
        i = args.index("--module")
        if i + 1 >= len(args):
            print("--module needs a directory", file=sys.stderr)
            return 2
        module = Path(args[i + 1])
        del args[i:i + 2]
    if len(args) != 1:
        print("usage: pgt test <target> [--module DIR]", file=sys.stderr)
        return 2
    try:
        target = config.parse_target(args[0])
        module = module or config.job() / "test"
        m = manifest_mod.load(module / "test.json")
        label = log_name(target)[5:-4]
        cell = run(target, module, m, config.job() / "work" / label)
    except ValueError as e:
        print(str(e), file=sys.stderr)
        return 2
    except manifest_mod.ManifestError as e:
        for err in e.errors:
            print(err, file=sys.stderr)
        return 2
    except LookupError as e:
        print(str(e), file=sys.stderr)
        return 2
    print(json.dumps(cell.to_json(), indent=2))
    return {"pass": 0, "skip": 0, "fail": 1}.get(cell.outcome, 2)
