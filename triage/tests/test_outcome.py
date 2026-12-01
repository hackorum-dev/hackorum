import unittest
from pathlib import Path

from pgt import manifest, outcome

FIXTURES = Path(__file__).parent / "fixtures"


def read(name):
    return (FIXTURES / name).read_text(encoding="utf-8")


def make(**kw):
    data = {"kind": "tap", "module": "hackorum_t1", "tests": ["t_001_x"]}
    data.update(kw)
    return manifest.parse(data)


M = make(bug_checks=["standby rejoins after rewind"])
M_WITH_BUG_LOG = make(bug_checks=[], bug_log="terminated by signal 11")


class TapTest(unittest.TestCase):
    def test_tap_failed_names(self):
        p = outcome.parse_tap(read("tap_fail.txt"))
        self.assertEqual(p.failed, ["standby rejoins after rewind"])

    def test_tap_skip_all(self):
        self.assertTrue(outcome.parse_tap("t/001_x.pl .. skipped: no injection points\n1..0 # SKIP no injection points\n").skipped_all)

    def test_tap_died_without_not_ok(self):
        p = outcome.parse_tap(read("tap_died.txt"))
        self.assertEqual(p.failed, [])
        self.assertFalse(p.clean_end)

    def test_tap_clean(self):
        p = outcome.parse_tap("t/001_x.pl ..\nok 1 - a\nok 2 - b\n1..2\n")
        self.assertEqual(p, outcome.Parsed([], False, True))

    def test_tap_bail_out(self):
        p = outcome.parse_tap("t/001_x.pl ..\nok 1 - a\nBail out!  server did not start\n1..1\n")
        self.assertFalse(p.clean_end)

    def test_tap_todo_is_not_failure(self):
        p = outcome.parse_tap("not ok 1 - known # TODO later\nnot ok 2 - real\n1..2\n")
        self.assertEqual(p.failed, ["real"])

    def test_tap_no_description(self):
        p = outcome.parse_tap("ok 1\nnot ok 2\nnot ok 3 # SKIP x\n1..3\n")
        self.assertEqual(p.failed, ["test 2", "test 3"])

    def test_tap_directive_cut_from_name(self):
        p = outcome.parse_tap("not ok 1 - cleanup # something else\n1..1\n")
        self.assertEqual(p.failed, ["cleanup # something else"])
        p = outcome.parse_tap("not ok 1 - cleanup # TODO x\nnot ok 2 - cleanup # TODO y\n1..2\n")
        self.assertEqual(p.failed, [])

    def test_tap_duplicates_once_in_order(self):
        p = outcome.parse_tap("not ok 1 - b\nnot ok 2 - a\nnot ok 3 - b\n1..3\n")
        self.assertEqual(p.failed, ["b", "a"])

    def test_tap_indented_ignored(self):
        p = outcome.parse_tap("    not ok 1 - inner\n    1..1\nok 1 - outer\n1..1\n")
        self.assertEqual(p.failed, [])
        self.assertTrue(p.clean_end)

    def test_tap_two_files_one_skipped(self):
        p = outcome.parse_tap(read("tap_two_files.txt"))
        self.assertFalse(p.skipped_all)
        self.assertTrue(p.clean_end)

    def test_tap_two_files_all_skipped(self):
        p = outcome.parse_tap("t/001_a.pl .. skipped: x\n1..0 # SKIP x\nt/002_b.pl .. skipped: y\n1..0 # SKIP y\n")
        self.assertTrue(p.skipped_all)

    def test_tap_two_files_second_has_no_plan(self):
        p = outcome.parse_tap(read("tap_two_died.txt"))
        self.assertFalse(p.clean_end)

    def test_tap_empty(self):
        p = outcome.parse_tap("")
        self.assertFalse(p.clean_end)
        self.assertFalse(p.skipped_all)


class RegressTest(unittest.TestCase):
    def test_regress_both_formats(self):
        self.assertEqual(outcome.parse_regress("ok 1         - setup      20 ms\nnot ok 2     - trgm_threshold   143 ms\n1..2\n").failed, ["trgm_threshold"])
        self.assertEqual(outcome.parse_regress("test setup                        ... ok           20 ms\ntest trgm_threshold               ... FAILED      143 ms\n").failed, ["trgm_threshold"])

    def test_regress_parallel_group(self):
        text = ("parallel group (2 tests):  a b\n"
                "     a                            ... ok           10 ms\n"
                "     b                            ... FAILED       12 ms\n")
        p = outcome.parse_regress(text)
        self.assertEqual(p.failed, ["b"])
        self.assertTrue(p.clean_end)
        text = "# parallel group (2 tests)\nok 1         + a    10 ms\nnot ok 2     + b    12 ms\n"
        self.assertEqual(outcome.parse_regress(text).failed, ["b"])

    def test_regress_ignored_failure(self):
        p = outcome.parse_regress("test a                            ... failed (ignored)   10 ms\n")
        self.assertEqual(p.failed, [])

    def test_regress_no_result_lines(self):
        p = outcome.parse_regress("pg_regress: initdb failed\n")
        self.assertFalse(p.clean_end)
        self.assertFalse(p.skipped_all)

    def test_regress_bail_out(self):
        p = outcome.parse_regress("ok 1 - a   10 ms\nBail out!  database system startup failed\n")
        self.assertFalse(p.clean_end)

    def test_regress_clean(self):
        self.assertEqual(outcome.parse_regress("ok 1 - a   10 ms\n1..1\n"), outcome.Parsed([], False, True))


class CrashTest(unittest.TestCase):
    def test_crash_classes(self):
        self.assertEqual(outcome.crash(['TRAP: failed Assert("BufferIsValid(buf)"), File: "bufmgr.c", Line: 100, PID: 1\nLOG:  server process (PID 1) was terminated by signal 6: Aborted\n']), "assert: BufferIsValid(buf)")
        self.assertEqual(outcome.crash(["LOG:  server process (PID 7) was terminated by signal 11: Segmentation fault\n"]), "signal: 11")
        self.assertEqual(outcome.crash(["PANIC:  could not locate a valid checkpoint record\n"]), "panic")
        self.assertIsNone(outcome.crash(["LOG:  database system is ready to accept connections\n"]))

    def test_signal_9_after_other_crash_ignored(self):
        logs = ["LOG:  server process (PID 7) was terminated by signal 11: Segmentation fault\n",
                "LOG:  server process (PID 8) was terminated by signal 9: Killed\n"]
        self.assertEqual(outcome.crash(logs), "signal: 11")
        self.assertEqual(outcome.crash(["PANIC:  x\n", "terminated by signal 9: Killed\n"]), "panic")

    def test_lone_signal_9_reported(self):
        self.assertEqual(outcome.crash(["LOG:  server process (PID 8) was terminated by signal 9: Killed\n"]), "signal: 9")

    def test_assert_wins_over_earlier_signal(self):
        logs = ["terminated by signal 11: Segmentation fault\n", 'TRAP: failed Assert("x > 0"), File: "a.c"\n']
        self.assertEqual(outcome.crash(logs), "assert: x > 0")


class ClassifyTest(unittest.TestCase):
    def test_classify(self):
        P = outcome.Parsed
        self.assertEqual(outcome.classify(P(["standby rejoins after rewind"], False, False), None, False, M), "fail")
        self.assertEqual(outcome.classify(P(["setup done"], False, False), None, False, M), "broken")
        self.assertEqual(outcome.classify(P(["standby rejoins after rewind", "setup done"], False, False), None, False, M), "broken")
        self.assertEqual(outcome.classify(P([], False, False), "signal: 11", False, M), "broken")
        self.assertEqual(outcome.classify(P([], False, False), "signal: 11", True, M_WITH_BUG_LOG), "fail")
        self.assertEqual(outcome.classify(P([], True, True), None, False, M), "skip")
        self.assertEqual(outcome.classify(P([], False, True), None, False, M), "pass")

    def test_dead_script_without_bug_log_is_broken(self):
        self.assertEqual(outcome.classify(outcome.parse_tap(read("tap_died.txt")), None, False, M), "broken")

    def test_clean_run_with_crash_is_broken(self):
        self.assertEqual(outcome.classify(outcome.Parsed([], False, True), "panic", False, M), "broken")

    def test_failed_with_no_declared_checks_is_broken(self):
        self.assertEqual(outcome.classify(outcome.Parsed(["x"], False, True), None, False, M_WITH_BUG_LOG), "broken")


class BugLogTest(unittest.TestCase):
    def test_bug_log_hit(self):
        self.assertFalse(outcome.bug_log_hit(M, ["terminated by signal 11"]))
        self.assertTrue(outcome.bug_log_hit(M_WITH_BUG_LOG, ["a\nLOG: terminated by signal 11: x\n"]))
        self.assertFalse(outcome.bug_log_hit(M_WITH_BUG_LOG, ["nothing", ""]))
        self.assertFalse(outcome.bug_log_hit(M_WITH_BUG_LOG, []))

    def test_bug_log_multiline(self):
        m = make(bug_checks=[], bug_log=r"^PANIC:")
        self.assertTrue(outcome.bug_log_hit(m, ["LOG: x\nPANIC: y\n"]))


class SignatureTest(unittest.TestCase):
    def test_diff_sha_ignores_headers_and_line_numbers(self):
        a = "--- /a/expected/x.out\n+++ /a/results/x.out\n@@ -3,1 +3,1 @@\n- t\n+ f\n"
        b = "--- /b/expected/x.out\n+++ /b/results/x.out\n@@ -9,1 +9,1 @@\n- t\n+ f\n"
        self.assertEqual(outcome.diff_sha(a), outcome.diff_sha(b))
        self.assertNotEqual(outcome.diff_sha(a), outcome.diff_sha(a.replace("+ f", "+ x")))

    def test_diff_sha_keeps_removed_sql_comment(self):
        a = "--- a\n+++ b\n@@ -1 +1 @@\n--- comment\n+ x\n"
        b = "--- a\n+++ b\n@@ -1 +1 @@\n+ x\n"
        self.assertNotEqual(outcome.diff_sha(a), outcome.diff_sha(b))

    def test_signature_checks_sorted(self):
        s = outcome.signature(outcome.Parsed(["b", "a"], False, True), None, None, "x\n")
        self.assertEqual(s.checks, ["a", "b"])

    def test_signature_with_diffs(self):
        diffs = "\n".join(f"+ l{i}" for i in range(100)) + "\n"
        s = outcome.signature(outcome.Parsed(["a"], False, True), "panic", diffs, "not ok 1 - a\n")
        self.assertEqual(s.diff_sha, outcome.diff_sha(diffs))
        self.assertEqual(s.excerpt.splitlines(), [f"+ l{i}" for i in range(60)])
        self.assertEqual(s.crash, "panic")

    def test_signature_excerpt_from_first_not_ok(self):
        lines = [f"ok {i} - x" for i in range(10)] + ["not ok 11 - y"] + [f"# l{i}" for i in range(100)]
        s = outcome.signature(outcome.Parsed(["y"], False, True), None, None, "\n".join(lines) + "\n")
        out = s.excerpt.splitlines()
        self.assertEqual(len(out), 60)
        self.assertEqual(out[0], "not ok 11 - y")
        self.assertIsNone(s.diff_sha)

    def test_signature_excerpt_ignores_indented_not_ok(self):
        out = "    not ok 1 - inner\nnot ok 2 - outer\n"
        s = outcome.signature(outcome.Parsed(["outer"], False, True), None, "", out)
        self.assertEqual(s.excerpt.splitlines()[0], "not ok 2 - outer")
        self.assertIsNone(s.diff_sha)

    def test_signature_excerpt_tail_without_not_ok(self):
        out = "\n".join(f"line {i}" for i in range(100)) + "\n"
        s = outcome.signature(outcome.Parsed([], False, False), None, None, out)
        lines = s.excerpt.splitlines()
        self.assertEqual(lines[0], "line 40")
        self.assertEqual(lines[-1], "line 99")

    def test_to_json(self):
        s = outcome.Signature(["a"], "panic", None, "x")
        self.assertEqual(s.to_json(), {"checks": ["a"], "crash": "panic", "diff_sha": None, "excerpt": "x"})


if __name__ == "__main__":
    unittest.main()
