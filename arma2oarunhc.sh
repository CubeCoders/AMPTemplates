#!/bin/bash

# Arguments: [number_clients] [server_binding] [server_port] "<server_password>" "<mod_list>" "<hc_parameters_file>"

netcommand="$(command -v "ss" >/dev/null 2>&1 && echo "ss" || echo "netstat")"

# Exit straight away if no headless clients are to be run
[[ "$1" =~ ^[0-9]+$ ]] && [[ $1 -gt 0 ]] || exit 0

# Wait up to 3 minutes for the server to start listening; exit if it doesn't
server_started=false
for i in $(seq 1 180); do
  if $netcommand -uln | grep -q ":$3 "; then
    server_started=true
    break
  fi
  sleep 1
done
$server_started || exit 0

SCRIPTDIR="$(dirname "$(readlink -f "$0")")"

# Start a virtual display for the clients
exec 6>"$SCRIPTDIR/display.log"
/usr/bin/Xvfb -displayfd 6 &
XVFB_PID=$!
while [[ ! -s "$SCRIPTDIR/display.log" ]]; do
  sleep 1
done
read -r DPY_NUM < "$SCRIPTDIR/display.log"
rm -f "$SCRIPTDIR/display.log"

export WINEPREFIX="$SCRIPTDIR/arma2oa/.wine"
export WINEDLLOVERRIDES="mscoree,mshtml="
export WINEARCH=win64
export WINEDEBUG=-all
export DISPLAY=:$DPY_NUM

if [[ "$2" == "0.0.0.0" ]]; then
  connect="127.0.0.1"
else
  connect="$2"
fi

parargs=()
[[ -n "$6" ]] && parargs=("-par=$6")

cd "$SCRIPTDIR/arma2oa/33935" || exit 0
clients=()
for i in $(seq 1 "$1"); do
  /usr/bin/wine ArmA2OA.exe -client -nosplash -nosound "-name=HC$i" -profiles=A2OAHC "-connect=$connect" "-port=$3" "-password=$4" "-mod=$5" "${parargs[@]}" &
  clients+=($!)
done

stop_clients() {
  for client in "${clients[@]}"; do
    kill "$client" >/dev/null 2>&1
  done
  wait "${clients[@]}" 2>/dev/null
  exec 6>&-
  kill $XVFB_PID >/dev/null 2>&1
  exit 0
}

# Stop the headless clients when the server stops or on SIGTERM/SIGINT
trap stop_clients SIGTERM SIGINT
while true; do
  $netcommand -uln | grep -q ":$3 " || stop_clients
  sleep 1
done
