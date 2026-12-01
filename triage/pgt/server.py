import os
import shlex
import subprocess
import sys
from collections import namedtuple

from . import cli, config

Paths = namedtuple("Paths", "inst src build data log port injection_points sha")


def paths(target) -> Paths:
    if target.kind == "custom":
        from . import custom

        b = custom.lookup(target.n)
        data = config.job() / "pgdata" / f"custom-{b.n}"
        return Paths(
            inst=b.inst, src=b.src, build=b.build, data=data,
            log=data.with_name(data.name + ".log"), port=54100 + b.n,
            injection_points=b.injection_points, sha=b.sha,
        )
    install = config.load_builds().get(f"{target.version}/{target.flavor}")
    if install is None or install.state == "missing":
        raise LookupError(f"no install for {target.version}/{target.flavor}")
    names = [v.name for v in config.versions()]
    port = 54000 + 2 * names.index(target.version) + config.FLAVORS.index(target.flavor)
    data = config.job() / "pgdata" / f"{target.version}-{target.flavor}"
    return Paths(
        inst=install.inst, src=install.src, build=install.build, data=data,
        log=data.with_name(data.name + ".log"), port=port,
        injection_points=install.injection_points, sha=install.sha,
    )


def env(target) -> dict:
    p = paths(target)
    return {
        "PATH": f"{p.inst}/bin:{os.environ.get('PATH', '')}",
        "PGHOST": "localhost",
        "PGPORT": str(p.port),
        "PGDATABASE": "postgres",
        "PGDATA": str(p.data),
    }


def _run(target, argv, **kw):
    return subprocess.run(argv, env={**os.environ, **env(target)}, **kw)


def _tail(path, n=20):
    try:
        return "".join(path.read_text(errors="replace").splitlines(True)[-n:])
    except FileNotFoundError:
        return ""


def start(target, settings=()):
    p = paths(target)
    p.data.parent.mkdir(parents=True, exist_ok=True)
    if not (p.data / "PG_VERSION").exists():
        initlog = p.data.with_name(p.data.name + ".initdb.log")
        with open(initlog, "w") as f:
            r = _run(target, ["initdb", "-A", "trust", "-D", str(p.data)], stdout=f, stderr=subprocess.STDOUT)
        if r.returncode:
            raise RuntimeError(f"initdb failed:\n{_tail(initlog)}")
    opts = ["listen_addresses=localhost", "unix_socket_directories=", f"port={p.port}", *settings]
    options = " ".join(f"-c {shlex.quote(o)}" for o in opts)
    r = _run(target, ["pg_ctl", "-D", str(p.data), "-l", str(p.log), "-w", "-t", "60", "-o", options, "start"],
             stdout=subprocess.DEVNULL, stderr=subprocess.STDOUT)
    if r.returncode:
        raise RuntimeError(f"server failed to start:\n{_tail(p.log)}")


def stop(target):
    p = paths(target)
    if not (p.data / "postmaster.pid").exists():
        return
    for mode in ("fast", "immediate"):
        r = _run(target, ["pg_ctl", "-D", str(p.data), "-m", mode, "-w", "-t", "60", "stop"],
                 stdout=subprocess.DEVNULL, stderr=subprocess.STDOUT)
        if r.returncode == 0:
            return
    r = _run(target, ["pg_ctl", "-D", str(p.data), "status"], stdout=subprocess.DEVNULL, stderr=subprocess.STDOUT)
    if r.returncode == 3:
        (p.data / "postmaster.pid").unlink(missing_ok=True)
        return
    raise RuntimeError(f"could not stop server in {p.data}")


def stopall():
    base = config.job() / "pgdata"
    if not base.is_dir():
        return
    failed = []
    for d in sorted(base.iterdir()):
        if not (d / "postmaster.pid").exists():
            continue
        version, _, flavor = d.name.rpartition("-")
        try:
            stop(config.parse_target(f"custom:{flavor}" if version == "custom" else f"{version}/{flavor}"))
        except (ValueError, LookupError, RuntimeError):
            failed.append(d.name)
    if failed:
        raise RuntimeError("could not stop: " + ", ".join(failed))


def _fail(msg):
    print(msg, file=sys.stderr)
    return 2


def handle(target, args) -> int:
    if not args:
        return _fail("usage: pgt <target> start|stop|restart|status|psql|env|src|bin|log")
    action, rest = args[0], args[1:]
    try:
        p = paths(target)
        if action in ("start", "restart"):
            settings = []
            it = iter(rest)
            for a in it:
                if a != "-c":
                    return _fail(f"bad argument: {a}")
                settings.append(next(it, None) or "")
                if "=" not in settings[-1]:
                    return _fail("-c needs name=value")
            if action == "restart":
                stop(target)
            start(target, settings)
        elif action == "stop":
            stop(target)
        elif action == "status":
            return _run(target, ["pg_ctl", "-D", str(p.data), "status"]).returncode
        elif action == "psql":
            os.execvpe("psql", ["psql", "-X", *rest], {**os.environ, **env(target)})
        elif action == "env":
            print("export " + " ".join(f"{k}={shlex.quote(v)}" for k, v in env(target).items()))
        elif action == "src":
            print(p.src)
        elif action == "bin":
            print(f"{p.inst}/bin")
        elif action == "log":
            print(p.log)
        else:
            return _fail(f"unknown action: {action}")
    except (LookupError, RuntimeError, FileNotFoundError) as e:
        return _fail(str(e))
    return 0


@cli.command("stopall")
def stopall_command(argv) -> int:
    try:
        stopall()
    except RuntimeError as e:
        return _fail(str(e))
    return 0
