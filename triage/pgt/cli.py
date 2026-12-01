import os
import sys
import traceback

COMMANDS = {}

USAGE = "usage: pgt <command> [args]"


def command(name):
    def register(fn):
        COMMANDS[name] = fn
        return fn

    return register


def main(argv) -> int:
    try:
        return _dispatch(argv)
    except Exception as e:
        if os.environ.get("PGT_DEBUG") == "1":
            traceback.print_exc()
        print(f"pgt: {type(e).__name__}: {' '.join(str(e).split())}", file=sys.stderr)
        return 2


def _dispatch(argv) -> int:
    if argv and argv[0] not in COMMANDS:
        try:
            target = config.parse_target(argv[0])
        except ValueError:
            target = None
        if target:
            return server.handle(target, argv[1:])
    if not argv or argv[0] not in COMMANDS:
        print(USAGE, file=sys.stderr)
        if COMMANDS:
            print("commands: " + ", ".join(sorted(COMMANDS)), file=sys.stderr)
        return 2
    return COMMANDS[argv[0]](argv[1:])


from . import bisect, builds, config, custom, matrix, pack, runner, server  # noqa: E402,F401
