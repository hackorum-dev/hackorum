import argparse
import json
import os
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path

from . import cli, config, custom, manifest as manifest_mod, pack, runner

DETERMINATE = ("pass", "fail")


@dataclass
class Result:
    first: str | None
    steps: list
    reason: str | None


class _OutOfSteps(Exception):
    pass


def search(commits, probe, want, max_steps) -> Result:
    steps = []
    n = len(commits)
    if n < 2:
        return Result(None, steps, "need at least two commits")
    opposite = "fail" if want == "pass" else "pass"
    needed = 2 + (n - 2).bit_length()
    if needed > max_steps:
        return Result(None, steps, f"range of {n} commits is too large: needs {needed} steps, cap is {max_steps}")

    def ask(i):
        if len(steps) >= max_steps:
            raise _OutOfSteps
        outcome = probe(commits[i])
        steps.append((commits[i], outcome))
        return outcome

    try:
        old = ask(0)
        if old != opposite:
            return Result(None, steps, f"old end is {old}, expected {opposite}")
        new = ask(n - 1)
        if new != want:
            return Result(None, steps, f"new end is {new}, expected {want}")
        lo, hi = 0, n - 1
        while hi - lo > 1:
            mid = (lo + hi) // 2
            outcome = ask(mid)
            at = mid
            if outcome not in DETERMINATE:
                for cand in (mid - 1, mid + 1):
                    if lo < cand < hi:
                        outcome = ask(cand)
                        at = cand
                        if outcome in DETERMINATE:
                            break
                else:
                    return Result(None, steps, f"probe at {commits[mid]} and its neighbours are indeterminate")
            if outcome == want:
                hi = at
            else:
                lo = at
    except _OutOfSteps:
        return Result(None, steps, f"ran out of steps ({max_steps})")
    return Result(commits[hi], steps, None)


def _write(path, data):
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix="bisect.", suffix=".tmp")
    try:
        with os.fdopen(fd, "w") as f:
            json.dump(data, f, indent=2)
            f.write("\n")
        os.replace(tmp, path)
    except BaseException:
        Path(tmp).unlink(missing_ok=True)
        raise


def _entry(version, flavor):
    installs = config.load_builds()
    entry = installs.get(f"{version}/{flavor}") or next((i for i in installs.values() if i.version == version), None)
    if entry is None:
        raise ValueError(f"no install of version {version}")
    return entry


def _git(src, *args, check=True):
    r = subprocess.run(["git", *args], cwd=src, capture_output=True, text=True)
    if check and r.returncode:
        raise ValueError(" ".join((r.stderr or "git failed").split()))
    return r


def _rev(src, rev):
    return _git(src, "rev-parse", "--verify", "--end-of-options", f"{rev}^{{commit}}").stdout.strip()


def _test_module(job):
    m = manifest_mod.load(job / "test" / "test.json")
    if (job / "test.patch").is_file():
        module = pack.extract(job / "test.patch", job / "verify")
        if module.name != m.module:
            raise ValueError(f"test.patch module {module.name} does not match manifest {m.module}")
    else:
        module = job / "test"
        if not (module / "test.json").is_file():
            raise ValueError(f"missing {module / 'test.json'}")
    return m, module


def _default_probe(version, flavor, signatures):
    job = config.job()
    m, module = _test_module(job)
    spec = next((v for v in config.versions() if v.name == version), None)
    if spec is None:
        raise ValueError(f"unknown version {version}")
    opts = () if m.needs.build is None else m.needs.build["meson" if spec.build_system == "meson" else "configure"]
    patches = []
    if m.needs.debug_patch:
        patch = job / "debug.patch"
        if not patch.is_file():
            raise ValueError(f"missing {patch}")
        patches = [str(patch)]

    def probe(sha):
        try:
            b = custom.build(f"{version}@{sha}", flavor, opts=opts, patches=patches, why="bisect", role="bisect")
        except custom.BuildFailed:
            return "broken"
        try:
            cell = runner.run(config.Target("custom", None, None, b.n), module, m,
                              job / "work" / f"bisect-{sha[:12]}")
        finally:
            custom.remove(b.n)
        signatures[sha] = cell.signature.to_json() if cell.signature else None
        return cell.outcome

    return probe


def run(version, old, new, find, flavor="debug", probe=None) -> dict:
    if find not in ("fix", "regression"):
        raise ValueError("find must be fix or regression")
    want = "pass" if find == "fix" else "fail"
    src = _entry(version, flavor).src
    old_sha, new_sha = _rev(src, old), _rev(src, new)
    result = {"find": find, "version": version, "flavor": flavor, "old": old_sha, "new": new_sha,
              "first": None, "reason": None, "steps": []}
    between = []
    if _git(src, "merge-base", "--is-ancestor", old_sha, new_sha, check=False).returncode == 0:
        between = _git(src, "rev-list", "--reverse", f"{old_sha}..{new_sha}").stdout.split()
    if not between:
        result["reason"] = "new is not a descendant of old"
    else:
        probe = probe or _default_probe(version, flavor, {})
        r = search([old_sha] + between, probe, want, config.limits()["bisect_steps"])
        result.update(first=r.first, reason=r.reason, steps=[{"sha": s, "outcome": o} for s, o in r.steps])
    _write(config.job() / "bisect.json", result)
    return result


def points(version, commit, flavor="debug", probe=None) -> dict:
    signatures = {}
    if probe is None:
        src = _entry(version, flavor).src
        commit = _rev(src, commit)
        parent = _rev(src, f"{commit}^")
        probe = _default_probe(version, flavor, signatures)
    else:
        parent = commit + "^"
    parent_outcome = probe(parent)
    commit_outcome = probe(commit)
    result = {"version": version, "flavor": flavor, "commit": commit, "parent": parent,
              "commit_outcome": commit_outcome, "parent_outcome": parent_outcome,
              "signature": signatures.get(parent) if parent_outcome == "fail" else None,
              "proven": parent_outcome == "fail" and commit_outcome == "pass"}
    _write(config.job() / "points.json", result)
    return result


class _Parser(argparse.ArgumentParser):
    def error(self, message):
        raise ValueError(message)


def _guarded(fn, parser, argv):
    try:
        return fn(parser.parse_args(argv))
    except manifest_mod.ManifestError as e:
        print(" ".join(str(x) for x in e.errors), file=sys.stderr)
    except (ValueError, LookupError, OSError) as e:
        print(" ".join(str(e).split()) or type(e).__name__, file=sys.stderr)
    return 2


@cli.command("bisect")
def bisect_command(argv) -> int:
    (config.job() / "bisect.json").unlink(missing_ok=True)
    p = _Parser(prog="pgt bisect")
    p.add_argument("--version", required=True)
    p.add_argument("--old", required=True)
    p.add_argument("--new", required=True)
    p.add_argument("--find", required=True)
    p.add_argument("--flavor", default="debug")

    def go(a):
        r = run(a.version, a.old, a.new, a.find, a.flavor)
        for s in r["steps"]:
            print(f"{s['sha']} {s['outcome']}")
        print(r["first"] if r["first"] else r["reason"])
        return 0 if r["first"] else 1

    return _guarded(go, p, argv)


@cli.command("points")
def points_command(argv) -> int:
    (config.job() / "points.json").unlink(missing_ok=True)
    p = _Parser(prog="pgt points")
    p.add_argument("--version", required=True)
    p.add_argument("--commit", required=True)
    p.add_argument("--flavor", default="debug")

    def go(a):
        r = points(a.version, a.commit, a.flavor)
        print(f"parent {r['parent']} {r['parent_outcome']}")
        print(f"commit {r['commit']} {r['commit_outcome']}")
        print("proven" if r["proven"] else "not proven")
        return 0 if r["proven"] else 1

    return _guarded(go, p, argv)
