#!/bin/bash
# © 2026 CubeCoders Limited. All Rights Reserved.
#
# console.sh BASE_DIR
#
# The process AMP runs as App.ExecutableLinux after the PreStartStages have
# started every service in the background. Merges service logs into stdout
# with [service] prefixes, forwards console commands, and on SIGTERM stops
# the services in reverse dependency order.

BASE="${1:-${DUNE_BASE_DIR:-}}"
export SOURCE="amp"
source "$(dirname "$(readlink -f "$0")")/lib.sh" "$BASE"
source "$(dirname "$(readlink -f "$0")")/dune-commands.sh"

# Start order
SERVICES=(postgres mq-admin mq-game text-router mock-k8s director gateway ue5-Survival_1 ue5-Overmap)

# --------------------------------------------------------------------------
# Shutdown handler
# --------------------------------------------------------------------------
# _dune_sweep KEEP_PID: SIGKILL everything except pid 1, AMP, tini and
# KEEP_PID, matching AMP/tini by /proc/PID/comm.
_dune_sweep() {
  local _keep=$1 _p _c
  for _p in $(ls /proc 2>/dev/null | grep -E '^[0-9]+$'); do
    case "$_p" in 1|"$_keep") continue;; esac
    _c=$(cat "/proc/$_p/comm" 2>/dev/null) || true
    case "$_c" in AMP_Linux_x86*|tini) continue;; esac
    kill -KILL "$_p" 2>/dev/null || true
  done
}

# _sweep KEEP_PID AMP_PID: SIGKILL everything except pid 1, AMP and KEEP_PID.
# Matches by pid only: reading /proc/PID/* of a process in D state (a server
# mid-save) can block, kill never does. Safe because the container runs only
# AMP. Skips entirely if the AMP pid looks wrong.
_sweep() {
  local _keep=$1 _amp=$2 _p
  if [ -z "$_amp" ] || ! [ "$_amp" -gt 1 ] 2>/dev/null; then
    log "  sweep ABORTED: implausible amp pid '$_amp'"
    return
  fi
  for _p in $(ls /proc 2>/dev/null | grep -E '^[0-9]+$'); do
    case "$_p" in 1|"$_keep"|"$_amp") continue;; esac
    kill -KILL "$_p" 2>/dev/null || true
  done
}

shutdown_all() {
  # Ignore further stop signals during teardown. SIGALRM too: a `read -t`
  # alarm still pending would jump back into the read loop (exit 142). The
  # waits below use sleep, not SIGALRM.
  trap '' SIGTERM SIGINT SIGHUP SIGALRM
  [ -n "${_DUNE_SHUTTING_DOWN:-}" ] && return
  _DUNE_SHUTTING_DOWN=1

  # Log to a file so a closed AMP console pipe can't EPIPE the teardown.
  exec >>"$LOGS/shutdown.log" 2>&1
  trap "" PIPE


  local _main=$$ _amp=$PPID
  printf '\n===== %s shutdown_all main=%s amp=%s =====\n' "$(date -u +%FT%TZ)" "$_main" "$_amp"

  # Failsafe: if teardown hangs, sweep and kill this shell at 75s (inside
  # AMP's ExitTimeout of 120). Normally the final sweep kills this timer.
  ( sleep 75; _sweep "$_main" "$_amp"; kill -KILL "$_main" 2>/dev/null ) &
  disown

  # SIGTERM a service's process group. Reads only the pidfile, never /proc.
  _term() {
    local p; p=$(cat "$RUNTIME/pids/$1.pid" 2>/dev/null) || true
    case "$p" in ''|*[!0-9]*) return;; esac
    log "  SIGTERM $1 pgid $p"
    kill -TERM -- -"$p" 2>/dev/null || true
  }

  # Director first so it stops issuing scale/travel requests.
  log "1/5 director"
  _term director
  sleep 3

  # These use RabbitMQ, so they stop before the brokers.
  log "2/5 gateway + text-router"
  _term gateway
  _term text-router
  sleep 2

  log "3/5 rabbitmq brokers"
  _term mq-game
  _term mq-admin
  sleep 3

  # mock-k8s drains its UE5 servers on SIGTERM; the UE5 groups also get
  # SIGTERM directly in case mock-k8s hangs. Postgres stays up for the saves.
  log "4/5 mock-k8s drains UE5 + direct UE5 SIGTERM, 20s save window"
  _term mock-k8s
  _term ue5-Survival_1
  _term ue5-Overmap
  _term ue5-DeepDesert_1
  sleep 20

  log "5/5 postgres"
  _term postgres
  sleep 5

  # Kill leftovers (RabbitMQ helpers in other process groups, log tails).
  log "final sweep"
  _sweep "$_main" "$_amp"
  log "Shutdown complete: success"
  exec true
}
# Stop signals only set a flag; the main loop runs shutdown_all once `read`
# returns. Tearing down inside the trap leaves read's timeout alarm armed,
# and bash's read-timeout jump (not trappable) aborts it with exit 142.
_DUNE_STOP=0
trap '_DUNE_STOP=1' SIGTERM SIGINT SIGHUP

# --------------------------------------------------------------------------
# Report which services are running
# --------------------------------------------------------------------------
log "Verifying service status..."
all_ok=1
for svc in "${SERVICES[@]}"; do
  pid=$(read_pid "$svc")
  if [ -z "$pid" ]; then
    warn "  $svc: no PID file - service did not start"
    all_ok=0
  elif ! kill -0 "$pid" 2>/dev/null; then
    warn "  $svc: pid $pid not running"
    all_ok=0
  else
    log "  $svc: pid $pid OK"
  fi
done
[ "$all_ok" = 1 ] || warn "One or more services failed to start - see logs above"

# --------------------------------------------------------------------------
# Ready line matched by AMP's AppReadyRegex
# --------------------------------------------------------------------------
log "Dune Awakening server ready: success"
log "  World name:   ${DUNE_WORLD_NAME:-?}"
log "  Title:        ${DUNE_WORLD_TITLE:-?}"
log "  External IP:  ${DUNE_EXTERNAL_IP:-?}"
log "  Region:       ${DUNE_REGION:-?}"

# --------------------------------------------------------------------------
# Tail every service log into stdout as "[service] [LEVEL] line"
# --------------------------------------------------------------------------
LOG_FILES=()
for svc in "${SERVICES[@]}"; do
  f="$LOGS/$svc.log"
  touch "$f"
  LOG_FILES+=("$f")
done

(
  declare -A _tailed
  _tail() {  # _tail SVC FROM: FROM is tail -n (0 = new lines only, +1 = whole file)
    _tailed[$1]=1
    tail -n "$2" -F "$LOGS/$1.log" 2>/dev/null | gawk -v svc="$1" '
      function classify(line,    m) {
        # Own services log "[LEVEL] message"; use that level.
        if (match(line, /\[(DEBUG|INFO|WARN|ERROR)\]/, m)) return m[1]
        # Director emits e.g. "[16:34:56 27 DBG IGWO] message".
        if (match(line, /\[[0-9:]+ +[0-9]+ +(DBG|INF|WRN|ERR) /, m)) {
          if (m[1] == "DBG") return "DEBUG"
          if (m[1] == "INF") return "INFO"
          if (m[1] == "WRN") return "WARN"
          if (m[1] == "ERR") return "ERROR"
        }
        # Otherwise guess from keywords.
        l = tolower(line)
        if (l ~ /\<(error|fatal|failed|exception|critical|crash)\>/) return "ERROR"
        if (l ~ /\<(warn|warning)\>/) return "WARN"
        return "INFO"
      }
      {
        type = classify($0)
        printf "[%s] [%s] %s\n", svc, type, $0
        fflush()
      }' &
  }
  # _tail_map_logs FROM: pick up ue5-<map>[-<suffix>].log for maps mock-k8s starts on demand
  _tail_map_logs() {
    local f s
    for f in "$LOGS"/ue5-*.log; do
      [ -e "$f" ] || continue
      s=$(basename "$f" .log)
      [ -n "${_tailed[$s]:-}" ] || _tail "$s" "$1"
    done
  }
  for svc in "${SERVICES[@]}"; do _tail "$svc" 0; done
  _tail_map_logs 0
  while sleep 5; do _tail_map_logs +1; done
) &
TAIL_PID=$!

# --------------------------------------------------------------------------
# Main loop: console commands, log cap, exit if every service has died
# --------------------------------------------------------------------------
while true; do
  # Teardown runs here, not in the trap (see the trap comment).
  [ "${_DUNE_STOP:-0}" = 1 ] && shutdown_all
  any_alive=0
  for svc in "${SERVICES[@]}"; do
    pid=$(read_pid "$svc")
    [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && any_alive=1
  done
  if [ "$any_alive" = 0 ]; then
    warn "All services have exited: failed - bailing out so AMP can restart"
    [ -n "${TAIL_PID:-}" ] && kill "$TAIL_PID" 2>/dev/null || true
    exit 1
  fi
  # Log cap: Funcom binaries (mostly the director) can fill the disk. About
  # every 5 min, cut any log over DUNE_LOG_CAP_BYTES (default 256 MB) to its
  # last 32 MB in place. Logs are opened O_APPEND, so no sparse hole.
  _logwd=$(( ${_logwd:-0} + 1 ))
  if (( _logwd >= 60 )); then
    _logwd=0
    _cap=${DUNE_LOG_CAP_BYTES:-268435456}
    for _lf in "$LOGS"/*.log; do
      [ -f "$_lf" ] || continue
      _sz=$(stat -c %s "$_lf" 2>/dev/null || echo 0)
      if (( _sz > _cap )); then
        if tail -c 33554432 "$_lf" > "$_lf.wd" 2>/dev/null; then
          : > "$_lf"; cat "$_lf.wd" >> "$_lf"; rm -f "$_lf.wd"
          warn "log watchdog: truncated $(basename "$_lf") (was $_sz bytes, cap $_cap)"
        fi
      fi
    done
    # The director also writes daily Serilog files with no retention; drop
    # ones older than 3 days (the active file's mtime is always current).
    _dirlogs="$EXTRACTED/director/Tools/Battlegroups/Director/BattlegroupDirector/logs"
    [ -d "$_dirlogs" ] && find "$_dirlogs" -type f -name "director20*.log" -mtime +3 -delete 2>/dev/null
  fi
  # One AMP console command per line; the 5s timeout is the loop tick.
  if IFS= read -r -t 5 _cmdline; then
    _cmdline=${_cmdline%$'
'}
    if [ -n "$_cmdline" ]; then
      # re-source so command edits apply without a restart
      source "$(dirname "$(readlink -f "$0")")/dune-commands.sh" 2>/dev/null
      dune_dispatch "$_cmdline"
    fi
  else
    [ $? -le 128 ] && sleep 5   # EOF (no console attached) - avoid busy-loop
  fi
done
