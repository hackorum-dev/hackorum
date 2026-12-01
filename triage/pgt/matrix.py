import json
import os
import sys
import tempfile
from pathlib import Path

from . import cli, config, custom, manifest as manifest_mod, pack, runner

NOT_RUN = {"signature": None, "sha": "", "duration_s": 0.0, "custom": False, "log": ""}


def _not_run(outcome, reason):
    return {"outcome": outcome, **NOT_RUN, "reason": reason}


def _ran(cell, is_custom):
    return {**cell.to_json(), "custom": is_custom, "reason": None}


def _custom_cell(install, manifest, module_dir, debug_patch, work, run_cell, build, remove):
    version = next((v for v in config.versions() if v.name == install.version), None)
    if version is None:
        return _not_run("broken", "unknown version")
    if manifest.needs.build is None:
        opts = ()
    else:
        opts = manifest.needs.build["meson" if version.build_system == "meson" else "configure"]
    patches = [debug_patch] if manifest.needs.debug_patch else []
    try:
        b = build(install.version, install.flavor, opts=opts, patches=patches, why="matrix", role="orchestrator")
    except custom.BuildFailed as e:
        return _not_run("broken", f"custom build failed: {e}")
    try:
        cell = run_cell(config.Target("custom", None, None, b.n), module_dir, manifest, work)
    finally:
        remove(b.n)
    return {**_ran(cell, True), "sha": b.sha}


def _cell_error(e):
    text = " ".join(f"{type(e).__name__}: {e}".split())
    return _not_run("broken", f"cell error: {text[:200]}")


def mismatches(manifest, cells):
    found = []
    for key, c in cells.items():
        declared = manifest.expected_for(key)
        if c["outcome"] != "n/a" and declared != "unknown" and declared != c["outcome"]:
            found.append({"target": key, "declared": declared, "actual": c["outcome"]})
    return found


def run(manifest, module_dir, installs, debug_patch=None, run_cell=None, build=None, remove=None) -> dict:
    run_cell = run_cell or runner.run
    build = build or custom.build
    remove = remove or custom.remove
    if manifest.needs.debug_patch and debug_patch is None:
        raise ValueError("needs.debug_patch is set but there is no debug patch")
    cells = {}
    for install in installs:
        key = install.key
        work = config.job() / "work" / key.replace("/", "-")
        if install.version in manifest.not_applicable:
            cells[key] = _not_run("n/a", manifest.not_applicable[install.version])
        elif install.state == "missing":
            cells[key] = _not_run("broken", "install missing")
        else:
            try:
                if manifest.needs.debug_patch or manifest.needs.build is not None:
                    cells[key] = _custom_cell(install, manifest, module_dir, debug_patch, work, run_cell,
                                              build, remove)
                else:
                    target = config.Target("install", install.version, install.flavor, None)
                    cells[key] = _ran(run_cell(target, module_dir, manifest, work), False)
            except Exception as e:
                cells[key] = _cell_error(e)
    return {"module": manifest.module, "cells": cells, "mismatches": mismatches(manifest, cells)}


def _write(path, data):
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix="matrix.", suffix=".tmp")
    try:
        with os.fdopen(fd, "w") as f:
            json.dump(data, f, indent=2)
            f.write("\n")
        os.replace(tmp, path)
    except BaseException:
        Path(tmp).unlink(missing_ok=True)
        raise


@cli.command("matrix")
def matrix_command(argv) -> int:
    (config.job() / "matrix.json").unlink(missing_ok=True)
    args = list(argv)
    module = None
    if "--module" in args:
        i = args.index("--module")
        if i + 1 >= len(args):
            print("--module needs a directory", file=sys.stderr)
            return 2
        module = Path(args[i + 1])
        del args[i:i + 2]
    if args:
        print("usage: pgt matrix [--module DIR]", file=sys.stderr)
        return 2
    job = config.job()
    try:
        if module is None:
            m = manifest_mod.load(job / "test" / "test.json")
            if not (job / "test.patch").is_file():
                print("no test.patch: run pgt pack or pass --module", file=sys.stderr)
                return 2
            module = pack.extract(job / "test.patch", job / "verify")
            if module.name != m.module:
                print(f"test.patch module {module.name} does not match manifest {m.module}", file=sys.stderr)
                return 2
        else:
            m = manifest_mod.load(module / "test.json")
        patch = None
        if m.needs.debug_patch:
            patch = job / "debug.patch"
            if not patch.is_file():
                print(f"missing {patch}", file=sys.stderr)
                return 2
        result = run(m, module, config.load_builds().values(), debug_patch=str(patch) if patch else None)
    except manifest_mod.ManifestError as e:
        for err in e.errors:
            print(err, file=sys.stderr)
        return 2
    except ValueError as e:
        print(" ".join(str(e).split()), file=sys.stderr)
        return 2
    _write(job / "matrix.json", result)
    for key, c in result["cells"].items():
        print(f"{key} {c['outcome']}")
    for mm in result["mismatches"]:
        print(f"mismatch {mm['target']} declared {mm['declared']} actual {mm['actual']}")
    return 3 if result["mismatches"] else 0
