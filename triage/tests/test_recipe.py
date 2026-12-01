import os
import unittest
from pathlib import Path
from unittest import mock

from pgt import recipe
from pgt.config import Version

v17 = Version("17", "REL_17_STABLE", "meson", True, True)
v16 = Version("16", "REL_16_STABLE", "meson", False, True)
v15 = Version("15", "REL_15_STABLE", "autoconf", False, True)
SRC, BUILD, INST = Path("/s"), Path("/b"), Path("/i")


class RecipeTest(unittest.TestCase):
    def test_meson_debug_with_injection_points(self):
        argv, env = recipe.setup(v17, "debug", SRC, BUILD, INST)
        self.assertEqual(argv[:4], ["meson", "setup", str(BUILD), str(SRC)])
        for a in ["--prefix=" + str(INST), "-Dbuildtype=debug", "-Dcassert=true", "-Dinjection_points=true", "-Dllvm=enabled", "-Dssl=openssl"]:
            self.assertIn(a, argv)

    def test_meson_release_keeps_injection_points(self):
        argv, _ = recipe.setup(v17, "release", SRC, BUILD, INST)
        self.assertIn("-Dbuildtype=debugoptimized", argv)
        self.assertIn("-Dcassert=false", argv)
        self.assertIn("-Dinjection_points=true", argv)

    def test_meson_16_has_no_injection_points(self):
        self.assertFalse(any("injection_points" in a for a in recipe.setup(v16, "debug", SRC, BUILD, INST)[0]))

    def test_autoconf_release(self):
        argv, env = recipe.setup(v15, "release", SRC, BUILD, INST)
        self.assertEqual(argv[0], str(SRC / "configure"))
        self.assertNotIn("--enable-cassert", argv)
        self.assertIn("--enable-debug", argv)
        self.assertIn("--with-llvm", argv)
        self.assertEqual(env["CFLAGS"], "-O2 -g")

    def test_autoconf_debug(self):
        argv, env = recipe.setup(v15, "debug", SRC, BUILD, INST)
        self.assertIn("--enable-cassert", argv)
        self.assertEqual(env["CFLAGS"], "-O0 -g")

    def test_minimal_features_and_extra(self):
        argv, _ = recipe.setup(v17, "debug", SRC, BUILD, INST, extra=["-Dblocksize=32"], features="minimal")
        self.assertFalse(any(a.startswith(("-Dssl", "-Dicu", "-Dllvm")) for a in argv))
        self.assertEqual(argv[-1], "-Dblocksize=32")

    def test_ccache_modes(self):
        env = lambda mode: recipe.setup(v17, "debug", SRC, BUILD, INST, ccache=mode)[1]
        with mock.patch.dict(os.environ, {"PGT_ROOT": "/r"}):
            self.assertEqual(env("rw"), {"CC": "ccache gcc", "CCACHE_DIR": "/r/ccache"})
        self.assertEqual(env("off"), {})
        with self.assertRaises(ValueError):
            env("ro")

    def test_ccache_default_is_off_and_env_overrides(self):
        env = {k: v for k, v in os.environ.items() if k != "PGT_CCACHE"}
        env["PGT_ROOT"] = "/r"
        with mock.patch.dict(os.environ, env, clear=True):
            self.assertNotIn("CC", recipe.setup(v17, "debug", SRC, BUILD, INST)[1])
            os.environ["PGT_CCACHE"] = "rw"
            self.assertEqual(recipe.setup(v17, "debug", SRC, BUILD, INST)[1]["CC"], "ccache gcc")

    def test_compile_and_install(self):
        self.assertEqual(recipe.compile(v17, BUILD), ["ninja", "-C", str(BUILD)])
        self.assertEqual(recipe.install(v17, BUILD), [["ninja", "-C", str(BUILD), "install"], ["ninja", "-C", str(BUILD), "install-test-files"]])
        self.assertEqual(recipe.install(v15, BUILD), [["make", "-C", str(BUILD), "install-world-bin"]])
        self.assertEqual(recipe.compile(v15, BUILD)[:3], ["make", "-C", str(BUILD)])
        self.assertEqual(recipe.compile(v15, BUILD)[-1], "world-bin")
