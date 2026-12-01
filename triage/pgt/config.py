import json
import os
import re
import tempfile
import tomllib
from dataclasses import asdict, dataclass
from datetime import datetime, timezone
from pathlib import Path

FLAVORS = ("debug", "release")

DEFAULT_LIMITS = {"custom_builds": 3, "build_timeout_s": 900, "bisect_steps": 12}


@dataclass(frozen=True)
class Version:
    name: str
    branch: str
    build_system: str
    injection_points: bool
    llvm: bool


@dataclass(frozen=True)
class Install:
    version: str
    flavor: str
    pg_version: str
    sha: str
    src_sha: str
    built_at: str
    injection_points: bool
    state: str
    src: str
    build: str
    inst: str

    @property
    def key(self):
        return f"{self.version}/{self.flavor}"


@dataclass(frozen=True)
class Target:
    kind: str
    version: str | None
    flavor: str | None
    n: int | None


def root() -> Path:
    value = os.environ.get("PGT_ROOT")
    if not value:
        raise RuntimeError("PGT_ROOT is not set")
    return Path(value)


def job() -> Path:
    return Path(os.environ["PGT_JOB"]) if "PGT_JOB" in os.environ else Path.cwd()


def versions() -> list[Version]:
    default = Path(__file__).resolve().parent.parent / "versions.toml"
    path = Path(os.environ.get("PGT_VERSIONS", default))
    with open(path, "rb") as f:
        data = tomllib.load(f)
    return [Version(**v) for v in data["version"]]


def builds_path() -> Path:
    return root() / "inst" / "builds.json"


def load_builds() -> dict[str, Install]:
    try:
        data = json.loads(builds_path().read_text())
    except FileNotFoundError:
        return {}
    return {k: Install(**v) for k, v in data["installs"].items()}


def save_builds(installs: dict[str, Install]) -> None:
    path = builds_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    data = {
        "refreshed_at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        "installs": {k: asdict(v) for k, v in installs.items()},
    }
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix="builds.", suffix=".tmp")
    try:
        with os.fdopen(fd, "w") as f:
            json.dump(data, f, indent=2)
            f.write("\n")
        os.replace(tmp, path)
    except BaseException:
        Path(tmp).unlink(missing_ok=True)
        raise


def limits() -> dict:
    result = dict(DEFAULT_LIMITS)
    try:
        env = json.loads((job() / "env.json").read_text())
    except FileNotFoundError:
        return result
    result.update(env.get("limits", {}))
    return result


def parse_target(text: str) -> Target:
    m = re.fullmatch(r"custom:(\d+)", text)
    if m:
        return Target("custom", None, None, int(m.group(1)))
    name, _, flavor = text.partition("/")
    flavor = flavor or "debug"
    if name not in {v.name for v in versions()} or flavor not in FLAVORS:
        raise ValueError(f"bad target: {text!r}")
    return Target("install", name, flavor, None)
