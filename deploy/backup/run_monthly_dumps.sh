#!/usr/bin/env bash
set -euo pipefail

# Runs db/public_dump/dump.sh in the db container, which describes the files it writes.
# Run it daily, each run replaces the set of the current month.
# Dumps older than RETENTION_DAYS (default 365) are deleted.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIR="$ROOT/../db/public_dump"
cd "$ROOT"

SCRIPT="$(cat "$DIR/dump.sh")"
docker compose -f docker-compose.yml exec -T \
  -e STAMP="$(date +%Y-%m)" -e RETENTION_DAYS="${RETENTION_DAYS:-365}" \
  db bash -c "$SCRIPT" < "$DIR/list.txt"

echo "Done."
