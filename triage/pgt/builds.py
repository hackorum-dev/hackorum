import argparse
import dataclasses
import os
import shutil
import subprocess
import sys
from datetime import datetime, timezone

from . import cli, config, recipe


def _git(*args, cwd=None):
    return subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


def _update_src(version, src):
    if not src.exists():
        src.parent.mkdir(parents=True, exist_ok=True)
        _git("clone", "--shared", str(config.root() / "repo.git"), str(src))
    _git("fetch", "origin", cwd=src)
    _git("checkout", "-q", "-B", version.branch, f"origin/{version.branch}", cwd=src)
    return _git("rev-parse", "HEAD", cwd=src)


def _step(run, name, argv, cwd, env, logbase):
    log = logbase.parent / f"{logbase.name}.{name}.log"
    with open(log, "w") as f:
        try:
            return run(argv, cwd=cwd, env=env, stdout=f, stderr=subprocess.STDOUT).returncode == 0
        except OSError as e:
            print(e, file=f)
            return False


def _pg_version(inst):
    try:
        out = subprocess.run([str(inst / "bin" / "pg_config"), "--version"], capture_output=True, text=True, check=True).stdout.strip()
    except (OSError, subprocess.CalledProcessError):
        return None
    return out.removeprefix("PostgreSQL ")


def _build(version, flavor, head, old, run):
    root = config.root()
    src = root / "src" / version.name
    build = root / "build" / version.name / flavor
    inst = root / "inst" / version.name / flavor
    logbase = root / "build" / version.name / flavor
    build.parent.mkdir(parents=True, exist_ok=True)
    setup_argv, extra_env = recipe.setup(version, flavor, src, build, inst)
    env = {**os.environ, **extra_env}
    ok = True
    marker = "build.ninja" if version.build_system == "meson" else "Makefile"
    if not (build / marker).exists():
        build.mkdir(parents=True, exist_ok=True)
        cwd = build if version.build_system == "autoconf" else src
        ok = _step(run, "setup", setup_argv, cwd, env, logbase)
        if not ok:
            shutil.rmtree(build, ignore_errors=True)
    if ok:
        ok = _step(run, "compile", recipe.compile(version, build), build, env, logbase)
    if ok:
        for i, argv in enumerate(recipe.install(version, build)):
            ok = _step(run, f"install{i}", argv, build, env, logbase)
            if not ok:
                break
    if ok:
        return config.Install(
            version.name, flavor, _pg_version(inst), head, head,
            datetime.now(timezone.utc).isoformat(timespec="seconds"),
            version.injection_points, "ok", str(src), str(build), str(inst),
        )
    return _failed(version, flavor, head, old)


def _failed(version, flavor, head, old):
    root = config.root()
    inst = root / "inst" / version.name / flavor
    state = "stale" if (inst / "bin" / "postgres").exists() else "missing"
    if old is None:
        old = config.Install(
            version.name, flavor, None, "", head, "", version.injection_points,
            state, str(root / "src" / version.name), str(root / "build" / version.name / flavor), str(inst),
        )
    return dataclasses.replace(old, state=state, src_sha=head or old.src_sha)


def refresh(only=None, flavors=config.FLAVORS, run=subprocess.run):
    known = [v.name for v in config.versions()]
    unknown = [o for o in only or () if o not in known]
    if unknown:
        raise ValueError(f"not in versions.toml: {', '.join(unknown)}")
    installs = config.load_builds()
    if not only:
        installs = {k: i for k, i in installs.items() if i.version in known}
        config.save_builds(installs)
    for version in config.versions():
        if only and version.name not in only:
            continue
        try:
            head = _update_src(version, config.root() / "src" / version.name)
        except (OSError, subprocess.CalledProcessError):
            for flavor in flavors:
                key = f"{version.name}/{flavor}"
                installs[key] = _failed(version, flavor, None, installs.get(key))
            config.save_builds(installs)
            continue
        for flavor in flavors:
            key = f"{version.name}/{flavor}"
            old = installs.get(key)
            if old and old.state == "ok" and old.sha == head:
                continue
            installs[key] = _build(version, flavor, head, old, run)
            config.save_builds(installs)
    config.save_builds(installs)
    return installs


@cli.command("refresh")
def main(argv):
    p = argparse.ArgumentParser(prog="pgt refresh")
    p.add_argument("--only", action="append")
    p.add_argument("--flavor", action="append", choices=config.FLAVORS)
    args = p.parse_args(argv)
    try:
        installs = refresh(only=args.only, flavors=args.flavor or config.FLAVORS)
    except ValueError as e:
        print(e, file=sys.stderr)
        return 2
    wanted = [i for i in installs.values() if (not args.only or i.version in args.only) and (not args.flavor or i.flavor in args.flavor)]
    for i in wanted:
        print(f"{i.key} {i.state} {i.sha[:12]}")
    return 0 if all(i.state == "ok" for i in wanted) else 1
