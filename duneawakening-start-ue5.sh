#!/bin/bash
# © 2026 CubeCoders Limited. All Rights Reserved.
#
# start-ue5.sh BASE_DIR MAP_NAME
#
# Starts one UE5 dedicated server for MAP_NAME. DUNE_PARTITION, GAME_PORT
# and IGW_PORT come from the environment (mock-k8s on-demand launches) or
# from $RUNTIME/ue5-$MAP.env written by prestart.sh.

BASE="${1:-${DUNE_BASE_DIR:-}}"
MAP="${2:-}"
SUFFIX="${3:-}"          # optional per-instance tag (e.g. "p8" for partition 8)
[ -n "$MAP" ] || { echo "usage: $0 BASE_DIR MAP_NAME [SUFFIX]" >&2; exit 1; }

# Names the log and pid files.
INSTANCE_ID="ue5-$MAP"
[ -n "$SUFFIX" ] && INSTANCE_ID="ue5-$MAP-$SUFFIX"

export SOURCE="$INSTANCE_ID"
source "$(dirname "$(readlink -f "$0")")/lib.sh" "$BASE"

if [ -z "${DUNE_PARTITION:-}" ]; then
  ENV_FILE="$RUNTIME/ue5-$MAP.env"
  [ -f "$ENV_FILE" ] || die "per-map env file missing - did pre-start run?"
  # shellcheck disable=SC1090
  source "$ENV_FILE"
fi

# UE5 won't register with FLS if farm_state has a wildcard igw_addr, so use
# loopback for IGW when bound to 0.0.0.0. Director and gateway use RMQ, not IGW.
if [ "$DUNE_BIND_IP" = "0.0.0.0" ]; then
  IGW_BIND=127.0.0.1
else
  IGW_BIND="$DUNE_BIND_IP"
fi

log "Starting UE5 server: map=$MAP, partition=$DUNE_PARTITION, bind=$DUNE_BIND_IP UDP $DUNE_GAME_PORT..."

GS=$(rootfs game-server)
SERVER_SH="$GS/home/dune/server/DuneSandboxServer.sh"
[ -x "$SERVER_SH" ] || die "UE5 server binary missing or not executable - did the Update step run?"

cd "$GS/home/dune/server"

# UE5 reads User*.ini from $HOME/.config/Epic/Unreal Engine/Engine/Config.
# Funcom's run.sh (not used here) symlinks that to Saved/UserSettings;
# without the link UserEngine.ini and UserGame.ini are ignored.
UE5_HOME="$STATE/ue5-saved"
UE5_USER_CFG="$UE5_HOME/.config/Epic/Unreal Engine/Engine/Config"
mkdir -p "$UE5_HOME/.config/Epic/Unreal Engine/Engine"
if [ -d "$UE5_USER_CFG" ] && [ ! -L "$UE5_USER_CFG" ]; then
  rm -rf "$UE5_USER_CFG"
fi
ln -sfn "$UE5_HOME/UserSettings" "$UE5_USER_CFG"
# Drop the generated defaults snapshot that would mask UserServerCustomSettings.ini
# (see prestart.sh). Repeated here so a file added mid-session applies to the next map server.
if [ -f "$UE5_HOME/UserSettings/UserServerCustomSettings.ini" ]; then
  rm -f "$UE5_HOME/Config/LinuxServer/ServerCustomSettings.ini"
fi

launch_bg "$INSTANCE_ID" "$LOGS/$INSTANCE_ID.log" -- env \
  HOME="$STATE/ue5-saved" \
  POD_IP="$DUNE_BIND_IP" \
  POD_NAME="$DUNE_WORLD_NAME-$MAP" \
  NODE_NAME="$DUNE_WORLD_NAME" \
  FARM_NAME="$DUNE_WORLD_NAME" \
  BATTLEGROUP="$DUNE_WORLD_NAME" \
  BATTLEGROUP_NAME="$DUNE_WORLD_NAME" \
  BATTLEGROUP_DISPLAY_NAME="$DUNE_WORLD_NAME" \
  BATTLEGROUP_TITLE="$DUNE_WORLD_TITLE" \
  FC_CRASHREPORTER_LOGS="$STATE/ue5-saved/CrashReporterLogs" \
  FuncomLiveServices__ServiceAuthToken="$DUNE_JWT" \
  RMQ_HTTP_TOKEN_AUTH_SECRET="$DUNE_RMQ_SEC" \
  TZ=Etc/UTC \
  "$SERVER_SH" "$MAP" \
    -log -unattended -stdout -FullStdOutLogOutput \
    -FarmRegion="$DUNE_REGION" \
    "-ini:engine:[FuncomLiveServices]:ServiceAuthToken=$DUNE_JWT" \
    "-ini:engine:[FuncomLiveServices]:DefaultFlsEnvironment=$DUNE_FLS_ENV" \
    "-ini:engine:[FuncomLiveServices_$DUNE_FLS_ENV]:ServerCommandsAuthToken=$DUNE_SVC_CMD_TOKEN" \
    "-ini:engine:[FuncomLiveServices]:ServerCommandsAuthToken=$DUNE_SVC_CMD_TOKEN" \
    "-ini:engine:[OnlineSubsystem]:ServerName=$DUNE_WORLD_NAME" \
    "-ini:engine:[OnlineSubsystem]:DatacenterId=$DUNE_REGION" \
    -RMQGameTlsEnabled=true \
    -ServerName="$DUNE_WORLD_NAME" \
    -MultiHome="$DUNE_BIND_IP" \
    -ExternalAddress="$DUNE_EXTERNAL_IP" \
    -Port="$DUNE_GAME_PORT" \
    -DatabaseName=dune \
    -DatabaseHost="127.0.0.1:$DUNE_PG_PORT" \
    -DatabaseUser=dune \
    -DatabasePassword=dune \
    -PartitionIndex="$DUNE_PARTITION" \
    -battlegroup-director-url="127.0.0.1:$DUNE_DIRECTOR_PORT" \
    --RMQGameHostname=127.0.0.1 --RMQGamePort="$DUNE_MQ_GAME_PORT" \
    --RMQAdminHostname=127.0.0.1 --RMQAdminPort="$DUNE_MQ_ADMIN_PORT" \
    -IGWBindAddress="$IGW_BIND"

log "Waiting for UE5 server ($MAP) to bind UDP $DUNE_GAME_PORT. This may take a minute or two without visible activity."
if ! wait_for_udp_bind "$INSTANCE_ID" "$DUNE_GAME_PORT" 180; then
  tail -50 "$LOGS/$INSTANCE_ID.log" >&2
  die "UE5 server ($MAP) failed to bind UDP $DUNE_GAME_PORT within 180s"
fi
log "UE5 server ($MAP) ready: success (pid $(read_pid "ue5-$MAP"))"
# UDP bind is enough; the farm_state.ready handshake takes minutes and the
# director handles it over RMQ.
