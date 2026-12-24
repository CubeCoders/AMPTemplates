#!/bin/bash

SCRIPT_NAME=$(echo \"$0\" | xargs readlink -f)
SCRIPTDIR=$(dirname "$SCRIPT_NAME")

exec 6>display.log
/usr/bin/Xvfb -displayfd 6 -nolisten tcp -nolisten unix &
XVFB_PID=$!
WAITED=0
while [[ ! -s display.log ]]; do
  if (( WAITED >= 30 )) || ! kill -0 $XVFB_PID 2>/dev/null; then
    echo "Xvfb did not start within 30 seconds"
    exit 1
  fi
  sleep 1
  WAITED=$((WAITED + 1))
done
read -r DPY_NUM < display.log
rm display.log

export WINEPREFIX="$SCRIPTDIR/interstellar-rift/.wine"
export WINEDLLOVERRIDES="mscoree,mshtml="
export WINEARCH=win64
export WINEDEBUG=fixme-all
export DISPLAY=:$DPY_NUM

cleanup() {
  exec 6>&-
  kill $XVFB_PID 2>/dev/null
}

[[ -f winetricks ]] && rm -f winetricks
if ! wget -q https://raw.githubusercontent.com/Winetricks/winetricks/refs/tags/20260125/src/winetricks; then
  echo "Failed to download winetricks"
  cleanup
  exit 1
fi
chmod +x winetricks

PACKAGES="corefonts vcrun2012 dotnet48 sound=disabled"
echo "" > winescript_log.txt 2>&1
for PACKAGE in $PACKAGES; do
  echo "Installing $PACKAGE"
  if ! timeout 3600 ./winetricks -q $PACKAGE >> winescript_log.txt 2>&1; then
    echo "Failed to install $PACKAGE (or it took over an hour). Last lines of winescript_log.txt:"
    tail -n 100 winescript_log.txt
    cleanup
    exit 1
  fi
done
rm -rf ~/.cache/winetricks ~/.cache/fontconfig

cleanup

exit 0
