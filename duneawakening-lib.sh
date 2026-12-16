#!/bin/bash
# © 2026 CubeCoders Limited. All Rights Reserved.
#
# lib.sh: shared helpers sourced by every Dune Awakening script (layout,
# logging, env loading, PID files, port waits).
#
# Layout under $BASE ($1, or DUNE_BASE_DIR):
#   scripts/       these scripts
#   depot/         SteamCMD download
#   extracted/     OCI rootfs trees (postgres/, mq/, director/, ...)
#   server/state/  persistent data (pg/data, ue5-saved, certs, ports.env)
#   runtime/       regenerated each start (pids, conf, sockets)
#   logs/          per-service logs

set -eu             # no pipefail: `| head` / `| tail` SIGPIPE the producer and would abort

# --------------------------------------------------------------------------
# BASE layout
# --------------------------------------------------------------------------
BASE="${1:-${DUNE_BASE_DIR:-}}"
[ -n "$BASE" ] || { echo "lib.sh: BASE dir missing (arg1 or DUNE_BASE_DIR)"; exit 1; }
BASE="${BASE%/}"
export DUNE_BASE_DIR="$BASE"

SCRIPTS="$BASE/scripts"
DEPOT="$BASE/depot"
EXTRACTED="$BASE/extracted"
STATE="$BASE/server/state"
RUNTIME="$BASE/runtime"
# Fake ServiceAccount dir: mock-k8s writes it, the director reads it. AMP 3's read-only root can't hold the /var/run default.
export KUBERNETES_SERVICE_PATH="$RUNTIME/serviceaccount"
LOGS="$BASE/logs"
TEMPLATES="$SCRIPTS/templates"

mkdir -p "$STATE" "$RUNTIME/pids" "$RUNTIME/postgresql" "$LOGS" 2>/dev/null || true

# --------------------------------------------------------------------------
# Logging
# --------------------------------------------------------------------------
# SOURCE is the [source] log tag; callers set it before sourcing.
: "${SOURCE:=amp}"
log()  { printf '[%s] [INFO] %s\n'  "$SOURCE" "$*"; }
warn() { printf '[%s] [WARN] %s\n'  "$SOURCE" "$*" >&2; }
die()  { printf '[%s] [ERROR] %s\n' "$SOURCE" "$*" >&2; exit 1; }

# --------------------------------------------------------------------------
# Per-service rootfs paths + LD_LIBRARY_PATH builder
# --------------------------------------------------------------------------
rootfs()  { echo "$EXTRACTED/$1"; }
ldlib()   { local r; r=$(rootfs "$1"); echo "$r/lib:$r/usr/lib:$r/usr/local/lib"; }
ldlib_mq() { echo "$(ldlib mq):$EXTRACTED/mq/opt/openssl/lib"; }
icu_dir() {
  # ICU data dir version varies by image (74.1 or 74.2)
  local r; r=$(rootfs "$1")
  local d; d=$(find "$r/usr/share/icu" -maxdepth 1 -mindepth 1 -type d 2>/dev/null | head -1)
  echo "${d:-$r/usr/share/icu/74.2}"
}

# --------------------------------------------------------------------------
# PID files (start scripts write, console.sh reads on shutdown)
# --------------------------------------------------------------------------
pid_file() { echo "$RUNTIME/pids/$1.pid"; }

write_pid() {
  local name=$1 pid=$2
  echo "$pid" > "$(pid_file "$name")"
}

read_pid() {
  local f; f=$(pid_file "$1") pid=""
  [ -f "$f" ] && pid=$(cat "$f" 2>/dev/null)
  # Empty, non-numeric or dead PID returns empty.
  case "$pid" in ''|*[!0-9]*) echo ""; return ;; esac
  kill -0 "$pid" 2>/dev/null && echo "$pid" || echo ""
}

is_running() {
  local pid; pid=$(read_pid "$1")
  [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null
}

# --------------------------------------------------------------------------
# launch_bg <name> <log_file> -- <cmd...>
# Runs cmd in its own session, logs stdout+stderr, records the PID.
# --------------------------------------------------------------------------
launch_bg() {
  local name=$1 logf=$2; shift 2
  [ "$1" = "--" ] && shift
  log "starting $name"
  # $! would be the short-lived setsid wrapper. The inner bash writes its
  # own $$ (session leader, PID == PGID) and execs, so the PID stays valid.
  local pidf; pidf=$(pid_file "$name")
  setsid bash -c 'echo $$ > "$1"; shift; exec "$@"' _ "$pidf" "$@" \
      >>"$logf" 2>&1 < /dev/null &
  disown
}

# Clears stale pid files so shutdown never signals a reused PID.
# prestart.sh calls this before any launch_bg.
purge_pids() {
  mkdir -p "$RUNTIME/pids"
  rm -f "$RUNTIME/pids/"*.pid 2>/dev/null || true
}

# --------------------------------------------------------------------------
# wait_for_port <host> <port> [timeout_sec]
# --------------------------------------------------------------------------
wait_for_port() {
  local host=$1 port=$2 timeout=${3:-60}
  local i=0
  while (( i < timeout )); do
    if (echo > /dev/tcp/$host/$port) 2>/dev/null; then return 0; fi
    sleep 1; i=$((i+1))
  done
  return 1
}

# --------------------------------------------------------------------------
# wait_for_udp_bind <name> <port> [timeout_sec]
# UDP can't be probed by connecting, so poll /proc/net/udp{,6} for the port
# while the service PID is alive.
# --------------------------------------------------------------------------
wait_for_udp_bind() {
  local name=$1 port=$2 timeout=${3:-120}
  local hex_port; hex_port=$(printf '%04X' "$port")
  # Read the pid inside the loop: launch_bg returns before the pidfile is
  # written, and under load (mock-k8s warming several maps) that gap spans
  # several iterations. Reading once would time out and kill a healthy UE5.
  local i=0 pid=""
  while (( i < timeout )); do
    [ -z "$pid" ] && pid=$(read_pid "$name")
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null \
       && grep -qE ":$hex_port " /proc/net/udp /proc/net/udp6 2>/dev/null; then
      return 0
    fi
    sleep 1; i=$((i+1))
  done
  return 1
}

# --------------------------------------------------------------------------
# psql as postgres superuser with the image's ICU_DATA + LD_LIBRARY_PATH
# --------------------------------------------------------------------------
PSQL_BIN="$EXTRACTED/postgres/usr/local/bin/psql"

pg_env() {
  echo "LD_LIBRARY_PATH=$(ldlib postgres) ICU_DATA=$(icu_dir postgres)"
}

psql_super() {
  env -i HOME=/tmp LC_ALL=C $(pg_env) \
    "$PSQL_BIN" -h "${PGHOST:-127.0.0.1}" -p "${PGPORT:-$DUNE_PG_PORT}" -U postgres -d "${1:-postgres}" -tA "${@:2}"
}

# --------------------------------------------------------------------------
# Use these rather than DUNE_LAN_IP / DUNE_PUBLIC_IP.
# DUNE_BIND_IP      address services bind to (AMP ApplicationIPBinding)
# DUNE_EXTERNAL_IP  address advertised to FLS (AMP ExternalIP or override)
# --------------------------------------------------------------------------
: "${DUNE_BIND_IP:=127.0.0.1}"
: "${DUNE_EXTERNAL_IP:=$DUNE_BIND_IP}"
# AMP 3's $ExternalIP can be a hostname; the TLS cert, FLS and UE5 need an IPv4.
if [[ ! "$DUNE_EXTERNAL_IP" =~ ^[0-9]+(\.[0-9]+){3}$ ]]; then
  _ip=$(getent ahostsv4 "$DUNE_EXTERNAL_IP" 2>/dev/null | awk 'NR==1{print $1}')
  [ -n "$_ip" ] || die "External IP '$DUNE_EXTERNAL_IP' is not an IPv4 address and doesn't resolve to one"
  DUNE_EXTERNAL_IP=$_ip
fi
export DUNE_BIND_IP DUNE_EXTERNAL_IP

# Internal ports are per instance because services share the host network,
# so a second instance would collide on fixed ports. prestart.sh writes
# ports.env via allocate_internal_ports; later stages load it here.
if [ -f "$STATE/ports.env" ]; then
  # shellcheck disable=SC1091
  set -a; source "$STATE/ports.env"; set +a
fi

# Defaults. AMP-managed ports (game UDP pool, RMQ game AMQPS + HTTP) come
# from amp.env below, the rest from ports.env.
: "${DUNE_PG_PORT:=15432}"
: "${DUNE_MQ_ADMIN_PORT:=5672}"
: "${DUNE_MQ_ADMIN_MGMT_PORT:=15672}"
: "${DUNE_MQ_GAME_PORT:=5673}"
: "${DUNE_MQ_GAME_MGMT_PORT:=15673}"
: "${DUNE_MQ_GAME_PROM_PORT:=15693}"
: "${DUNE_TEXT_ROUTER_PORT:=5059}"
: "${DUNE_DIRECTOR_PORT:=11717}"
: "${DUNE_GATEWAY_PORT:=8080}"
: "${DUNE_MQ_ADMIN_PROM_PORT:=15692}"
: "${DUNE_MQ_ADMIN_DIST_PORT:=25672}"
: "${DUNE_MQ_GAME_DIST_PORT:=25673}"
: "${DUNE_EPMD_PORT:=4369}"
: "${K8S_MOCK_PORT:=6443}"
: "${K8S_POOL_IGW_PORT_BASE:=7950}"
: "${K8S_POOL_SIZE:=25}"

export DUNE_PG_PORT DUNE_MQ_ADMIN_PORT DUNE_MQ_ADMIN_MGMT_PORT \
       DUNE_MQ_GAME_PORT DUNE_MQ_GAME_MGMT_PORT DUNE_MQ_GAME_PROM_PORT \
       DUNE_TEXT_ROUTER_PORT DUNE_DIRECTOR_PORT DUNE_GATEWAY_PORT \
       DUNE_MQ_ADMIN_PROM_PORT DUNE_MQ_ADMIN_DIST_PORT DUNE_MQ_GAME_DIST_PORT \
       DUNE_EPMD_PORT K8S_MOCK_PORT K8S_POOL_IGW_PORT_BASE K8S_POOL_SIZE

# --------------------------------------------------------------------------
# allocate_internal_ports: pick a free host port per internal service and
# write $STATE/ports.env. prestart.sh calls it before any service starts, so
# every listener in /proc/net belongs to something else. Per port: previous
# value if free, else the default, else default + n*100. The IGW pool needs
# a whole free block.
# --------------------------------------------------------------------------
_dune_busy_ports() {
  # TCP LISTEN (0A) and bound UDP (07), v4 + v6. Pure bash since awk may
  # not be gawk (no strtonum).
  local f sl loc rem st rest
  for f in /proc/net/tcp /proc/net/tcp6 /proc/net/udp /proc/net/udp6; do
    [ -r "$f" ] || continue
    while read -r sl loc rem st rest; do
      case "$f:$st" in
        */tcp*:0A|*/udp*:07) echo $((16#${loc##*:})) ;;
      esac
    done < <(tail -n +2 "$f")
  done | sort -un
}

allocate_internal_ports() {
  local busy taken="" out="" var def cur p i n ok size
  busy=" $(_dune_busy_ports | tr '\n' ' ') "
  # AMP-assigned ports are free now but reserved for this instance.
  for p in "${DUNE_MQ_GAME_PORT:-}" "${DUNE_MQ_GAME_MGMT_PORT:-}"; do
    [ -n "$p" ] && taken="$taken $p "
  done
  _free() { case "$busy$taken" in *" $1 "*) return 1;; esac; [ "$1" -lt 65536 ]; }
  for spec in DUNE_PG_PORT:15432 DUNE_MQ_ADMIN_PORT:5672 DUNE_MQ_ADMIN_MGMT_PORT:15672 \
              DUNE_MQ_ADMIN_PROM_PORT:15692 DUNE_MQ_GAME_PROM_PORT:15693 \
              DUNE_MQ_ADMIN_DIST_PORT:25672 DUNE_MQ_GAME_DIST_PORT:25673 \
              DUNE_EPMD_PORT:4369 DUNE_TEXT_ROUTER_PORT:5059 DUNE_DIRECTOR_PORT:11717 \
              DUNE_GATEWAY_PORT:8080 K8S_MOCK_PORT:6443; do
    var=${spec%%:*}; def=${spec#*:}; cur=${!var:-$def}
    p=""
    for cand in "$cur" "$def"; do _free "$cand" && { p=$cand; break; }; done
    if [ -z "$p" ]; then
      for i in $(seq 1 50); do _free $((def + i*100)) && { p=$((def + i*100)); break; }; done
    fi
    [ -n "$p" ] || die "no free port found for $var (default $def)"
    [ "$p" != "$def" ] && log "  port $var: $def is in use on this host, using $p"
    taken="$taken $p "; out="$out$var=$p"$'\n'
    printf -v "$var" '%s' "$p"; export "$var"
  done
  size=${K8S_POOL_SIZE:-25}
  p=""
  for cand in "${K8S_POOL_IGW_PORT_BASE:-7950}" 7950 $(seq 8050 100 12950); do
    ok=1
    for ((n = cand; n < cand + size; n++)); do _free "$n" || { ok=0; break; }; done
    [ "$ok" = 1 ] && { p=$cand; break; }
  done
  [ -n "$p" ] || die "no free block of $size ports for the IGW pool"
  [ "$p" != 7950 ] && log "  port K8S_POOL_IGW_PORT_BASE: 7950-$((7950+size-1)) overlaps a port in use, using $p"
  out="${out}K8S_POOL_IGW_PORT_BASE=$p"$'\n'
  K8S_POOL_IGW_PORT_BASE=$p; export K8S_POOL_IGW_PORT_BASE
  printf '%s' "$out" > "$STATE/ports.env.tmp" && mv -f "$STATE/ports.env.tmp" "$STATE/ports.env"
  unset -f _free
}

# --------------------------------------------------------------------------
# AMP settings. App.EnvironmentVariables don't reach PreStartStages, so the
# "Render AMP env file" stage writes them to amp.env via {{Var}} substitution.
# --------------------------------------------------------------------------
if [ -z "${SKIP_AMPENV_SOURCE:-}" ] && [ -f "$RUNTIME/amp.env" ]; then
  # shellcheck disable=SC1091
  set -a; source "$RUNTIME/amp.env"; set +a
fi

# RabbitMQ can take over a minute to start on slow disks (Docker Desktop /
# WSL2). From the "RabbitMQ startup timeout" setting; positive integer.
case "${DUNE_MQ_START_TIMEOUT:-}" in
  ''|*[!0-9]*|0) DUNE_MQ_START_TIMEOUT=180 ;;
esac
export DUNE_MQ_START_TIMEOUT

# --------------------------------------------------------------------------
# Values prestart.sh derives. Each stage is a separate bash process, so they
# are read back from $STATE here.
# --------------------------------------------------------------------------
if [ -f "$STATE/world-name" ]; then
  DUNE_WORLD_NAME=$(cat "$STATE/world-name")
  export DUNE_WORLD_NAME
fi
if [ -f "$STATE/rmq-secret" ]; then
  DUNE_RMQ_SEC=$(cat "$STATE/rmq-secret")
  export DUNE_RMQ_SEC
fi
if [ -f "$STATE/svc-cmd-token" ]; then
  DUNE_SVC_CMD_TOKEN=$(cat "$STATE/svc-cmd-token")
  export DUNE_SVC_CMD_TOKEN
fi

export DUNE_LIB_LOADED=1
