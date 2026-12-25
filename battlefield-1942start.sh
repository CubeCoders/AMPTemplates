#!/bin/bash
# The 32-bit server fails its file checks when inode numbers don't fit in 32 bits,
# as on the Windows host folder that a container instance on Windows runs from.
# In that case it runs from a container-local copy of the game files. The logs
# folder is linked back to the instance, and the settings folder (which the server
# checks directly) is copied in at start and back when the server exits.
cd "$(dirname "$0")" || exit 1
if [ "$(stat -c %i .)" -le 4294967295 ]; then
    exec ./bf1942_lnxded "$@"
fi
inst="$PWD"
run=/tmp/bf1942
rm -rf "$run" && mkdir -p "$run" || exit 1
mkdir -p mods/bf1942/settings mods/bf1942/logs
tar -cf - --exclude=./mods/bf1942/logs . | tar -xf - -C "$run" || exit 1
ln -s "$inst/mods/bf1942/logs" "$run/mods/bf1942/logs"
cd "$run" || exit 1
./bf1942_lnxded "$@" &
pid=$!
trap 'kill -TERM "$pid" 2>/dev/null' TERM INT
wait "$pid"
rc=$?
while kill -0 "$pid" 2>/dev/null; do
    wait "$pid"
    rc=$?
done
cp -rf mods/bf1942/settings/. "$inst/mods/bf1942/settings/"
exit $rc
