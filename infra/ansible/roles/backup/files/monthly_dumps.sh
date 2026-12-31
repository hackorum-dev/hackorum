#!/usr/bin/env bash
set -euo pipefail
set -a; . "$(dirname "$0")/restic.env"; set +a

# Runs db/public_dump/dump.sh in the db container, which describes the files it writes.
# Script and list come from the deployed image, so they fit the database. Not from
# the running container: the app can write there, and the script runs as root in db.
# Runs daily, each run replaces the set of the current month.
# Dumps older than RETENTION_DAYS (default 365) are deleted.

cd "$HACKORUM_ROOT/compose"

ping() { curl -fsS -m 10 --retry 3 -o /dev/null "$HEALTHCHECKS_MONTHLY_URL$1" || true; }
fail() { ping /fail; echo "monthly dumps failed at: $1" >&2; exit 1; }
ping /start
trap 'fail "$BASH_COMMAND"' ERR

from_image() { docker compose -f compose.yml run --rm --no-deps -T -l autoheal=false --entrypoint cat web "/app/db/public_dump/$1"; }
SCRIPT="$(from_image dump.sh)"
LIST="$(from_image list.txt)"
docker compose -f compose.yml exec -T \
  -e PGUSER=hackorum_app -e STAMP="$(date +%Y-%m)" -e RETENTION_DAYS="${RETENTION_DAYS:-365}" \
  db bash -c "$SCRIPT" <<<"$LIST"

ping ""
echo "Done."
