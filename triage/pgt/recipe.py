import os
from pathlib import Path

from . import config

MESON_FULL = ["-Dssl=openssl", "-Dicu=enabled", "-Dlz4=enabled", "-Dzstd=enabled", "-Dlibxml=enabled", "-Dplperl=enabled", "-Dplpython=enabled"]
AUTOCONF_FULL = ["--with-openssl", "--with-icu", "--with-lz4", "--with-zstd", "--with-libxml", "--with-perl", "--with-python"]


def setup(version, flavor, src, build, inst, extra=(), features=None, ccache=None):
    features = features or os.environ.get("PGT_FEATURES", "full")
    ccache = ccache or os.environ.get("PGT_CCACHE", "off")
    if ccache not in ("rw", "off"):
        raise ValueError(f"bad ccache mode: {ccache!r}")
    full = features != "minimal"
    env = {}
    if version.build_system == "meson":
        argv = ["meson", "setup", str(build), str(src), f"--prefix={inst}", "-Dtap_tests=enabled"]
        if full:
            argv += MESON_FULL
            if version.llvm:
                argv.append("-Dllvm=enabled")
        if version.injection_points:
            argv.append("-Dinjection_points=true")
        argv += ["-Dbuildtype=debug", "-Dcassert=true"] if flavor == "debug" else ["-Dbuildtype=debugoptimized", "-Dcassert=false"]
    else:
        argv = [str(Path(src) / "configure"), f"--prefix={inst}", "--enable-debug", "--enable-tap-tests"]
        if full:
            argv += AUTOCONF_FULL
            if version.llvm:
                argv.append("--with-llvm")
        if flavor == "debug":
            argv.append("--enable-cassert")
        env["CFLAGS"] = "-O0 -g" if flavor == "debug" else "-O2 -g"
    argv += list(extra)
    if ccache == "rw":
        env["CC"] = "ccache gcc"
        env["CCACHE_DIR"] = str(config.root() / "ccache")
    return argv, env


def compile(version, build):
    if version.build_system == "meson":
        return ["ninja", "-C", str(build)]
    return ["make", "-C", str(build), f"-j{os.cpu_count()}", "world-bin"]


def install(version, build):
    if version.build_system == "meson":
        return [["ninja", "-C", str(build), "install"], ["ninja", "-C", str(build), "install-test-files"]]
    return [["make", "-C", str(build), "install-world-bin"]]
