#!/bin/bash
# © 2026 CubeCoders Limited. All Rights Reserved.
#
# migrate-db.sh BASE_DIR
#
# Runs Funcom's schema migrations (updatedb.py from the db-utils image)
# against the running postgres before other services start. Idempotent:
# applied patches are tracked in dune.patches.
#
# updatedb.py exit codes (funcomdb/app.py):
#   0  success or already up to date
#   1  ConnectionFailure: postgres unreachable
#   6  PatchHasDifference: patch differs from schema, needs manual review
#   7  InvalidLegacyPatchFound: corrupt legacy patch file
#   8  InvalidPatchFilesFound: malformed patch file name
#   9  UnregisteredPatchesFound: DB has patches this build doesn't know (downgrade)
#  10  DatabaseSetupForTestFailed: internal test setup error
set -e

BASE="${1:-${DUNE_BASE_DIR:-}}"
export SOURCE="migrate"
source "$(dirname "$(readlink -f "$0")")/lib.sh" "$BASE"

DBU="$EXTRACTED/db-utils"
PG="$EXTRACTED/postgres"

if [ ! -d "$DBU/root/PSQL" ]; then
  log "db-utils image not extracted - install.sh hasn't run yet; skipping migrations"
  exit 0
fi

log "Running Funcom DB migrations (Database/Upgrade/*.sql)..."

# Libs from both images: musl python plus psql/libpq, which the runner shells out to.
LD="$DBU/lib:$DBU/usr/lib:$DBU/usr/local/lib:$PG/lib:$PG/usr/lib:$PG/usr/local/lib"

# Funcom's event_log partition maintenance creates event_log_pN tables
# owned by postgres, and updatedb.py's schema diff (run as dune) then
# fails to lock them. Give every dune-schema table to the dune role first.
# Remove once Funcom fixes partition ownership.
LD_LIBRARY_PATH="$LD" "$PG/usr/local/bin/psql" \
  -h 127.0.0.1 -p "${DUNE_PG_PORT:-15432}" -U postgres -d dune -tA -c \
  "DO \$\$ DECLARE r record; BEGIN \
     FOR r IN SELECT tablename FROM pg_tables \
              WHERE schemaname='dune' AND tableowner<>'dune' LOOP \
       EXECUTE format('ALTER TABLE dune.%I OWNER TO dune', r.tablename); \
       RAISE NOTICE 'reassigned ownership of % to dune', r.tablename; \
     END LOOP; END \$\$;" 2>&1 | sed 's/^/[migrate] /' \
  || warn "table-ownership reassignment failed (non-fatal) - migration may abort"

# Captured output, scanned for errors below because updatedb.py can exit 0 after a fatal error.
MIGRATE_OUT="$RUNTIME/migrate-last.log"

# Per-psql-command timeout read by funcomdb.installation.api._get_command_timeout().
# The 10 minute default is too short for big DDL patches or first-run loads on slow disks.
export FUNCOM_DATABASE_COMMAND_TIMEOUT="${FUNCOM_DATABASE_COMMAND_TIMEOUT:-3600}"
log "DB-command timeout set to ${FUNCOM_DATABASE_COMMAND_TIMEOUT}s (Funcom default: 600s)"

# updatedb.py can go silent for minutes on big DDL, so log progress every
# 30s to show the server has not hung.
_dune_migrate_heartbeat() {
  local started=$1 logfile=$2 last="" line t mins secs
  while sleep 30; do
    if [ -f "$logfile" ]; then
      line=$(tail -n 1 "$logfile" 2>/dev/null | sed 's/^\[migrate\] *//')
    else
      line="(no output yet)"
    fi
    t=$(( $(date +%s) - started ))
    mins=$(( t / 60 )); secs=$(( t % 60 ))
    log "still working - ${mins}m ${secs}s elapsed, latest: ${line:-(idle)}"
  done
}

set +e
MIGRATE_STARTED=$(date +%s)
# Truncate so the heartbeat doesn't report the previous run's output.
: > "$MIGRATE_OUT"
_dune_migrate_heartbeat "$MIGRATE_STARTED" "$MIGRATE_OUT" &
HEARTBEAT_PID=$!
trap 'kill "$HEARTBEAT_PID" 2>/dev/null; wait "$HEARTBEAT_PID" 2>/dev/null || true' EXIT
(
  cd "$DBU/root/PSQL" || exit 99
  PYTHONPATH=. LD_LIBRARY_PATH="$LD" \
    FUNCOM_DATABASE_COMMAND_TIMEOUT="$FUNCOM_DATABASE_COMMAND_TIMEOUT" \
    "$DBU/usr/local/bin/python3" updatedb.py \
      --host "127.0.0.1:${DUNE_PG_PORT:-15432}" \
      --project-database dune --project-user dune --project-password dune \
      --admin-user postgres --admin-password postgres \
      --unattended --local-as-remote --no-backup \
      --postgres-installation "$PG/usr/local" \
      --schema-path "$DBU/root/DuneSandbox/Database" \
      2>&1 | sed 's/^/[migrate] /' | tee "$MIGRATE_OUT"
  # Pass updatedb.py's exit code out; the pipeline's own status is tee's.
  exit ${PIPESTATUS[0]}
)
RC=$?
kill "$HEARTBEAT_PID" 2>/dev/null
wait "$HEARTBEAT_PID" 2>/dev/null || true
trap - EXIT
MIGRATE_ELAPSED=$(( $(date +%s) - MIGRATE_STARTED ))
log "updatedb.py finished after ${MIGRATE_ELAPSED}s (exit=${RC})"
set -e

case $RC in
  0)
    # updatedb.py can log a fatal error (e.g. failed pg_dump schema diff) and still exit 0.
    if [ -f "$MIGRATE_OUT" ] && \
       grep -qE '\[ERROR\]\[app\]|pg_dump: error:|Contact #help-engine-and-editor' "$MIGRATE_OUT"; then
      warn "updatedb.py exited 0 but its output contains failure markers:"
      grep -E '\[ERROR\]\[app\]|pg_dump: error:|Contact #help-engine-and-editor' "$MIGRATE_OUT" | sed 's/^/  /'
      die "Aborting: migration reported success but logged errors - refusing to start against a possibly-stale schema."
    fi
    log "DB migrations complete: success"
    ;;
  9)
    warn "DB has patches the current build doesn't recognise."
    warn "This is the downgrade scenario - Funcom does not support rolling back schema."
    warn "Either roll forward to a newer build, or wipe the database (state/pg/data) to start fresh."
    die "Aborting: refusing to start services against unsupported-downgrade DB state."
    ;;
  6|7|8)
    warn "DB migration completed with structural issues (exit $RC) - see [migrate] lines above"
    warn "Common causes: corrupt or hand-edited patch SQL, malformed patch filename in Database/Upgrade/"
    die "Aborting: schema differences require manual review before services may start."
    ;;
  1)
    die "Couldn't reach postgres at 127.0.0.1:${DUNE_PG_PORT:-15432} - Start Postgres stage must run first."
    ;;
  *)
    die "updatedb.py exited $RC (unrecognised) - refusing to proceed; check [migrate] lines above for context."
    ;;
esac
