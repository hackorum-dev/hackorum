#!/usr/bin/env bash
# restore_test.sh [path to restore.sh]: runs restore.sh against stubbed docker, restic, curl and rsync
set -u
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT=$(realpath "${1:-$HERE/../restore.sh}")
ROOT=$(mktemp -d)
trap 'rm -rf "$ROOT"' EXIT
FAILED=0
CASE=""
CASE_OK=1
W=""

report() {
  [ -z "$CASE" ] && return
  if [ "$CASE_OK" = 1 ]; then echo "ok $CASE"; fi
  CASE=""
}
fail() {
  echo "FAIL $CASE: $1"
  CASE_OK=0
  FAILED=1
}

make_stubs() {
  mkdir -p "$W/bin"
  cat > "$W/bin/log.sh" <<'STUB'
tool=$(basename "$0")
{ printf '%s' "$tool"; for a in "$@"; do printf ' [%s]' "$a"; done; echo; } >> "$W/calls.log"
STUB
  cat > "$W/bin/docker" <<'STUB'
#!/usr/bin/env bash
. "$(dirname "$0")/log.sh"
case " $* " in
  *" psql "*) sed 's/^/stdin: /' >> "$W/calls.log" ;;
  *" config --services"*) printf '%s\n' ${STUB_SERVICES:-web jobs imap_worker_local umami} ;;
esac
exit 0
STUB
  cat > "$W/bin/restic" <<'STUB'
#!/usr/bin/env bash
. "$(dirname "$0")/log.sh"
case "$1" in
  snapshots) echo '[{"short_id":"abc12345","time":"2026-11-30T02:00:00.000000000Z"}]' ;;
  restore)
    while [ $# -gt 0 ]; do
      case "$1" in
        --target) T="$2"; shift 2 ;;
        --include) P="$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    case "$P" in
      "$HACKORUM_DUMPS_ROOT/daily") mkdir -p "$T$P"; echo x > "$T$P/hackorum.dump"; echo x > "$T$P/umami.dump" ;;
      "$HACKORUM_MAIL_DATA") [ "${STUB_HAS_MAIL:-1}" = 0 ] || mkdir -p "$T$P" ;;
      "$HACKORUM_ROOT/dms") [ "${STUB_HAS_DMS:-1}" = 0 ] || mkdir -p "$T$P" ;;
    esac ;;
esac
exit 0
STUB
  for t in curl rsync; do
    cat > "$W/bin/$t" <<'STUB'
#!/usr/bin/env bash
. "$(dirname "$0")/log.sh"
exit 0
STUB
  done
  chmod +x "$W"/bin/*
}

# run_case NAME [VAR=value ...] -- [restore.sh args]
run_case() {
  report
  CASE=$1; CASE_OK=1; shift
  W=$(mktemp -d "$ROOT/case.XXXX")
  local vars=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do vars+=("$1"); shift; done
  shift
  mkdir -p "$W/platform/restic" "$W/platform/textfile" "$W/hackorum/secrets" "$W/dumps"
  cp "$SCRIPT" "$W/platform/restic/restore.sh"
  echo "ROLES FILE" > "$W/hackorum/secrets/db_roles.sql"
  : > "$W/calls.log"
  make_stubs
  {
    echo "HACKORUM_ROOT=$W/hackorum"
    echo "HACKORUM_DUMPS_ROOT=$W/dumps"
    echo "HACKORUM_MAIL_DATA=$W/hackorum/data/mail"
    echo "PLATFORM_ROOT=$W/platform"
    echo "ENV_NAME=staging"
    echo "BACKUP_SOURCE_HOST="
    echo "IMAP_MAILBOX_LABEL=INBOX"
    echo "MAIL_DOMAIN=hackorum.dev"
    echo "RECEIVER_USER=receiver"
    for n in BACKUP RESTORE MONTHLY MAIL_BACKUP; do echo "HEALTHCHECKS_${n}_URL=http://hc.test/x"; done
    echo "RESTIC_REPOSITORY=dummy"
    echo "RESTIC_PASSWORD=dummy"
    echo "RESTIC_CACHE_DIR=$W/cache"
    for v in "${vars[@]}"; do printf '%s=%q\n' "${v%%=*}" "${v#*=}"; done
  } > "$W/platform/restic/restic.env"
  (
    export W PATH="$W/bin:$PATH"
    for v in "${vars[@]}"; do export "${v%%=*}=${v#*=}"; done
    cd "$W" && timeout 60 bash "$W/platform/restic/restore.sh" "$@" < /dev/null > "$W/out" 2>&1
    echo $? > "$W/rc"
  )
}

assert_rc() {
  local rc; rc=$(cat "$W/rc")
  [ "$rc" = "$1" ] || fail "exit code $rc, want $1"
}
assert_log() { grep -qE -- "$1" "$W/calls.log" || fail "calls.log lacks: $1"; }
refute_log() { ! grep -qE -- "$1" "$W/calls.log" || fail "calls.log has: $1"; }
assert_all() {
  grep -qE -- "$1" "$W/calls.log" || { fail "calls.log lacks: $1"; return; }
  ! grep -E -- "$1" "$W/calls.log" | grep -vqE -- "$2" || fail "lines of $1 lack: $2"
}
assert_out() { grep -qE -- "$1" "$W/out" || fail "output lacks: $1"; }
assert_order() {
  local a b
  a=$(grep -nE -- "$1" "$W/calls.log" | head -1 | cut -d: -f1)
  b=$(grep -nE -- "$2" "$W/calls.log" | head -1 | cut -d: -f1)
  [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ] || fail "order: $1 (line ${a:-none}) before $2 (line ${b:-none})"
}
assert_prom() { grep -qE -- "$1" "$W/platform/textfile/restore.prom" || fail "restore.prom lacks: $1"; }

run_case sync_row_deleted_without_mail ENV_NAME=prod RESTORE_MAIL=0 -- --snapshot abc12345
assert_rc 0
assert_log "^stdin: DELETE FROM imap_sync_states$"
assert_order 'DROP DATABASE' '^stdin: ROLES FILE'
assert_order '^stdin: ROLES FILE' '\[pg_restore\].*\[hackorum\]'
assert_order '\[pg_restore\]' '\[db:prepare\]'
assert_order '\[db:prepare\]' '^stdin: DELETE FROM imap_sync_states'
assert_log '\[pg_restore\] \[-U\] \[hackorum_app\] \[-d\] \[hackorum\]'
assert_log '\[pg_restore\] \[-U\] \[umami\] \[-d\] \[umami\]'
refute_log '\[-U\] \[hackorum\].*\[-d\] \[(hackorum|umami)\]'
assert_order '^stdin: DELETE FROM imap_sync_states' '\[up\] \[-d\] \[--remove-orphans\]'
refute_log '\[stop\] \[mailserver\]|^rsync '

run_case sync_row_kept_with_mail ENV_NAME=prod -- --snapshot abc12345
assert_rc 0
refute_log 'imap_sync_states'
assert_log '^rsync .*\[--delete\]'

run_case label_is_data_not_sql ENV_NAME=prod RESTORE_MAIL=0 "IMAP_MAILBOX_LABEL=it's \"x\"; DROP" -- --snapshot abc12345
assert_rc 0
refute_log "\[label=it's \"x\"; DROP\]"
assert_log "^stdin: DELETE FROM imap_sync_states$"

run_case missing_maildir_fails_before_stop ENV_NAME=prod STUB_HAS_MAIL=0 -- --snapshot abc12345
assert_rc 1
assert_out 'snapshot abc12345 has no .*/hackorum/data/mail'
refute_log '\[stop\]|DROP DATABASE|^rsync '
assert_prom 'hackorum_restore_last_status\{host="prod"\} 1'

run_case missing_dms_fails_before_stop ENV_NAME=prod STUB_HAS_DMS=0 -- --snapshot abc12345
assert_rc 1
assert_out 'snapshot abc12345 has no .*/hackorum/dms'
refute_log '\[stop\]|DROP DATABASE|^rsync '

run_case staging_drill_unchanged BACKUP_SOURCE_HOST=oldprod --
assert_rc 0
assert_log '^restic \[snapshots\].*\[--host\] \[oldprod\] \[--tag\] \[nightly\]'
assert_order '\[stop\] \[web\] \[jobs\] \[imap_worker_local\] \[umami\]' 'DROP DATABASE'
assert_order '\[db:prepare\]' '\[staging:sanitize\]'
assert_prom 'hackorum_restore_last_status\{host="staging"\} 0'
assert_log '^stdin: DELETE FROM imap_sync_states'

run_case read_only_takes_no_lock RESTIC_READ_ONLY=1 BACKUP_SOURCE_HOST=oldprod --
assert_rc 0
assert_all '^restic ' '\[--no-lock\]'
refute_log '^restic .*\[--retry-lock\]'

run_case read_write_waits_for_lock RESTIC_READ_ONLY=0 ENV_NAME=prod -- --from-host hackorum.dev
assert_rc 0
assert_all '^restic ' '\[--retry-lock\] \[30m\]'
refute_log '^restic .*\[--no-lock\]'

run_case orchestrator_stopped_before_drop ENV_NAME=prod RESTORE_MAIL=0 "STUB_SERVICES=web jobs imap_worker_local orchestrator umami" -- --snapshot abc12345
assert_rc 0
assert_order '\[stop\] .*\[orchestrator\]' 'DROP DATABASE'

report
exit "$FAILED"
