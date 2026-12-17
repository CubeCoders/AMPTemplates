#!/bin/bash
# © 2026 CubeCoders Limited. All Rights Reserved.
#
# prestart.sh BASE_DIR
#
# First PreStartStage, run on every start. Safe to re-run.
#
#   1. Decode the JWT and create/keep the WorldName (FLS identity)
#   2. Generate the RMQ secret and a self-signed TLS cert
#   3. Render runtime configs (rabbitmq.conf, postgres.conf)
#   4. initdb and load the schema with resetdb (first run only)
#   5. Add update_maps.sh maps to world-template.yaml (world-template-maps.py);
#      mock-k8s syncs dune.world_partition from that file
#   6. Set up the UE5 Saved dir, admin config files and director_config.ini
#
# Env vars (passed on the stage command line, saved to runtime/amp.env):
#   DUNE_JWT              Funcom self-host service token (JWT)
#   DUNE_WORLD_TITLE      server browser name
#   DUNE_REGION           "Europe Test" / "North America Test"
#   DUNE_BIND_IP          bind address ($ApplicationIPBinding)
#   DUNE_EXTERNAL_IP      address advertised to FLS
# Optional:
#   DUNE_WORLD_NAME_OVERRIDE  Funcom-issued WorldName to use instead of generating one

export SOURCE="prestart"
SKIP_AMPENV_SOURCE=1 source "$(dirname "$(readlink -f "$0")")/lib.sh" "$@"

# Clear stale pid files so console.sh never signals a reused PID.
purge_pids 2>/dev/null || rm -f "$RUNTIME/pids/"*.pid 2>/dev/null || true

# AMP doesn't pass App.EnvironmentVariables to PreStartStages, so the stage
# passes them on its command line. Save them to runtime/amp.env for the
# later stages (sourced by lib.sh).
mkdir -p "$RUNTIME"

# Drop characters that break the shell quoting around these values:
#   `   command substitution in start-*.sh args like -ServerName="$DUNE_WORLD_TITLE"
#   |   would form a pipeline if a value is ever eval'd
#   '   AMP substitutes '{{Var}}' unescaped, so a quote breaks the stage command
sanitise_shell_value() {
  local v="$1"
  v="${v//\`/}"
  v="${v//|/}"
  v="${v//\'/}"
  printf '%s' "$v"
}

{
  for v in DUNE_JWT DUNE_WORLD_TITLE DUNE_REGION DUNE_WORLD_NAME_OVERRIDE \
           DUNE_HOST_DC_ID DUNE_RELEASE_VERSION \
           DUNE_BIND_IP DUNE_EXTERNAL_IP \
           DUNE_MQ_GAME_PORT DUNE_MQ_GAME_MGMT_PORT \
           K8S_POOL_GAME_PORT_BASE DUNE_MQ_START_TIMEOUT; do
    raw="${!v:-}"
    clean=$(sanitise_shell_value "$raw")
    # %q so values with spaces round-trip
    printf '%s=%q\n' "$v" "$clean"
  done
} > "$RUNTIME/amp.env"
chmod 0600 "$RUNTIME/amp.env"

# Must run before any config with a port in it is rendered.
allocate_internal_ports

# PTC build uses the beta FLS environment, production uses retail. Same
# setting that picks the Steam app, so the two always match.
case "${DUNE_RELEASE_VERSION:-}" in
  3104830) DUNE_FLS_ENV=beta ;;
  *)       DUNE_FLS_ENV=retail ;;
esac
printf 'DUNE_FLS_ENV=%q\n' "$DUNE_FLS_ENV" >> "$RUNTIME/amp.env"

log "Running pre-start setup..."
log "  Bind IP:      $DUNE_BIND_IP"
log "  External IP:  $DUNE_EXTERNAL_IP"
log "  World title:  ${DUNE_WORLD_TITLE:-<unset>}"
log "  Region:       ${DUNE_REGION:-<unset>}"

[ -n "${DUNE_JWT:-}" ] || die "Self-Host Service Token not set - paste your Funcom token into the AMP config"
[ -d "$EXTRACTED/postgres" ] || die "extracted prerequisites missing - run the Update step first"

# --------------------------------------------------------------------------
# 1. World identity
# --------------------------------------------------------------------------
log "Verifying world identity..."

# JWT payload is base64url: pad, convert to standard base64, decode
PAYLOAD=$(awk -F. '{print $2}' <<< "$DUNE_JWT")
while [ $((${#PAYLOAD} % 4)) -ne 0 ]; do PAYLOAD="${PAYLOAD}="; done
PAYLOAD_STD=$(printf '%s' "$PAYLOAD" | tr '_-' '/+')
DECODED=$(printf '%s' "$PAYLOAD_STD" | base64 -d 2>/dev/null || true)
HOST_ID=$(printf '%s' "$DECODED" | jq -r '.HostId // empty' 2>/dev/null || true)
[ -n "$HOST_ID" ] || die "couldn't decode HostId from JWT - is the token valid?"
log "  HostId: $HOST_ID"

WN_FILE="$STATE/world-name"
FIRST_BIND=0
if [ -n "${DUNE_WORLD_NAME_OVERRIDE:-}" ]; then
  # Override always wins: rebinds to an existing FLS WorldName, e.g. after
  # losing state or to keep the legacy `-tczine` name.
  printf '%s' "$DUNE_WORLD_NAME_OVERRIDE" > "$WN_FILE"
elif [ ! -f "$WN_FILE" ]; then
  # Same format as Funcom's setup/world.sh: sh-<hostid>-<6 lowercase letters>.
  # FLS keys characters by the full WorldName, so it is generated once and
  # never changed; the override is the only way to rebind.
  FIRST_BIND=1
  # Pure bash: AMP (.NET) ignores SIGPIPE and children inherit that, so a
  # `tr </dev/urandom | head` pipeline never exits.
  _wn_alpha=abcdefghijklmnopqrstuvwxyz
  SUFFIX=
  for _ in 1 2 3 4 5 6; do SUFFIX+="${_wn_alpha:RANDOM%26:1}"; done
  WORLD_NAME="sh-$(echo "$HOST_ID" | tr 'A-Z' 'a-z')-$SUFFIX"
  echo "$WORLD_NAME" > "$WN_FILE"
fi
WORLD_NAME=$(cat "$WN_FILE")
export DUNE_WORLD_NAME="$WORLD_NAME"

if [ "$FIRST_BIND" = 1 ]; then
  log ""
  log "=========================================================================="
  log "FIRST-START FLS BINDING - RECORD THIS VALUE NOW"
  log ""
  log "  WorldName: $WORLD_NAME"
  log ""
  log "Funcom PERMANENTLY binds this name to your Self-Host Service Token on"
  log "first registration.  Save it somewhere durable (outside this server)."
  log "If you ever redeploy without a backup, paste it into the FLS World Name"
  log "(override) field in the AMP config to reclaim the same FLS slot."
  log "=========================================================================="
  log ""
else
  log "  WorldName: $WORLD_NAME"
fi

# RMQ HTTP-token auth secret
RMQ_SEC_FILE="$STATE/rmq-secret"
if [ ! -f "$RMQ_SEC_FILE" ]; then
  umask 077
  openssl rand -base64 64 | tr -d '\n' > "$RMQ_SEC_FILE"
fi
RMQ_SEC=$(cat "$RMQ_SEC_FILE")
export DUNE_RMQ_SEC="$RMQ_SEC"

# Token the UE5 servers check on ServiceBroadcast/DuneServerCommands
# messages. FLS doesn't supply one for self-host, so generate it here to
# allow server commands (announce). start-ue5.sh passes it to UE5.
SVC_CMD_FILE="$STATE/svc-cmd-token"
if [ ! -f "$SVC_CMD_FILE" ]; then
  umask 077
  openssl rand -hex 16 | tr -d '\n' > "$SVC_CMD_FILE"
fi
export DUNE_SVC_CMD_TOKEN="$(cat "$SVC_CMD_FILE")"

# --------------------------------------------------------------------------
# 2. Self-signed RMQ TLS cert
# --------------------------------------------------------------------------
CERTDIR="$STATE/rmq-certs"
if [ ! -f "$CERTDIR/cert.pem" ] || [ ! -f "$CERTDIR/key.pem" ]; then
  log "Generating self-signed TLS certificate..."
  mkdir -p "$CERTDIR"
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -keyout "$CERTDIR/key.pem" -out "$CERTDIR/cert.pem" \
    -subj "/CN=$DUNE_EXTERNAL_IP" \
    -addext "subjectAltName=IP:$DUNE_EXTERNAL_IP,IP:$DUNE_BIND_IP,IP:127.0.0.1,DNS:localhost" 2>/dev/null
  cp "$CERTDIR/cert.pem" "$CERTDIR/cacert.pem"
  chmod 0644 "$CERTDIR"/*.pem
fi

# --------------------------------------------------------------------------
# 3. Render runtime config files
# --------------------------------------------------------------------------
log "Rendering runtime configuration..."

mkdir -p "$RUNTIME/mq-admin" "$RUNTIME/mq-game"

# mq-admin: internal only, every listener on loopback. Auth via text-router.
cat > "$RUNTIME/mq-admin/rabbitmq.conf" <<EOF
auth_backends.1 = cache
auth_cache.cache_ttl = 5000
auth_cache.cached_backend = http
auth_http.http_method   = post
auth_http.user_path     = http://127.0.0.1:$DUNE_TEXT_ROUTER_PORT/v0/auth/user
auth_http.vhost_path    = http://127.0.0.1:$DUNE_TEXT_ROUTER_PORT/v0/auth/vhost
auth_http.resource_path = http://127.0.0.1:$DUNE_TEXT_ROUTER_PORT/v0/auth/resource
auth_http.topic_path    = http://127.0.0.1:$DUNE_TEXT_ROUTER_PORT/v0/auth/topic

# Internal-only HTTP listeners
management.tcp.ip   = 127.0.0.1
management.tcp.port = $DUNE_MQ_ADMIN_MGMT_PORT
prometheus.tcp.ip   = 127.0.0.1
prometheus.tcp.port = $DUNE_MQ_ADMIN_PROM_PORT
EOF

# mq-game: AMQPS on the public bind IP
cat > "$RUNTIME/mq-game/rabbitmq.conf" <<EOF
auth_backends.1 = cache
auth_cache.cache_ttl = 5000
auth_cache.cached_backend = http
auth_http.http_method   = post
auth_http.user_path     = http://127.0.0.1:$DUNE_TEXT_ROUTER_PORT/v0/auth/user
auth_http.vhost_path    = http://127.0.0.1:$DUNE_TEXT_ROUTER_PORT/v0/auth/vhost
auth_http.resource_path = http://127.0.0.1:$DUNE_TEXT_ROUTER_PORT/v0/auth/resource
auth_http.topic_path    = http://127.0.0.1:$DUNE_TEXT_ROUTER_PORT/v0/auth/topic

listeners.tcp = none
listeners.ssl.default = $DUNE_BIND_IP:$DUNE_MQ_GAME_PORT
ssl_options.cacertfile = $CERTDIR/cacert.pem
ssl_options.certfile   = $CERTDIR/cert.pem
ssl_options.keyfile    = $CERTDIR/key.pem
ssl_options.verify     = verify_none

management.tcp.ip   = $DUNE_BIND_IP
management.tcp.port = $DUNE_MQ_GAME_MGMT_PORT
prometheus.tcp.ip   = 127.0.0.1
prometheus.tcp.port = $DUNE_MQ_GAME_PROM_PORT
EOF

# Postgres extras, pulled in by include_if_exists
cat > "$RUNTIME/postgres.conf" <<EOF
idle_in_transaction_session_timeout = '60s'
shared_preload_libraries = 'pg_stat_statements'
pg_stat_statements.track = all
pg_stat_statements.max = 10000
track_activity_query_size = 2048
EOF

# --------------------------------------------------------------------------
# 4. Postgres data dir, initdb on first run
# --------------------------------------------------------------------------
PGDATA="$STATE/pg/data"
mkdir -p "$PGDATA"
chmod 0700 "$PGDATA"

if [ ! -f "$PGDATA/PG_VERSION" ]; then
  log "Initialising database (first run). This may take a minute without visible activity."
  env -i HOME=/tmp LC_ALL=C \
    LD_LIBRARY_PATH=$(ldlib postgres) \
    ICU_DATA=$(icu_dir postgres) \
    "$EXTRACTED/postgres/usr/local/bin/initdb" \
      -D "$PGDATA" -U postgres \
      --auth-host=scram-sha-256 --auth-local=trust \
      -E UTF8 --locale=C 2>&1 | tail -10

  cat >> "$PGDATA/postgresql.conf" <<EOF
listen_addresses = '127.0.0.1'
port = $DUNE_PG_PORT
unix_socket_directories = '$RUNTIME/postgresql'
include_if_exists = '$RUNTIME/postgres.conf'
EOF

  cat > "$PGDATA/pg_hba.conf" <<'EOF'
local   all   all                trust
host    all   all   127.0.0.1/32 trust
host    all   all   ::1/128      trust
EOF
fi

# The port can change between starts; the include comes after the
# "port =" line in postgresql.conf, so this value wins.
printf 'port = %s\n' "$DUNE_PG_PORT" > "$RUNTIME/postgres.conf"

# --------------------------------------------------------------------------
# 5. Schema load on first run (pg is stopped again in step 7 so
# start-pg.sh can own it)
# --------------------------------------------------------------------------
SCHEMA_MARKER="$STATE/schema-loaded"
if [ ! -f "$SCHEMA_MARKER" ]; then
  log "Loading database schema (first run). This may take several minutes without visible activity."
  PG_BIN="$EXTRACTED/postgres/usr/local/bin"
  PG_ENV="LD_LIBRARY_PATH=$(ldlib postgres) ICU_DATA=$(icu_dir postgres)"

  env -i HOME=/tmp LC_ALL=C $PG_ENV \
    "$PG_BIN/pg_ctl" -D "$PGDATA" -l "$LOGS/pg-init.log" -w -t 30 start \
    || { tail -20 "$LOGS/pg-init.log"; die "Postgres failed to start during schema load"; }

  # Stop pg even if a later step fails
  trap 'env -i HOME=/tmp LC_ALL=C '"$PG_ENV"' '"$PG_BIN"'/pg_ctl -D '"$PGDATA"' -w -t 30 stop -m fast >/dev/null 2>&1 || true' EXIT

  for i in $(seq 1 30); do
    env -i HOME=/tmp LC_ALL=C $PG_ENV "$PG_BIN/pg_isready" -h 127.0.0.1 -p "$DUNE_PG_PORT" >/dev/null 2>&1 && break
    sleep 1
  done

  # resetdb creates databases but not roles, so the `dune` role must exist first.
  USER_EXISTS=$(env -i HOME=/tmp LC_ALL=C $PG_ENV \
    "$PG_BIN/psql" -h 127.0.0.1 -p "$DUNE_PG_PORT" -U postgres -d postgres -tA \
    -c "SELECT 1 FROM pg_roles WHERE rolname='dune'" 2>/dev/null || true)
  if [ -z "$USER_EXISTS" ]; then
    log "  creating role 'dune'..."
    env -i HOME=/tmp LC_ALL=C $PG_ENV \
      "$PG_BIN/psql" -h 127.0.0.1 -p "$DUNE_PG_PORT" -U postgres -d postgres \
      -c "CREATE USER dune WITH PASSWORD 'dune' NOCREATEDB NOCREATEROLE" >/dev/null
  fi

  log "  invoking resetdb (loads schema via ToolsDB)..."
  ( cd "$EXTRACTED/db-utils/root/PSQL" && \
    LD_LIBRARY_PATH=$(ldlib db-utils) PYTHONPATH=. \
    "$EXTRACTED/db-utils/usr/local/bin/python3.12" resetdb.py \
      --local-as-remote --no-backup --unattended \
      --host 127.0.0.1:$DUNE_PG_PORT \
      --project-database dune --project-user dune --project-password dune \
      --admin-user postgres --admin-password '' \
      --schema-path "$EXTRACTED/game-server/home/dune/server/DuneSandbox/Database" \
      2>&1 | tail -20 ) || die "Database schema load failed - see output above"

  # The world_partition trigger calls create_event_log_partition_table
  # unqualified, so it needs dune on the search_path.
  env -i HOME=/tmp LC_ALL=C $PG_ENV \
    "$PG_BIN/psql" -h 127.0.0.1 -p "$DUNE_PG_PORT" -U postgres -d dune <<'SQL' >/dev/null
ALTER DATABASE dune SET search_path TO dune,public;
ALTER ROLE dune SET search_path TO dune,public;
SQL

  touch "$SCHEMA_MARKER"
  log "Database schema loaded: success."
fi

# --------------------------------------------------------------------------
# 6. Add update_maps.sh maps to world-template.yaml (needs pg for ids)
# --------------------------------------------------------------------------
PG_RUN_ENV="LD_LIBRARY_PATH=$(ldlib postgres) ICU_DATA=$(icu_dir postgres)"
PG_BIN="$EXTRACTED/postgres/usr/local/bin"

# Start pg if step 5 was skipped.
env -i HOME=/tmp LC_ALL=C $PG_RUN_ENV \
  "$PG_BIN/pg_isready" -h 127.0.0.1 -p "$DUNE_PG_PORT" >/dev/null 2>&1 || \
  env -i HOME=/tmp LC_ALL=C $PG_RUN_ENV \
    "$PG_BIN/pg_ctl" -D "$PGDATA" -l "$LOGS/pg-init.log" -w -t 30 start >/dev/null 2>&1 || true

# mock-k8s syncs world_partition from world-template.yaml each start, but
# some maps are only added by Funcom's update_maps.sh (PolarCap_1,
# CB_Dungeon_TheFacility, CB_Halloween_Event_Shipwreck_01). Apply that to
# the yaml first, keeping any partition id the database already has.
WT_FILE="$DEPOT/scripts/setup/templates/world-template.yaml"
UM_FILE="$DEPOT/scripts/setup/update_maps.sh"
if [ -f "$WT_FILE" ] && [ -f "$UM_FILE" ]; then
  env -i HOME=/tmp LC_ALL=C $PG_RUN_ENV \
    "$PG_BIN/psql" -h 127.0.0.1 -p "$DUNE_PG_PORT" -U postgres -d dune -tA \
    -c "SELECT map || '|' || partition_id FROM dune.world_partition" \
    > "$RUNTIME/world-partition-ids.txt" 2>/dev/null || : > "$RUNTIME/world-partition-ids.txt"
  if msg=$(LD_LIBRARY_PATH=$(ldlib db-utils) "$EXTRACTED/db-utils/usr/local/bin/python3.12" \
             "$SCRIPTS/world-template-maps.py" "$UM_FILE" "$WT_FILE" \
             "$RUNTIME/world-partition-ids.txt" 2>&1); then
    log "  world-template.yaml: $msg"
  else
    warn "world-template.yaml map migration failed (using it as shipped): $msg"
  fi
fi

# --------------------------------------------------------------------------
# 7. Stop pg; start-pg.sh runs the long-lived instance
# --------------------------------------------------------------------------
env -i HOME=/tmp LC_ALL=C \
  LD_LIBRARY_PATH=$(ldlib postgres) ICU_DATA=$(icu_dir postgres) \
  "$EXTRACTED/postgres/usr/local/bin/pg_ctl" -D "$PGDATA" -w -t 30 stop -m fast \
  >/dev/null 2>&1 || true
trap - EXIT

# --------------------------------------------------------------------------
# 8. Link the game's Saved dir to $STATE/ue5-saved so it persists
# --------------------------------------------------------------------------
mkdir -p "$STATE/ue5-saved"
SAVED_TARGET="$EXTRACTED/game-server/home/dune/server/DuneSandbox/Saved"
mkdir -p "$(dirname "$SAVED_TARGET")"
rm -rf "$SAVED_TARGET"
ln -sfn "$STATE/ue5-saved" "$SAVED_TARGET"

# --------------------------------------------------------------------------
# 9. Admin-editable config files
#
# Seed the User*.ini files from the depot's scripts/setup/config/ into
# Saved/UserSettings/, where UE5 reads them, and director_config.ini
# (per-map caps, transfer rules, instancing modes) into state/.
# --------------------------------------------------------------------------
USERSETTINGS="$STATE/ue5-saved/UserSettings"
mkdir -p "$USERSETTINGS"

for f in UserEngine.ini UserGame.ini UserServerCustomSettings.ini; do
  if [ ! -f "$USERSETTINGS/$f" ] && [ -f "$DEPOT/scripts/setup/config/$f" ]; then
    cp "$DEPOT/scripts/setup/config/$f" "$USERSETTINGS/$f"
    log "  seeded admin file: UserSettings/$f"
  fi
done

# UE5 started without UserServerCustomSettings.ini writes a defaults
# snapshot to Saved/Config/LinuxServer/ServerCustomSettings.ini that
# outranks UserSettings/. Saved/ persists here (Funcom's pods don't), so a
# leftover snapshot would hide admin edits. Move it aside; start-ue5.sh
# does the same per launch.
_cs_snap="$STATE/ue5-saved/Config/LinuxServer/ServerCustomSettings.ini"
if [ -f "$_cs_snap" ] && [ -f "$USERSETTINGS/UserServerCustomSettings.ini" ]; then
  mv -f "$_cs_snap" "$STATE/ue5-saved/ServerCustomSettings.defaults-snapshot.bak"
  log "  set aside stale ServerCustomSettings.ini defaults snapshot (UserServerCustomSettings.ini now applies)"
fi
unset _cs_snap

# Director reads director_config.ini only from its workdir (not
# ASPNETCORE_CONTENTROOT), and the effective config is written there below.
# If the file differs from the last write (.live), install.sh just
# extracted it: keep it as Funcom's copy (.funcom).
DIR_LIVE="$EXTRACTED/director/Tools/Battlegroups/Director/BattlegroupDirector/director_config.ini"
DIR_TPL="$DIR_LIVE.funcom"
DIR_LAST="$STATE/.director_config.ini.live"
if [ -f "$DIR_LIVE" ] && ! cmp -s "$DIR_LIVE" "$DIR_LAST"; then
  cp -p "$DIR_LIVE" "$DIR_TPL"
fi
DIR_PRISTINE="$STATE/.director_config.ini.shipped"
# The admin copy is seeded once, so new maps in a game update would lack
# InstancingModes and be rejected. When Funcom's file changes, merge it
# into the admin copy, keeping admin edits.
if [ -f "$STATE/director_config.ini" ] && [ -f "$DIR_TPL" ] && \
   ! cmp -s "$DIR_TPL" "$DIR_PRISTINE" 2>/dev/null; then
  cp -p "$STATE/director_config.ini" "$STATE/director_config.ini.bak-$(date +%Y%m%d%H%M%S)"
  if msg=$(LD_LIBRARY_PATH=$(ldlib db-utils) "$EXTRACTED/db-utils/usr/local/bin/python3.12" \
             "$SCRIPTS/ini-merge.py" "$DIR_TPL" "$STATE/director_config.ini" "$DIR_PRISTINE" 2>&1); then
    log "  director_config.ini: $msg"
  else
    warn "director_config.ini merge failed (keeping admin copy as-is): $msg"
  fi
fi
if [ ! -f "$STATE/director_config.ini" ]; then
  if [ -f "$DIR_TPL" ]; then
    cp "$DIR_TPL" "$STATE/director_config.ini"
    cp "$DIR_TPL" "$DIR_PRISTINE"
    # Funcom ships level=debug; seed with info to cut log spam.
    sed -i 's/^level=debug\b/level=info/' "$STATE/director_config.ini"
    log "  seeded admin file: director_config.ini (logging: info)"
  fi
fi

# AMP's metaconfig points at the state files directly, not symlinks in
# server/: AMP saves with temp+rename, which replaces a symlink with a
# regular file that relinking here would then discard. Remove old links.
BASEDIR="$BASE/server"
for stale in UserEngine.ini UserGame.ini director_config.ini; do
  [ -L "$BASEDIR/$stale" ] && rm -f "$BASEDIR/$stale"
done

# AMP needs the file to exist to merge settings into it. Defaults match
# mock-k8s's built-ins.
if [ ! -f "$STATE/ondemand.ini" ]; then
  cat > "$STATE/ondemand.ini" <<'ONDEMAND_SEED'
; On-Demand Instancing - consumed by mock-k8s for the dynamic server pool.
MaxConcurrentInstances=8
AutomaticStopDuration=10m
AlwaysWarmMaps=Survival_1,Overmap
ONDEMAND_SEED
  log "  seeded admin file: ondemand.ini"
fi

# Director never starts Overmap (SingleServer) or Survival_1 (Dimension): travel
# there answers P83 (code 17) at once unless the server is already running.
_warm=$(sed -n 's/^AlwaysWarmMaps=//p' "$STATE/ondemand.ini" | tr -d '\r ')
_new=$_warm
for _m in Survival_1 Overmap; do
  case ",$_new," in *",$_m,"*) ;; *) _new="${_new:+$_new,}$_m" ;; esac
done
if [ "$_new" != "$_warm" ]; then
  if grep -q '^AlwaysWarmMaps=' "$STATE/ondemand.ini"; then
    sed -i "s/^AlwaysWarmMaps=.*/AlwaysWarmMaps=$_new/" "$STATE/ondemand.ini"
  else
    printf 'AlwaysWarmMaps=%s\n' "$_new" >> "$STATE/ondemand.ini"
  fi
  warn "Always-warm maps must include Survival_1 and Overmap (the director can't start them on demand); using: $_new"
fi
unset _warm _new _m

# Effective director config, rebuilt each start in the director's workdir:
# admin copy + templates/director.ini overlay (Funcom's update_maps.sh keys,
# e.g. hub MinServers=0) + the fixes below.
mkdir -p "$RUNTIME/director-conf.d"  # ASPNETCORE_CONTENTROOT must exist
if [ -f "$STATE/director_config.ini" ]; then
  cp -f "$STATE/director_config.ini" "$DIR_LIVE"
  if [ -f "$TEMPLATES/director.ini" ]; then
    if msg=$(LD_LIBRARY_PATH=$(ldlib db-utils) "$EXTRACTED/db-utils/usr/local/bin/python3.12" \
               "$SCRIPTS/ini-merge.py" --overlay "$DIR_LIVE" "$TEMPLATES/director.ini" 2>&1); then
      log "  director_config.ini: $msg"
    else
      warn "director.ini overlay failed: $msg"
    fi
  fi
fi

# Funcom's director config is missing CB_Overland_S_08 and
# CB_Dungeon_ThePit. Director rejects travel with "Found unrecognized map"
# unless the map has both a [ <map> ] section and a <map>=<mode> line under
# [ InstancingModes ]. Idempotent; new lines end in \r since the file is CRLF.
_dune_inject_missing_map() {
  local f=$1 map=$2 mode=$3
  [ -f "$f" ] || return 0
  if ! grep -q "^\[ ${map} \]" "$f"; then
    printf '\n[ %s ]\r\nNumExtraServers = 0\r\n' "$map" >> "$f"
    log "  director.ini: injected missing map section [ $map ] ($(basename "$f"))"
  fi
  # Insert at the end of the [ InstancingModes ] section, not at EOF.
  if ! grep -qE "^${map}=" "$f"; then
    awk -v map="$map" -v mode="$mode" '
      BEGIN{im=0; inserted=0}
      /^\[ InstancingModes \]/ {print; im=1; next}
      im==1 && /^\[/ && inserted==0 {printf "%s=%s\r\n", map, mode; inserted=1; im=0}
      {print}
      END {if (im==1 && inserted==0) printf "%s=%s\r\n", map, mode}
    ' "$f" > "$f.tmp" && mv "$f.tmp" "$f" && chown amp:amp "$f" 2>/dev/null
    log "  director.ini: injected InstancingMode $map=$mode ($(basename "$f"))"
  fi
}
_dune_inject_missing_map "$DIR_LIVE" CB_Overland_S_08                ClassicalInstancing
_dune_inject_missing_map "$DIR_LIVE" CB_Dungeon_ThePit               ClassicalInstancing

# Maps with EnableAutomaticInstanceScaling=false (Lost Harvest DLC) are
# scaled by a separate controller on retail. Self-host has none, so players
# sit in PROVISIONING forever; enable normal scaling instead.
if [ -f "$DIR_LIVE" ] && grep -q '^EnableAutomaticInstanceScaling=false' "$DIR_LIVE"; then
  # No $ anchor: the file is CRLF.
  sed -i 's/^EnableAutomaticInstanceScaling=false/EnableAutomaticInstanceScaling=true/g' "$DIR_LIVE"
  log "  director.ini: enabled instance scaling on DLC maps ($(basename "$DIR_LIVE"))"
fi

# The director powers down idle ClassicalInstancing maps (Deep Desert, hubs)
# and mock-k8s never stops a warm map, so a warm one kept running but left
# the director's pool and travel to it queued forever. Keep those warm with
# MinServers=1, and hand mock-k8s an ondemand.ini without them: it reads
# $BASE/ondemand.ini before the AMP-owned state copy.
_mock_warm=""
for _m in $(sed -n 's/^AlwaysWarmMaps=//p' "$STATE/ondemand.ini" | tr -d '\r ' | tr ',' ' '); do
  if [ -f "$DIR_LIVE" ] && grep -q "^${_m}=ClassicalInstancing" "$DIR_LIVE"; then
    awk -v sec="[ $_m ]" '
      { line=$0; sub(/\r$/, "", line) }
      line==sec { print; ins=1; next }
      ins && line ~ /^MinServers *=/ { printf "MinServers=1\r\n"; done=1; next }
      ins && line ~ /^\[/ { if (!done) printf "MinServers=1\r\n"; done=1; ins=0 }
      { print }
      END { if (!done) printf (ins ? "" : "\r\n" sec "\r\n") "MinServers=1\r\n" }
    ' "$DIR_LIVE" > "$DIR_LIVE.tmp" && mv "$DIR_LIVE.tmp" "$DIR_LIVE"
    log "  director.ini: $_m kept warm by the director (MinServers=1)"
  else
    _mock_warm="${_mock_warm:+$_mock_warm,}$_m"
  fi
done
sed "s/^AlwaysWarmMaps=.*/AlwaysWarmMaps=$_mock_warm/" "$STATE/ondemand.ini" > "$BASE/ondemand.ini"
unset _m _mock_warm
[ -f "$DIR_LIVE" ] && cp -f "$DIR_LIVE" "$DIR_LAST"


# --------------------------------------------------------------------------
# 10. Append state/UserOverrides.ini to UserGame.ini
#
# For the [/Script/DuneSandbox.*] keys not in AMP's settings UI. Runs after
# AMP has written UserGame.ini, so the overrides win. The marker lines
# delimit the block so it is replaced, not duplicated, each start.
# --------------------------------------------------------------------------
STATE_UG="$STATE/ue5-saved/UserSettings/UserGame.ini"
OVERRIDES_INI="$STATE/UserOverrides.ini"
OVR_BEGIN="; >>>>> AMP: UserOverrides.ini appended below - do not edit past this line >>>>>"
OVR_END="; <<<<< AMP: end of UserOverrides.ini <<<<<"

if [ ! -f "$OVERRIDES_INI" ]; then
  cat > "$OVERRIDES_INI" <<'OVR_TEMPLATE'
; ============================================================================
; UserOverrides.ini  -  advanced dedicated-server gameplay overrides
;
; Everything in this file is appended verbatim to UserGame.ini on every
; server start, after AMP has written its managed settings. Use it for the
; large set of [/Script/DuneSandbox.*] tuning keys that are not surfaced in
; the AMP settings UI.
;
; The full list of available sections, keys and default values is in the
; game's own DuneSandbox/Config/DefaultGame.ini. Copy in only what you want
; to change, for example:
;
;   [/Script/DuneSandbox.SandwormSettings]
;   SomeKey=SomeValue
;
; Keys here take precedence over AMP-managed values. Changes apply on the
; next server restart.
; ============================================================================
OVR_TEMPLATE
  log "  seeded admin file: UserOverrides.ini"
fi

if [ -f "$STATE_UG" ]; then
  if grep -qF "$OVR_BEGIN" "$STATE_UG"; then
    awk -v b="$OVR_BEGIN" -v e="$OVR_END" \
      '$0==b{skip=1} !skip{print} skip&&$0==e{skip=0}' \
      "$STATE_UG" > "$STATE_UG.tmp" && mv "$STATE_UG.tmp" "$STATE_UG"
  fi
  {
    printf '%s\n' "$OVR_BEGIN"
    cat "$OVERRIDES_INI"
    printf '%s\n' "$OVR_END"
  } >> "$STATE_UG"
  log "  merged UserOverrides.ini into UserGame.ini"
fi

log "Pre-start setup: success."
