import hashlib
import re
from dataclasses import asdict, dataclass

EXCERPT_LINES = 60

TAP_RE = re.compile(r"(not ok|ok)(?:\s+(\d+))?(.*)$")
DIRECTIVE_RE = re.compile(r"\s+#\s*(skip|todo)\b.*$", re.I)
PLAN_RE = re.compile(r"1\.\.(\d+)(.*)$")
FILE_MARK_RE = re.compile(r"\S+\.(?:pl|t) \.+")
REGRESS_TAP_RE = re.compile(r"(not ok|ok)\s+\d+\s+[-+]\s+(\S+)")
REGRESS_OLD_RE = re.compile(r"\s*(?:test\s+)?(\S+)\s+\.\.\.\s+(ok|FAILED|failed \(ignored\))")
ASSERT_RE = re.compile(r'TRAP: (?:failed Assert\("(.*?)"\)|FailedAssertion\("(.*?)",)')
SIGNAL_RE = re.compile(r"terminated by signal (\d+)")


@dataclass
class Parsed:
    failed: list
    skipped_all: bool
    clean_end: bool


@dataclass
class Signature:
    checks: list
    crash: str | None
    diff_sha: str | None
    excerpt: str

    def to_json(self):
        return asdict(self)


def _once(names):
    return list(dict.fromkeys(names))


def _tap_segments(lines):
    segments = [[]]
    for line in lines:
        if FILE_MARK_RE.match(line) and segments[-1]:
            segments.append([])
        segments[-1].append(line)
    return segments


def parse_tap(text):
    failed = []
    clean = True
    segments = _tap_segments(text.splitlines())
    skipped_files = 0
    ran = False
    for segment in segments:
        planned = False
        skipped = False
        for line in segment:
            if line.startswith(("Bail out!", "Dubious")):
                clean = False
                continue
            plan = PLAN_RE.match(line)
            if plan:
                planned = True
                if plan.group(1) == "0" and re.search(r"#\s*skip", plan.group(2), re.I):
                    skipped = True
                continue
            m = TAP_RE.match(line)
            if not m:
                continue
            ran = True
            status, number, rest = m.groups()
            directive = DIRECTIVE_RE.search(rest)
            rest = DIRECTIVE_RE.sub("", rest).strip()
            name = rest[1:].strip() if rest.startswith("-") else rest
            if status == "not ok" and not (directive and directive.group(1).lower() == "todo"):
                failed.append(name or f"test {number or '?'}")
        if not planned:
            clean = False
        if skipped:
            skipped_files += 1
    skipped_all = bool(text.strip()) and not ran and skipped_files == len(segments)
    return Parsed(_once(failed), skipped_all, clean)


def parse_regress(text):
    failed = []
    seen = False
    clean = True
    for line in text.splitlines():
        if line.startswith("Bail out!"):
            clean = False
            continue
        m = REGRESS_TAP_RE.match(line)
        if m:
            seen = True
            if m.group(1) == "not ok":
                failed.append(m.group(2))
            continue
        m = REGRESS_OLD_RE.match(line)
        if m:
            seen = True
            if m.group(2) == "FAILED":
                failed.append(m.group(1))
    return Parsed(_once(failed), False, clean and seen)


def crash(logs):
    events = []
    for log in logs:
        for line in log.splitlines():
            a = ASSERT_RE.search(line)
            if a:
                events.append(("assert", a.group(1) or a.group(2)))
            if re.search(r"\bPANIC:", line):
                events.append(("panic", None))
            s = SIGNAL_RE.search(line)
            if s:
                events.append(("signal", s.group(1)))
    events = [e for i, e in enumerate(events) if not (e == ("signal", "9") and i > 0)]
    for kind in ("assert", "panic", "signal"):
        for k, value in events:
            if k == kind:
                return kind if value is None else f"{kind}: {value}"
    return None


def diff_sha(diffs):
    lines = diffs.splitlines()
    kept = []
    for i, line in enumerate(lines):
        if line.startswith("--- ") and i + 1 < len(lines) and lines[i + 1].startswith("+++ "):
            continue
        if line.startswith("+++ ") and i > 0 and lines[i - 1].startswith("--- "):
            continue
        if line.startswith(("+", "-")):
            kept.append(line)
    return hashlib.sha256("\n".join(kept).encode("utf-8")).hexdigest()


def classify(parsed, crash, bug_log_hit, manifest):
    if bug_log_hit:
        return "fail"
    if parsed.skipped_all:
        return "skip"
    if not parsed.failed and not crash and parsed.clean_end:
        return "pass"
    if parsed.failed and all(name in manifest.bug_checks for name in parsed.failed):
        return "fail"
    return "broken"


def bug_log_hit(manifest, logs):
    if manifest.bug_log is None:
        return False
    return any(re.search(manifest.bug_log, log, re.M) for log in logs)


def _excerpt(diffs, output):
    if diffs:
        lines = diffs.splitlines()[:EXCERPT_LINES]
    else:
        lines = output.splitlines()
        start = next((i for i, line in enumerate(lines) if line.startswith("not ok")), None)
        lines = lines[start:start + EXCERPT_LINES] if start is not None else lines[-EXCERPT_LINES:]
    return "\n".join(lines)


def signature(parsed, crash, diffs, output):
    return Signature(checks=sorted(parsed.failed), crash=crash,
                     diff_sha=diff_sha(diffs) if diffs else None,
                     excerpt=_excerpt(diffs, output))
