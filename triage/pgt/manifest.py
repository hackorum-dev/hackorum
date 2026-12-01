import json
import re
from dataclasses import dataclass, field
from pathlib import Path

KINDS = ("tap", "regress", "isolation")
OUTCOMES = ("fail", "pass", "skip", "unknown")
TOP_KEYS = {"kind", "module", "tests", "bug_checks", "bug_log", "expected",
            "not_applicable", "needs", "attempts", "opts"}
NEEDS_KEYS = {"injection_points", "debug_patch", "build"}
OPTS_KEYS = {"regress", "temp_config", "extra_install"}

MODULE_RE = re.compile(r"hackorum_t[0-9]+")
NAME_RE = re.compile(r"[A-Za-z0-9_]+")
EXTRA_RE = re.compile(r"contrib/[a-z0-9_]+")
EXPECTED_KEY_RE = re.compile(r"[A-Za-z0-9_.]+/(debug|release)")
VERSION_RE = re.compile(r"[A-Za-z0-9_.]+")


class ManifestError(Exception):
    def __init__(self, errors):
        self.errors = list(errors)
        super().__init__("; ".join(self.errors))


@dataclass(frozen=True)
class Needs:
    injection_points: bool = False
    debug_patch: bool = False
    build: dict | None = None


@dataclass(frozen=True)
class Opts:
    regress: list = field(default_factory=list)
    temp_config: list = field(default_factory=list)
    extra_install: list = field(default_factory=list)


@dataclass(frozen=True)
class Manifest:
    kind: str
    module: str
    tests: list
    bug_checks: list
    bug_log: str | None
    expected: dict
    not_applicable: dict
    needs: Needs
    attempts: int
    opts: Opts

    def expected_for(self, key):
        return self.expected.get(key, "unknown")


def _str_list(value):
    return isinstance(value, list) and all(isinstance(v, str) for v in value)


def _check_names(label, value, pattern, errors):
    if not _str_list(value):
        errors.append(f"{label} must be a list of strings")
        return False
    bad = [v for v in value if not pattern.fullmatch(v)]
    if bad:
        errors.append(f"{label} has invalid names: {bad!r}")
        return False
    return True


def _check_needs(raw, errors):
    if not isinstance(raw, dict):
        errors.append("needs must be an object")
        return Needs()
    unknown = sorted(set(raw) - NEEDS_KEYS)
    if unknown:
        errors.append(f"needs has unknown keys: {unknown}")
    flags = {}
    for key in ("injection_points", "debug_patch"):
        value = raw.get(key, False)
        if not isinstance(value, bool):
            errors.append(f"needs.{key} must be true or false")
            value = False
        flags[key] = value
    build = raw.get("build")
    if build is not None:
        if (not isinstance(build, dict) or set(build) != {"meson", "configure"}
                or not _str_list(build["meson"]) or not _str_list(build["configure"])):
            errors.append("needs.build must be null or {meson: [...], configure: [...]} of strings")
            build = None
        else:
            build = {"meson": list(build["meson"]), "configure": list(build["configure"])}
    return Needs(build=build, **flags)


def _check_opts(raw, errors):
    if not isinstance(raw, dict):
        errors.append("opts must be an object")
        return Opts()
    unknown = sorted(set(raw) - OPTS_KEYS)
    if unknown:
        errors.append(f"opts has unknown keys: {unknown}")
    lists = {}
    for key in OPTS_KEYS:
        value = raw.get(key, [])
        if key == "extra_install":
            ok = _check_names("opts.extra_install", value, EXTRA_RE, errors)
        else:
            ok = _str_list(value)
            if not ok:
                errors.append(f"opts.{key} must be a list of strings")
        lists[key] = list(value) if ok else []
    return Opts(**lists)


def _check_expected(raw, errors):
    if not isinstance(raw, dict):
        errors.append("expected must be an object")
        return {}
    bad_keys = [k for k in raw if not EXPECTED_KEY_RE.fullmatch(k)]
    if bad_keys:
        errors.append(f"expected keys must look like <ver>/<debug|release>: {bad_keys!r}")
    bad_values = [k for k, v in raw.items() if v not in OUTCOMES]
    if bad_values:
        errors.append(f"expected values must be one of {', '.join(OUTCOMES)}: {bad_values!r}")
    return dict(raw) if not bad_keys and not bad_values else {}


def _check_not_applicable(raw, errors):
    if not isinstance(raw, dict):
        errors.append("not_applicable must be an object")
        return {}
    bad_keys = [k for k in raw if not VERSION_RE.fullmatch(k)]
    if bad_keys:
        errors.append(f"not_applicable keys must be version names: {bad_keys!r}")
    if not all(isinstance(v, str) for v in raw.values()):
        errors.append("not_applicable reasons must be strings")
    return dict(raw)


def parse(data):
    if not isinstance(data, dict):
        raise ManifestError(["manifest must be a JSON object"])
    errors = []

    unknown = sorted(set(data) - TOP_KEYS)
    if unknown:
        errors.append(f"unknown keys: {unknown}")
    for key in ("kind", "module", "tests"):
        if key not in data:
            errors.append(f"missing key: {key}")

    kind = data.get("kind")
    kind_ok = "kind" not in data or kind in KINDS
    if "kind" in data and not kind_ok:
        errors.append(f"kind must be one of {', '.join(KINDS)}")

    module = data.get("module")
    if "module" in data and not (isinstance(module, str) and MODULE_RE.fullmatch(module)):
        errors.append("module must match hackorum_t<digits>")

    tests = data.get("tests")
    tests_ok = False
    if "tests" in data:
        if isinstance(tests, list) and not tests:
            errors.append("tests must not be empty")
        else:
            tests_ok = _check_names("tests", tests, NAME_RE, errors)

    bug_checks = data.get("bug_checks", [])
    checks_ok = _str_list(bug_checks) and all(bug_checks)
    if not checks_ok:
        errors.append("bug_checks must be a list of non-empty strings")
        bug_checks = []

    bug_log = data.get("bug_log")
    log_ok = True
    if bug_log is not None:
        if not isinstance(bug_log, str):
            errors.append("bug_log must be a string or null")
            log_ok = False
        elif not bug_log.strip():
            errors.append("bug_log must not be empty")
            log_ok = False
        else:
            try:
                re.compile(bug_log)
            except re.error as e:
                errors.append(f"bug_log is not a valid regular expression: {e}")
                log_ok = False
    if checks_ok and log_ok and not bug_checks and bug_log is None:
        errors.append("one of bug_checks and bug_log is required")

    if checks_ok and tests_ok and kind in ("regress", "isolation"):
        missing = [c for c in bug_checks if c not in tests]
        if missing:
            errors.append(f"bug_checks must be names from tests for {kind}: {missing!r}")

    expected = _check_expected(data.get("expected", {}), errors)
    not_applicable = _check_not_applicable(data.get("not_applicable", {}), errors)
    needs = _check_needs(data.get("needs", {}), errors)
    opts = _check_opts(data.get("opts", {}), errors)

    attempts = data.get("attempts", 1)
    if not isinstance(attempts, int) or isinstance(attempts, bool) or not 1 <= attempts <= 5:
        errors.append("attempts must be an integer from 1 to 5")
        attempts = 1

    if errors:
        raise ManifestError(errors)
    return Manifest(kind=kind, module=module, tests=list(tests), bug_checks=list(bug_checks),
                    bug_log=bug_log, expected=expected, not_applicable=not_applicable,
                    needs=needs, attempts=attempts, opts=opts)


def load(path):
    try:
        data = json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError) as e:
        raise ManifestError([f"cannot read {path}: {e}"])
    except RecursionError:
        raise ManifestError([f"cannot read {path}: nested too deeply"])
    return parse(data)
