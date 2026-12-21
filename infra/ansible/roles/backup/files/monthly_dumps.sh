#!/usr/bin/env bash
set -euo pipefail
set -a; . "$(dirname "$0")/restic.env"; set +a

# Create SQL dumps (compressed) into the /dumps volume, one set per month.
# Runs daily, each run replaces the set of the current month.
# Layout (avoids circular dependencies between public and private dumps):
#   /dumps/public/schema-YYYY-MM.sql.gz       Full schema (all tables), no data.
#   /dumps/public/public-data-YYYY-MM.sql.gz  Data only, excluding private tables.
#   /dumps/private/private-data-YYYY-MM.sql.gz  Data only, only private tables.
#
# Import order: schema -> public-data -> private-data.
#
# aliases is split by row: the public dump only gets addresses seen in the
# archive, with the account link (user_id, verified_at) cleared. The private
# dump adds the remaining rows and restores the account links.
# people.default_alias_id pointing to a private-only alias is moved to the
# best archive alias (or NULL) in the public dump, the private dump restores it.
#
# Dumps older than RETENTION_DAYS (default 365) are deleted.

cd "$HACKORUM_ROOT/compose"

ping() { curl -fsS -m 10 --retry 3 -o /dev/null "$HEALTHCHECKS_MONTHLY_URL$1" || true; }
fail() { ping /fail; echo "monthly dumps failed at: $1" >&2; exit 1; }
ping /start
trap 'fail "$BASH_COMMAND"' ERR

TABLES_FILE="${TABLES_FILE:-$(dirname "$0")/private_tables.txt}"
STAMP="$(date +%Y-%m)"
RETENTION_DAYS="${RETENTION_DAYS:-365}"

if [[ ! -f "${TABLES_FILE}" ]]; then
  echo "Private tables file not found: ${TABLES_FILE}" >&2
  exit 1
fi

readarray -t PRIVATE_TABLES < <(grep -E '^[a-z0-9_]+$' "${TABLES_FILE}")

if [[ ${#PRIVATE_TABLES[@]} -eq 0 ]]; then
  echo "No private tables found in ${TABLES_FILE}" >&2
  exit 1
fi

echo "Writing dumps for ${STAMP} to /dumps/public and /dumps/private..."

docker compose -f compose.yml exec -T \
  -e STAMP="${STAMP}" -e RETENTION_DAYS="${RETENTION_DAYS}" -e PRIVATE_TABLES="${PRIVATE_TABLES[*]}" \
  db bash -s <<'SCRIPT'
set -euo pipefail

DUMP=(pg_dump -U hackorum -d "${POSTGRES_DB:-hackorum}" --format=plain --no-owner --no-privileges)
PSQL=(psql -U hackorum -d "${POSTGRES_DB:-hackorum}" -v ON_ERROR_STOP=1 -Atq)

EXCLUDE_ARGS=(--exclude-table-data=public.aliases)
INCLUDE_ARGS=()
for table in ${PRIVATE_TABLES}; do
  EXCLUDE_ARGS+=("--exclude-table-data=public.${table}")
  INCLUDE_ARGS+=("--table=public.${table}")
done

COLS="id, user_id, name, email, primary_alias, created_at, updated_at, verified_at, person_id, sender_count"
IN_ARCHIVE="a.sender_count > 0
  OR EXISTS (SELECT 1 FROM messages m WHERE m.sender_id = a.id)
  OR EXISTS (SELECT 1 FROM mentions mn WHERE mn.alias_id = a.id)"
SETVAL="SELECT pg_catalog.setval('public.aliases_id_seq', COALESCE((SELECT max(id) FROM public.aliases), 1));"

public_aliases() {
  echo "COPY public.aliases (${COLS}) FROM stdin;"
  "${PSQL[@]}" -c "COPY (SELECT id, NULL, name, email, primary_alias, created_at, updated_at, NULL, person_id, sender_count
    FROM aliases a WHERE ${IN_ARCHIVE} ORDER BY id) TO STDOUT"
  echo '\.'
  echo "${SETVAL}"
  echo "UPDATE public.people p SET default_alias_id = (
    SELECT a.id FROM public.aliases a WHERE a.person_id = p.id
    ORDER BY a.name = 'Noname', a.sender_count DESC, a.created_at, a.id LIMIT 1)
  WHERE p.default_alias_id IS NOT NULL
    AND NOT EXISTS (SELECT 1 FROM public.aliases a WHERE a.id = p.default_alias_id);"
}

private_default_aliases() {
  echo "CREATE TEMP TABLE people_private AS SELECT id, default_alias_id FROM public.people WITH NO DATA;"
  echo "COPY people_private (id, default_alias_id) FROM stdin;"
  "${PSQL[@]}" -c "COPY (SELECT p.id, p.default_alias_id FROM people p JOIN aliases a ON a.id = p.default_alias_id
    WHERE NOT (${IN_ARCHIVE}) ORDER BY p.id) TO STDOUT"
  echo '\.'
  echo "UPDATE public.people p SET default_alias_id = pp.default_alias_id FROM people_private pp WHERE p.id = pp.id;"
}

private_aliases() {
  echo "CREATE TEMP TABLE aliases_private AS SELECT ${COLS} FROM public.aliases WITH NO DATA;"
  echo "COPY aliases_private (${COLS}) FROM stdin;"
  "${PSQL[@]}" -c "COPY (SELECT ${COLS} FROM aliases a
    WHERE a.user_id IS NOT NULL OR a.verified_at IS NOT NULL OR NOT (${IN_ARCHIVE}) ORDER BY id) TO STDOUT"
  echo '\.'
  echo "INSERT INTO public.aliases (${COLS}) SELECT ${COLS} FROM aliases_private
    ON CONFLICT (id) DO UPDATE SET user_id = EXCLUDED.user_id, verified_at = EXCLUDED.verified_at;"
  echo "${SETVAL}"
}

mkdir -p /dumps/public /dumps/private

# public is served live: write elsewhere, move when all are complete
TMP=/dumps/private
trap 'rm -f "$TMP"/*.tmp' EXIT

"${DUMP[@]}" --schema-only | gzip -9 > "$TMP/schema.tmp"
{ "${DUMP[@]}" --data-only "${EXCLUDE_ARGS[@]}"; public_aliases; } \
  | gzip -9 > "$TMP/public-data.tmp"
{ "${DUMP[@]}" --data-only "${INCLUDE_ARGS[@]}"; private_aliases; private_default_aliases; } \
  | gzip -9 > "$TMP/private-data.tmp"

mv "$TMP/schema.tmp" "/dumps/public/schema-${STAMP}.sql.gz"
mv "$TMP/public-data.tmp" "/dumps/public/public-data-${STAMP}.sql.gz"
mv "$TMP/private-data.tmp" "/dumps/private/private-data-${STAMP}.sql.gz"

find /dumps/public /dumps/private -name '*.sql.gz' -mtime "+${RETENTION_DAYS}" -print -delete
SCRIPT

ping ""
echo "Done."
