#!/usr/bin/env bash
# Writes the schema, the public data and the private data of the database to
# $DUMP_ROOT as one set per month. list.txt on stdin says what is public.
# Runs next to the database, the wrappers of the deployments start it there.
#
#   public/schema-YYYY-MM.sql.gz         all tables, no data
#   public/public-data-YYYY-MM.sql.gz    the public rows, columns and values
#   private/private-data-YYYY-MM.sql.gz  everything else
#   private/public-data-YYYY-MM.list     the list that public-data was made with
#
# Import order: schema, public-data, private-data, the data files each after
# SET session_replication_role = replica.
set -euo pipefail
umask 022

DUMP_ROOT="${DUMP_ROOT:-/dumps}"
STAMP="${STAMP:-$(date +%Y-%m)}"
RETENTION_DAYS="${RETENTION_DAYS:-365}"
LOCK_WAIT_MS="${LOCK_WAIT_MS:-60000}"
export PGUSER="${PGUSER:-${POSTGRES_USER:-postgres}}"
export PGDATABASE="${PGDATABASE:-${POSTGRES_DB:-hackorum}}"
DUMP_LIST="$(cat)"
export DUMP_LIST

PSQL=(psql -X -v ON_ERROR_STOP=1 -Atq)
DUMP=(pg_dump --format=plain --no-owner --no-privileges --lock-wait-timeout="$LOCK_WAIT_MS")
if [[ "$(pg_dump --help)" == *--no-statistics* ]]; then DUMP+=(--no-statistics); fi

mkdir -p "$DUMP_ROOT/public" "$DUMP_ROOT/private"
cd "$DUMP_ROOT"
exec 9> private/.lock
flock -n 9 || { echo "another dump is running" >&2; exit 1; }

# public is served live: write elsewhere, move when all are complete
WORK=private/work.tmp
rm -rf private/work.tmp
mkdir "$WORK"

CHANGING=()
finish() {
  local status=$?
  trap - EXIT
  set +e
  if [ ${#CHANGING[@]} -gt 0 ]; then
    echo "putting the published files back" >&2
    for f in "${CHANGING[@]}"; do
      # still the same file if it was not changed yet, mv refuses that
      if [ "$WORK/old/$f" -ef "$f" ]; then continue; fi
      if [ -e "$WORK/old/$f" ]; then mv -f "$WORK/old/$f" "$f"; else rm -f "${f:?}"; fi
    done
  fi
  rm -rf private/work.tmp
  exit "$status"
}
trap finish EXIT
trap 'exit 1' INT TERM HUP

# psql runs what plan() prints: no function of the database may have a say in that,
# so only the expressions of the list are read with public in the search path
SETTINGS="SET search_path = pg_catalog; SET standard_conforming_strings = on; SET statement_timeout = 0; SET idle_in_transaction_session_timeout = 0;
DO 'BEGIN PERFORM set_config(name, ''0'', false) FROM pg_settings WHERE name = ''transaction_timeout''; END';
SET client_min_messages = warning; SET row_security = off; SET client_encoding = 'UTF8';
SET datestyle = ISO; SET intervalstyle = postgres; SET extra_float_digits = 3; SET synchronize_seqscans = off; SET work_mem = '256MB';
SET lock_timeout = $LOCK_WAIT_MS;"

# A table that is rewritten or truncated later looks empty in an older snapshot,
# so lock all before it is taken. Again until no new ones came up while waiting.
LOCK_TABLES="DO 'DECLARE t regclass; found boolean := true;
BEGIN
  WHILE found LOOP
    found := false;
    FOR t IN SELECT oid FROM pg_class c WHERE relnamespace = ''public''::regnamespace AND relkind IN (''r'', ''p'')
      AND NOT EXISTS (SELECT FROM pg_locks WHERE pid = pg_backend_pid() AND relation = c.oid AND mode = ''AccessShareLock'')
    LOOP
      EXECUTE format(''LOCK TABLE %s IN ACCESS SHARE MODE'', t);
      found := true;
    END LOOP;
  END LOOP;
END';"

# this session keeps the locks and the snapshot that all files are read from
coproc HOLD { "${PSQL[@]}"; }
echo "$SETTINGS BEGIN ISOLATION LEVEL READ COMMITTED; $LOCK_TABLES SELECT pg_export_snapshot();" >&"${HOLD[1]}"
read -r SNAPSHOT <&"${HOLD[0]}"
DUMP+=("--snapshot=$SNAPSHOT")

# The later sessions need locks of their own, all at once at their start. If a
# migration waits for this job by then, they give up and let it through.
SESSION="$SETTINGS BEGIN ISOLATION LEVEL REPEATABLE READ; SET TRANSACTION SNAPSHOT '$SNAPSHOT'; $LOCK_TABLES"

# plan list|tables|public|private: checks the list and prints what it means
plan() {
  { echo "$SESSION"; cat <<'SQL'; } | "${PSQL[@]}" -v part="$1" -f -
\getenv list DUMP_LIST

-- one entry per line: comments dropped, continuation lines joined
CREATE TEMP TABLE line AS
SELECT n, regexp_replace(rtrim(line), '^\s+', ' ') AS line, line ~ '^\s' AS nested
FROM regexp_split_to_table(
  regexp_replace(regexp_replace(E'\n' || :'list', '\n[ \t]*#[^\n]*', '', 'g'), '\n {4,}', ' ', 'g'),
  '\n') WITH ORDINALITY AS x(line, n)
WHERE line ~ '\S';

CREATE TEMP TABLE entry AS
SELECT n, kind, name, expr, CASE WHEN nested THEN max(n) FILTER (WHERE NOT nested) OVER (ORDER BY n) END AS parent
FROM (
  SELECT n, nested,
    CASE
      WHEN NOT nested AND line ~ '^version \d+$' THEN 'version'
      WHEN NOT nested AND line ~ '^set \w+: \S' THEN 'set'
      WHEN NOT nested AND line ~ '^(table|private) \w+$' THEN split_part(line, ' ', 1)
      WHEN nested AND line ~ '^ rows: \S' THEN 'rows'
      WHEN nested AND line ~ '^ \w+(: \S.*)?$' THEN 'public'
      WHEN nested AND line ~ '^ \w+ private(: \S.*)?$' THEN 'private_column'
    END AS kind,
    CASE WHEN nested THEN substring(line FROM '^ (\w+)') ELSE substring(line FROM '^\w+ (\w+)') END AS name,
    substring(line FROM '^[^:]*: (.*)$') AS expr
  FROM line
) l;

CREATE TEMP TABLE col AS
SELECT e.name AS tab, c.name AS col, c.kind = 'public' AS public, c.expr
FROM entry e JOIN entry c ON c.parent = e.n WHERE c.kind IN ('public', 'private_column');

CREATE TEMP TABLE att AS
SELECT c.relname::text AS tab, a.attname::text AS col, a.attnum, a.attgenerated <> '' AS generated,
  -- a domain can refuse NULL in more ways than its own NOT NULL
  a.attnotnull OR t.typtype = 'd' AS needed, a.attidentity = 'a' AS always_identity,
  a.atthasdef OR a.attidentity <> '' OR t.typdefaultbin IS NOT NULL AS has_default,
  CASE WHEN d.adbin::text LIKE '{CONST %' THEN pg_get_expr(d.adbin, d.adrelid) END AS constant,
  pg_get_serial_sequence(format('public.%I', c.relname), a.attname) AS seq,
  array_position(i.indkey::int2[], a.attnum) AS pk
FROM pg_class c
JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
JOIN pg_type t ON t.oid = a.atttypid
LEFT JOIN pg_attrdef d ON d.adrelid = c.oid AND d.adnum = a.attnum
LEFT JOIN pg_index i ON i.indrelid = c.oid AND i.indisprimary
WHERE c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r', 'p');

DO $$
DECLARE problems text;
BEGIN
  SELECT string_agg(p, E'\n') INTO problems FROM (
    SELECT 'cannot read: ' || line FROM line JOIN entry USING (n) WHERE kind IS NULL
    UNION ALL SELECT 'not below a table: ' || c.name FROM entry c LEFT JOIN entry e ON e.n = c.parent
      WHERE c.kind IN ('rows', 'public', 'private_column') AND e.kind IS DISTINCT FROM 'table'
    UNION ALL SELECT 'needs exactly one version' WHERE (SELECT count(*) FROM entry WHERE kind = 'version') <> 1
    UNION ALL SELECT 'listed twice: ' || name FROM entry WHERE kind IN ('table', 'private', 'set') GROUP BY name HAVING count(*) > 1
    UNION ALL SELECT format('listed twice: %s.%s', tab, col) FROM col GROUP BY tab, col HAVING count(*) > 1
    UNION ALL SELECT 'two rules for the rows of: ' || e.name FROM entry e JOIN entry c ON c.parent = e.n
      WHERE c.kind = 'rows' GROUP BY e.n, e.name HAVING count(*) > 1
    UNION ALL SELECT 'no such table: ' || name FROM entry
      WHERE kind IN ('table', 'private') AND name NOT IN (SELECT tab FROM att)
    UNION ALL SELECT 'no public column: ' || name FROM entry WHERE kind = 'table'
      AND NOT EXISTS (SELECT 1 FROM col WHERE tab = name AND public)
    UNION ALL SELECT format('no such column: %s.%s', tab, col) FROM col LEFT JOIN att USING (tab, col)
      WHERE att.attnum IS NULL AND tab IN (SELECT tab FROM att)
    UNION ALL SELECT format('generated column: %s.%s', tab, col) FROM col JOIN att USING (tab, col) WHERE generated
  ) x(p);
  IF problems IS NOT NULL THEN RAISE EXCEPTION E'the list does not fit:\n%', problems; END IF;
END $$;

-- shown: what the public file has for a column, NULL if it depends on the import
CREATE TEMP TABLE field AS
SELECT att.tab, att.col, attnum, seq, pk,
  coalesce(c.public OR c.expr IS NOT NULL, false) AS written, needed AND NOT has_default AS needed, always_identity,
  coalesce(c.public AND c.expr IS NULL, false) AS plain,
  CASE
    WHEN c.expr IS NOT NULL THEN '(' || c.expr || ')'
    WHEN c.public THEN format('%I', att.col)
    WHEN has_default THEN constant
    ELSE 'NULL'
  END AS shown
FROM att LEFT JOIN col c USING (tab, col)
WHERE NOT generated AND att.tab IN (SELECT name FROM entry WHERE kind = 'table');

CREATE TEMP TABLE tab AS
SELECT f.tab, min(r.expr) AS rows,
  string_agg(format('%I', col), ', ' ORDER BY attnum) FILTER (WHERE written) AS public_cols,
  string_agg(CASE WHEN plain THEN shown ELSE shown || format(' AS %I', col) END, ', ' ORDER BY attnum) FILTER (WHERE written) AS public_exprs,
  string_agg(format('%I', col), ', ' ORDER BY attnum) AS all_cols,
  string_agg(format('%I.%I', f.tab, col), ', ' ORDER BY pk) FILTER (WHERE pk IS NOT NULL) AS pk_order,
  string_agg(format('%I', col), ', ' ORDER BY pk) FILTER (WHERE pk IS NOT NULL) AS pk,
  string_agg(format('t.%1$I = p.%1$I', col), ' AND ' ORDER BY pk) FILTER (WHERE pk IS NOT NULL) AS pk_join,
  coalesce(bool_and(plain) FILTER (WHERE pk IS NOT NULL), false) AND NOT bool_or(always_identity AND NOT plain) AS updatable,
  bool_and(plain) AND min(r.expr) IS NULL AS complete,
  string_agg(format('%I', col), ', ' ORDER BY attnum) FILTER (WHERE NOT plain) AS hidden_cols,
  string_agg(format('%1$I = p.%1$I', col), ', ' ORDER BY attnum) FILTER (WHERE NOT plain) AS hidden_sets,
  string_agg(CASE WHEN shown IS NULL THEN 'true' ELSE format('%I::text IS DISTINCT FROM (%s)::text', col, shown) END, ' OR ' ORDER BY attnum)
    FILTER (WHERE NOT plain) AS hidden_differs,
  string_agg(format('SELECT pg_catalog.setval(%L, (SELECT COALESCE(max(%I), 0) + 1 FROM public.%I), false);', seq, col, f.tab), ' ')
    FILTER (WHERE seq IS NOT NULL) AS setvals
FROM field f
JOIN entry e ON e.kind = 'table' AND e.name = f.tab
LEFT JOIN entry r ON r.parent = e.n AND r.kind = 'rows'
GROUP BY f.tab;

DO $$
DECLARE bad text;
BEGIN
  SELECT string_agg(tab || '.' || col, ', ') INTO bad FROM field WHERE needed AND NOT written;
  IF bad IS NOT NULL THEN RAISE EXCEPTION 'the list needs a value for the public file: %', bad; END IF;
END $$;

SELECT :'part' = 'list' AS list, :'part' = 'tables' AS tables, :'part' = 'public' AS public, :'part' = 'private' AS private \gset

\if :list
  SELECT CASE
    WHEN e.kind IN ('version', 'set', 'private') THEN concat_ws(' ', e.kind, e.name, e.expr)
    WHEN e.kind = 'table' THEN concat_ws(' ', 'table', e.name, 'rows', coalesce(r.expr, 'all'))
    ELSE concat_ws(' ', 'column', p.name || '.' || e.name, e.kind, e.expr) END
  FROM entry e LEFT JOIN entry p ON p.n = e.parent LEFT JOIN entry r ON r.parent = e.n AND r.kind = 'rows'
  WHERE e.kind <> 'rows';
\elif :tables
  SELECT tab FROM tab ORDER BY tab;
\else
  -- a printed SELECT 'text' puts this text into the dump file
  SELECT format('CREATE TEMP TABLE %I AS %s; ANALYZE %1$I;', name, expr) FROM entry WHERE kind = 'set' ORDER BY n;
  SELECT format('SELECT %L;', s) FROM unnest(ARRAY[
    'SET statement_timeout = 0;', 'SET lock_timeout = 0;', 'SET client_encoding = ''UTF8'';',
    'SET standard_conforming_strings = on;', 'SET client_min_messages = warning;']) s;
\endif

\if :public
  SELECT concat_ws(E'\n',
    format('SELECT %L;', format('COPY public.%I (%s) FROM stdin;', tab, public_cols)),
    format('COPY (SELECT %s FROM public.%I%s%s) TO STDOUT;', public_exprs, tab, ' WHERE ' || rows, ' ORDER BY ' || pk_order),
    format('SELECT %L;', '\.'),
    'SELECT ' || quote_literal(setvals) || ';')
  FROM tab ORDER BY tab;
\endif

\if :private
  -- the hidden values of the public rows, then the other rows
  SELECT concat_ws(E'\n',
    format('SELECT %L;', format('CREATE TEMP TABLE hidden AS SELECT %s, %s FROM public.%I WITH NO DATA;', pk, hidden_cols, tab)),
    format('SELECT %L;', format('COPY hidden (%s, %s) FROM stdin;', pk, hidden_cols)),
    format('COPY (SELECT %s, %s FROM public.%I WHERE (%s) AND (%s) ORDER BY %s) TO STDOUT;',
      pk, hidden_cols, tab, coalesce(rows, 'true'), hidden_differs, pk_order),
    format('SELECT %L;', '\.'),
    format('SELECT %L;', format('UPDATE public.%I t SET %s FROM hidden p WHERE %s;', tab, hidden_sets, pk_join)),
    'SELECT ''DROP TABLE hidden;'';')
  FROM tab WHERE hidden_cols IS NOT NULL AND updatable ORDER BY tab;

  SELECT concat_ws(E'\n',
    format('SELECT %L;', format('COPY public.%I (%s) FROM stdin;', tab, all_cols)),
    format('COPY (SELECT %s FROM public.%I WHERE (%s) IS NOT TRUE ORDER BY %s) TO STDOUT;', all_cols, tab, rows, pk_order),
    format('SELECT %L;', '\.'))
  FROM tab WHERE rows IS NOT NULL AND updatable ORDER BY tab;

  -- no public primary key to match the rows, or a value that UPDATE cannot set: load the table again
  SELECT concat_ws(E'\n',
    format('SELECT %L;', format('DELETE FROM public.%I;', tab)),
    format('SELECT %L;', format('COPY public.%I (%s) FROM stdin;', tab, all_cols)),
    format('COPY (SELECT %s FROM public.%I%s) TO STDOUT;', all_cols, tab, ' ORDER BY ' || pk_order),
    format('SELECT %L;', '\.'))
  FROM tab WHERE NOT complete AND NOT updatable ORDER BY tab;

  -- the source can have ids that its sequences do not know about
  SELECT format('SELECT %L;', format(
    'SELECT pg_catalog.setval(%L, id) FROM (SELECT max(%I) AS id FROM public.%I) t, %s s WHERE id > last_value OR (id = last_value AND NOT is_called);',
    seq, col, tab, seq))
  FROM att WHERE seq IS NOT NULL ORDER BY tab, attnum;
\endif
SQL
}

data() {
  local sql
  sql="$(plan "$1")"
  "${PSQL[@]}" -f - <<<"$SESSION
SET search_path = public;
$sql
COMMIT;"
}

plan list | LC_ALL=C sort > "$WORK/list"
# A worker from an older release can confirm mail after the initial capture.
# Check the actual rows in the same snapshot as pg_dump.
ready="$("${PSQL[@]}" -f - <<<"$SESSION
SELECT EXISTS (SELECT FROM public.mail_rebuilds WHERE id = 1 AND completed_at IS NOT NULL)
   AND NOT EXISTS (
     SELECT FROM public.messages m
     WHERE m.state = 'sent' AND (m.sent_at IS NOT NULL OR m.sent_via_identity_id IS NOT NULL
       OR EXISTS (SELECT FROM public.mail_repairs r WHERE r.message_id = m.id))
       AND NOT EXISTS (
         SELECT FROM public.mail_repairs r WHERE r.message_id = m.id
           AND r.outcome IN ('confirmed', 'repaired', 'unchanged')
       )
   );
COMMIT;")"
if [[ "$ready" != t ]]; then
  echo "Mail repair or statistics rebuild incomplete" >&2
  exit 1
fi

plan tables > "$WORK/tables"
PUBLIC_TABLES=()
while read -r table; do PUBLIC_TABLES+=("--exclude-table-data=public.$table"); done < "$WORK/tables"

echo "Writing dumps for $STAMP to $DUMP_ROOT..."
"${DUMP[@]}" --schema-only | gzip -9 > "$WORK/schema"
data public | gzip -9 > "$WORK/public-data"
# This pg_dump also has the positions of all id sequences. --exclude-table would
# not lock the other tables, and then wait without a limit behind a migration.
{ "${DUMP[@]}" --data-only "${PUBLIC_TABLES[@]}"; data private; } | gzip -9 > "$WORK/private-data"

touch -r "$WORK/list" "$WORK"/{schema,public-data,private-data}

SCHEMA_FILE="public/schema-$STAMP.sql.gz"
PUBLIC_FILE="public/public-data-$STAMP.sql.gz"
PRIVATE_FILE="private/private-data-$STAMP.sql.gz"
LIST_FILE="private/public-data-$STAMP.list"
NEW=("$SCHEMA_FILE" "$PUBLIC_FILE" "$PRIVATE_FILE" "$LIST_FILE")

# an older public file goes if its list has anything that the new one does not have
: > "$WORK/remove"
for file in public/public-data-*.sql.gz public/schema-*.sql.gz; do
  [ -e "$file" ] || continue
  month="${file%.sql.gz}"
  month="${month#public/public-data-}"
  month="${month#public/schema-}"
  if [ "$month" = "$STAMP" ]; then continue; fi
  list="private/public-data-$month.list"
  if [ -s "$list" ] && [ -e "public/public-data-$month.sql.gz" ]; then
    missing="$(LC_ALL=C comm -23 "$list" "$WORK/list")"
    if [ -z "$missing" ]; then continue; fi
  fi
  echo "Removing $file, made with other rules"
  printf '%s\0' "$file" >> "$WORK/remove"
  if [ -e "$list" ]; then printf '%s\0' "$list" >> "$WORK/remove"; fi
done
find public private -maxdepth 1 \( -name '*.sql.gz' -o -name '*.list' \) \
  ! -name "*-$STAMP.*" -mtime "+$RETENTION_DAYS" -print -fprint0 "$WORK/expired"
sort -zu "$WORK/remove" "$WORK/expired" > "$WORK/old-files"
mapfile -d '' -t OLD < "$WORK/old-files"

# all of it or nothing
mkdir -p "$WORK/old/public" "$WORK/old/private"
for f in "${NEW[@]}" "${OLD[@]}"; do
  if [ -e "$f" ]; then ln -f "$f" "$WORK/old/$f"; fi
done
CHANGING=("${NEW[@]}" "${OLD[@]}")
# killed in between, a public file must not end up next to the list of another one
rm -f "${LIST_FILE:?}"
mv "$WORK/private-data" "$PRIVATE_FILE"
mv "$WORK/schema" "$SCHEMA_FILE"
mv "$WORK/public-data" "$PUBLIC_FILE"
mv "$WORK/list" "$LIST_FILE"
for f in "${OLD[@]}"; do rm -f "${f:?}"; done
CHANGING=()
