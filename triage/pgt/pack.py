import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

from . import cli, config, manifest as manifest_mod

SKIP = {"test.json", "results", "tmp_check", "log", "output_iso", "regression.diffs", "regression.out"}
MODULES = "src/test/modules"
REGISTRATION = {f"{MODULES}/Makefile", f"{MODULES}/meson.build"}
MODULE_PATH_RE = re.compile(rf"{MODULES}/(hackorum_t[0-9]+)/[^/].*")
HEADER_RE = re.compile(r"diff --git a/(\S+) b/(\S+)")
IDENT = ("-c", "user.name=hackorum triage", "-c", "user.email=triage@hackorum.dev", "-c", "commit.gpgsign=false")
AUTHOR = "hackorum triage <triage@hackorum.dev>"


def _list(items):
    return "".join(f"      '{i}',\n" for i in items)


def module_files(manifest) -> dict[str, str]:
    m = manifest
    head = f"# {MODULES}/{m.module}/Makefile\n\n"
    if m.kind == "tap":
        head += "TAP_TESTS = 1\n"
    elif m.kind == "regress":
        head += f"REGRESS = {' '.join(m.tests)}\n"
    else:
        head += f"ISOLATION = {' '.join(m.tests)}\n"
    if m.opts.extra_install:
        head += f"EXTRA_INSTALL = {' '.join(m.opts.extra_install)}\n"
    makefile = head + f"""
ifdef USE_PGXS
PG_CONFIG = pg_config
PGXS := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)
else
subdir = {MODULES}/{m.module}
top_builddir = ../../../..
include $(top_builddir)/src/Makefile.global
include $(top_srcdir)/contrib/contrib-global.mk
endif
"""
    meson = f"""tests += {{
  'name': '{m.module}',
  'sd': meson.current_source_dir(),
  'bd': meson.current_build_dir(),
"""
    if m.kind == "tap":
        meson += "  'tap': {\n"
        if m.needs.injection_points:
            meson += ("    'env': {\n"
                      "      'enable_injection_points': get_option('injection_points') ? 'yes' : 'no',\n"
                      "    },\n")
        meson += "    'tests': [\n" + _list(f"t/{t}.pl" for t in m.tests) + "    ],\n  },\n"
    elif m.kind == "regress":
        meson += "  'regress': {\n    'sql': [\n" + _list(m.tests) + "    ],\n  },\n"
    else:
        meson += "  'isolation': {\n    'specs': [\n" + _list(m.tests) + "    ],\n  },\n"
    meson += "}\n"
    return {"Makefile": makefile, "meson.build": meson}


def _git(*args, cwd=None, env=None, stdin=None):
    p = subprocess.run(["git", *args], cwd=cwd, env=env, input=stdin, capture_output=True)
    if p.returncode != 0:
        lines = (p.stderr or p.stdout).decode("utf-8", "replace").strip().splitlines()
        raise ValueError(f"git {args[0]} failed: {lines[-1] if lines else p.returncode}")
    return p.stdout


def _source() -> Path:
    builds = config.load_builds()
    for v in reversed(config.versions()):
        for install in builds.values():
            if install.version == v.name:
                return Path(install.src)
    raise ValueError("no installed version to take the source tree from")


def _register(clone, module):
    base = clone / MODULES
    meson = base / "meson.build"
    text = meson.read_text()
    if text and not text.endswith("\n"):
        text += "\n"
    meson.write_text(text + f"subdir('{module}')\n")
    makefile = base / "Makefile"
    lines = makefile.read_text().splitlines(keepends=True)
    for i, line in enumerate(lines):
        if line.rstrip() == "SUBDIRS = \\":
            lines.insert(i + 1, f"\t\t  {module} \\\n")
            makefile.write_text("".join(lines))
            return
    raise ValueError(f"no SUBDIRS in {makefile}")


def pack(module_dir, manifest, title=None) -> Path:
    module_dir = Path(module_dir)
    title = title or f"Add test {manifest.module}"
    for p in module_dir.rglob("*"):
        if p.is_symlink():
            raise ValueError(f"symlink in test module: {p}")
    src = _source()
    job = config.job()
    clone = job / "pack"
    shutil.rmtree(clone, ignore_errors=True)
    try:
        for name, text in module_files(manifest).items():
            (module_dir / name).write_text(text)
        _git("clone", "--shared", "--quiet", str(src), str(clone))
        shutil.copytree(module_dir, clone / MODULES / manifest.module, symlinks=True,
                        ignore=lambda d, names: [n for n in names if n in SKIP])
        _register(clone, manifest.module)
        _git("add", "-A", cwd=clone)
        _git(*IDENT, "commit", "--quiet", f"--author={AUTHOR}", "-m", title, cwd=clone)
        data = _git("format-patch", "-1", "--stdout", cwd=clone)
    finally:
        shutil.rmtree(clone, ignore_errors=True)
    try:
        _check(data.decode("latin-1"))
    except ValueError as e:
        raise ValueError(f"test module cannot be packed: {e}")
    out = job / "test.patch"
    out.write_bytes(data)
    return out


HUNK_RE = re.compile(r"@@ -\d+(?:,(\d+))? \+\d+(?:,(\d+))? @@")
UNSUPPORTED_RE = re.compile(
    r"(rename|copy) (from|to) |(new|old|deleted)? ?file mode 120000|(new|old) mode 120000|similarity index")


def _path(path, module):
    if ".." in path.split("/") or path.startswith("/"):
        raise ValueError(f"bad path in patch: {path}")
    if path in REGISTRATION:
        return module
    m = MODULE_PATH_RE.fullmatch(path)
    if not m:
        raise ValueError(f"patch touches {path} outside the test module")
    if module not in (None, m.group(1)):
        raise ValueError("patch has more than one test module")
    return m.group(1)


def _check(patch_text):
    module = None
    seen = False
    old = new = 0
    for line in patch_text.split("\n"):
        if old or new:
            if line.startswith("-"):
                old -= 1
            elif line.startswith("+"):
                new -= 1
            elif line.startswith(" ") or line == "":
                old -= 1
                new -= 1
            if old < 0 or new < 0:
                raise ValueError("malformed hunk in patch")
            continue
        if line.startswith("diff --git "):
            m = HEADER_RE.fullmatch(line)
            if not m or m.group(1) != m.group(2):
                raise ValueError(f"unsupported diff header: {line[:100]}")
            module = _path(m.group(1), module)
            seen = seen or m.group(1) not in REGISTRATION
        elif line.startswith(("--- ", "+++ ")):
            name = line[4:].split("\t")[0]
            if name != "/dev/null":
                if not name.startswith(("a/", "b/")):
                    raise ValueError(f"unsupported patch line: {line[:100]}")
                module = _path(name[2:], module)
                seen = seen or name[2:] not in REGISTRATION
        elif UNSUPPORTED_RE.match(line):
            raise ValueError(f"unsupported patch line: {line[:100]}")
        else:
            h = HUNK_RE.match(line)
            if h:
                old = int(h.group(1) if h.group(1) is not None else 1)
                new = int(h.group(2) if h.group(2) is not None else 1)
    if not seen:
        raise ValueError("patch has no test module")
    return module


def extract(patch, dest) -> Path:
    data = Path(patch).read_bytes()
    module = _check(data.decode("latin-1"))
    dest = Path(dest).absolute()
    shutil.rmtree(dest, ignore_errors=True)
    dest.mkdir(parents=True)
    env = {**os.environ, "GIT_CEILING_DIRECTORIES": str(dest.parent)}
    _git("apply", f"--include={MODULES}/{module}/*", "-", cwd=dest, env=env, stdin=data)
    return dest / MODULES / module


@cli.command("pack")
def pack_command(argv) -> int:
    args = list(argv)
    opts = {}
    while args:
        flag = args[0]
        if flag not in ("--module", "--title") or len(args) < 2:
            print("usage: pgt pack [--module DIR] [--title TEXT]", file=sys.stderr)
            return 2
        opts[flag] = args[1]
        del args[:2]
    module = Path(opts.get("--module") or config.job() / "test")
    try:
        m = manifest_mod.load(module / "test.json")
        path = pack(module, m, opts.get("--title"))
    except manifest_mod.ManifestError as e:
        print("; ".join(e.errors), file=sys.stderr)
        return 2
    except (ValueError, OSError) as e:
        print(" ".join(str(e).split()), file=sys.stderr)
        return 2
    print(path)
    return 0
