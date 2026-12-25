#!/bin/bash
# DCS World under Wine for AMP: prefix setup, install/update, account login and launch.
#
# When the instance folder is a Windows drive shared into a Linux container (v9fs, AMP's
# container mode on Windows), Wine can't load EXE/DLL files from it: large sections come back
# as zeros and the program crashes. In that case the Wine prefix and a copy of every EXE/DLL
# live on the container's own disk (/tmp/dcs-world), rebuilt when missing. The installation
# itself and the Saves folder (config, logs, missions, login) always stay in the instance.
#
# Usage: dcs-worldwine.sh init | update <uninstall> <install> | prestart <user> <password> | run [args...]

set -uo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
BASE="$ROOT/server"
INSTALL="$BASE/DCSWorld"
SAVES="$BASE/Saves"
STAMP_NAME=".amp-build"

if [[ "$(stat -f -c %T "$BASE" 2>/dev/null)" == "v9fs" ]]; then
    LOCAL=1
    WORK="/tmp/dcs-world"
    PREFIX="$WORK/wine"
    RUNBASE="$WORK/run"
else
    LOCAL=0
    WORK=""
    PREFIX="$ROOT/.wine"
    RUNBASE="$BASE"
fi

export WINEPREFIX="$PREFIX" WINEARCH=win64 WINEDEBUG=-all
export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8

reg() { wine reg add "$@" /f >/dev/null 2>&1; }

init_prefix() {
    local force="${1:-}"
    if [[ "$force" == "force" || ! -f "$PREFIX/.amp-ready" ]]; then
        echo "Preparing the Wine prefix..."
        mkdir -p "$PREFIX"
        WINEDLLOVERRIDES="mscoree,mshtml,winemenubuilder.exe=" wineboot --init --update >/dev/null 2>&1
        reg 'HKCU\Software\Wine' /v Version /t REG_SZ /d win10
        reg 'HKLM\Software\Microsoft\Windows NT\CurrentVersion\AeDebug' /v Debugger /d 'winedbg --minidump %ld'
        reg 'HKCU\Software\Wine\WineDbg' /v ShowCrashDialog /t REG_DWORD /d 0
        reg 'HKLM\System\ControlSet001\Services\PlugPlay' /v Start /t REG_DWORD /d 4
        reg 'HKLM\System\ControlSet001\Services\RpcSs' /v Start /t REG_DWORD /d 4
        reg 'HKCU\Software\Wine\DllOverrides' /v mscoree /t REG_SZ /d ''
        reg 'HKCU\Software\Wine\DllOverrides' /v mshtml /t REG_SZ /d ''
        reg 'HKCU\Software\Wine\DllOverrides' /v winemenubuilder /t REG_SZ /d ''
        reg 'HKCU\Software\Wine\AppDefaults\DCS_server.exe\DllOverrides' /v wbemprox /t REG_SZ /d disabled
        reg 'HKCU\Software\Wine\AppDefaults\DCS_server.exe\DllOverrides' /v zlib1 /t REG_SZ /d native
        wineboot --shutdown --force >/dev/null 2>&1
        wineboot --kill --force >/dev/null 2>&1
        [[ -d "$PREFIX/drive_c" ]] || { echo "ERROR: The Wine prefix could not be created."; return 1; }
        touch "$PREFIX/.amp-ready"
    fi
    # DCS writes to Saved Games\DCS.server; point it (and drive S:) at the instance's Saves folder.
    mkdir -p "$SAVES"
    local sg="$PREFIX/drive_c/users/$(whoami)/Saved Games"
    mkdir -p "$sg"
    [[ -L "$sg/DCS.server" ]] && rm -f "$sg/DCS.server"
    [[ -e "$sg/DCS.server" ]] || ln -s "$SAVES" "$sg/DCS.server"
    ln -sfn "$SAVES" "$PREFIX/dosdevices/s:"
}

run_updater() {
    # $1 = updater to run (relative to the current folder, or a Windows path), $2 = terrains to uninstall, $3 = terrains to install
    echo "Installing/updating DCS World. This may take a while ..."
    /usr/bin/xvfb-run -a sh -c 'wine "$0" --quiet update; [ -n "$1" ] && wine "$0" --quiet uninstall $1; [ -n "$2" ] && wine "$0" --quiet install $2; wineserver -w' "$1" "$2" "$3"
}

update() {
    local uninstall="${1:-}" install="${2:-}"
    init_prefix || return 1
    [[ -f "$INSTALL/bin/DCS_updater.exe" ]] || { echo "ERROR: DCS_updater.exe is missing."; return 1; }
    if [[ $LOCAL -eq 0 ]]; then
        cd "$INSTALL/bin" || return 1
        mv -f DCS_updater.exe DCS_updater_initial.exe
        run_updater DCS_updater_initial.exe "$uninstall" "$install"
        mv -f "$INSTALL/bin/DCS_updater_initial.exe" "$INSTALL/bin/DCS_updater.exe"
    else
        # The updater installs into the folder above its own. A copy of it on the container's
        # disk is reached through a link inside the install, so it loads from the local disk
        # while everything it downloads and moves stays in the instance.
        local link="$INSTALL/.amp-updater" copy="$WORK/updater"
        rm -rf "$copy" "$link"
        mkdir -p "$copy"
        cp -p "$INSTALL/bin/DCS_updater.exe" "$copy/DCS_updater_initial.exe" || return 1
        ln -s "$copy" "$link" || { echo "ERROR: Could not create a link in the instance folder."; return 1; }
        # Pass a Windows path through the link (not the resolved /tmp path), so the updater
        # sees the install as its parent folder.
        cd "$INSTALL" || return 1
        local winexe
        winexe="Z:$(printf '%s' "$link/DCS_updater_initial.exe" | tr '/' '\134')"
        run_updater "$winexe" "$uninstall" "$install"
        cd "$ROOT" || return 1
        rm -f "$link"
        rm -rf "$copy" "$RUNBASE"
    fi
    date +%s%N > "$INSTALL/$STAMP_NAME"
    [[ -f "$INSTALL/bin/DCS_server.exe" ]] || { echo "ERROR: The DCS install did not complete (DCS_server.exe is missing)."; return 1; }
}

build_runtime() {
    # Shared Windows drive only: a tree on the container's disk where folders holding EXE/DLL
    # files are real, those files are copies, and everything else links into the instance.
    [[ $LOCAL -eq 1 ]] || return 0
    [[ -f "$INSTALL/$STAMP_NAME" ]] || date +%s%N > "$INSTALL/$STAMP_NAME"
    local run="$RUNBASE/DCSWorld"
    if [[ -f "$run/$STAMP_NAME.local" ]] && cmp -s "$INSTALL/$STAMP_NAME" "$run/$STAMP_NAME.local"; then
        return 0
    fi
    echo "Copying DCS program files to the container's disk..."
    rm -rf "$RUNBASE"
    mkdir -p "$RUNBASE"
    realize() {
        local rel="$1" t e
        t="$run${rel:+/$rel}"
        if [[ -d "$t" && ! -L "$t" ]]; then return 0; fi
        rm -f "$t"; mkdir -p "$t"
        for e in "$INSTALL${rel:+/$rel}"/* "$INSTALL${rel:+/$rel}"/.[!.]*; do
            [[ -e "$e" || -L "$e" ]] || continue
            ln -s "$e" "$t/${e##*/}"
        done
    }
    realize ""
    local list="$WORK/pe.list" p dir part acc count=0
    (cd "$INSTALL" && find . \( -iname '*.dll' -o -iname '*.exe' -o -iname '*.ocx' -o -iname '*.drv' -o -iname '*.sys' -o -iname '*.ax' -o -iname '*.cpl' \) -type f) > "$list" || return 1
    while IFS= read -r p; do
        p="${p#./}"
        dir="$(dirname "$p")"
        acc=""
        if [[ "$dir" != "." ]]; then
            IFS='/' read -ra parts <<< "$dir"
            for part in "${parts[@]}"; do
                acc="${acc:+$acc/}$part"
                realize "$acc"
            done
        fi
        rm -f "$run/$p"
        cp -p "$INSTALL/$p" "$run/$p" || return 1
        count=$((count + 1))
    done < "$list"
    rm -f "$run/$STAMP_NAME"
    cp "$INSTALL/$STAMP_NAME" "$run/$STAMP_NAME.local"
    echo "Copied $count program files."
}

login() {
    local account="$1" pass="$2"
    local vault="$SAVES/Config/network.vault"
    [[ -f "$vault" ]] && return 0
    if [[ -z "$account" || -z "$pass" ]]; then
        echo "ERROR: The server has no saved Eagle Dynamics login (Saves/Config/network.vault)."
        echo "       Set DCS Account Username and DCS Account Password, then start the server again."
        return 1
    fi
    local tool
    for tool in xdotool Xvfb wine wineserver; do
        command -v "$tool" >/dev/null 2>&1 || { echo "ERROR: $tool is not installed, so the DCS login cannot be completed."; return 1; }
    done

    export WINEDLLOVERRIDES="wbemprox=disabled,zlib1=native"
    local display_num="" n
    for n in $(seq 90 120); do
        [[ -e "/tmp/.X${n}-lock" || -e "/tmp/.X11-unix/X${n}" ]] && continue
        display_num="$n"; break
    done
    [[ -n "$display_num" ]] || { echo "ERROR: No free X display number was found."; return 1; }
    Xvfb ":$display_num" -screen 0 1280x1024x24 >/dev/null 2>&1 &
    XVFB_PID=$!
    export DISPLAY=":$display_num"
    trap 'wineserver -k >/dev/null 2>&1; kill "$XVFB_PID" >/dev/null 2>&1' EXIT
    sleep 2

    echo "Logging in to the Eagle Dynamics account..."
    cd "$RUNBASE" || return 1
    wine ./DCSWorld/bin/DCS_server.exe -w DCS.server --server --norender >/dev/null 2>&1 &

    local wid="" i w geo width
    for i in $(seq 1 60); do
        sleep 3
        for w in $(xdotool search --onlyvisible --name '.*' 2>/dev/null); do
            geo=$(xdotool getwindowgeometry "$w" 2>/dev/null | awk '/Geometry/ {print $2}')
            width=${geo%x*}
            if [[ -n "$width" && "$width" -ge 400 && "$width" -le 800 ]]; then wid="$w"; break; fi
        done
        [[ -n "$wid" ]] && break
        [[ -f "$vault" ]] && { echo "Saved login found"; return 0; }
    done
    if [[ -z "$wid" ]]; then
        echo "ERROR: The DCS login window did not appear."
        return 1
    fi

    field() {
        xdotool mousemove --window "$wid" "$1" "$2" click --repeat 3 1 >/dev/null 2>&1
        sleep 0.5
        xdotool key --clearmodifiers ctrl+a BackSpace >/dev/null 2>&1
        xdotool type --clearmodifiers --delay 40 "$3"
        sleep 0.5
    }
    field 381 46 "$account"
    field 381 98 "$pass"
    xdotool mousemove --window "$wid" 270 134 click 1 >/dev/null 2>&1; sleep 0.5
    xdotool mousemove --window "$wid" 270 161 click 1 >/dev/null 2>&1; sleep 0.5
    xdotool mousemove --window "$wid" 305 196 click 1 >/dev/null 2>&1

    for i in $(seq 1 40); do
        sleep 3
        if [[ -f "$vault" ]]; then
            sleep 5
            echo "Logged in. The login is saved, so later starts log in automatically."
            return 0
        fi
    done
    echo "ERROR: The DCS login did not complete. Check DCS Account Username and DCS Account Password."
    echo "       If the login window has changed, copy Saves/Config/network.vault from a DCS server that is already logged in."
    return 1
}

prestart() {
    [[ -f "$INSTALL/bin/DCS_server.exe" ]] || { echo "ERROR: DCS is not installed yet. Update the instance first."; return 1; }
    init_prefix || return 1
    build_runtime || { echo "ERROR: The DCS program files could not be copied to the container's disk."; return 1; }
    login "${1:-}" "${2:-}"
}

run() {
    export WINEDLLOVERRIDES="wbemprox=disabled,zlib1=native"
    cd "$RUNBASE" || exit 1
    exec /usr/bin/xvfb-run -a wine ./DCSWorld/bin/DCS_server.exe -w DCS.server "$@"
}

cmd="${1:-}"; shift || true
case "$cmd" in
    init) init_prefix force ;;
    update) update "$@" ;;
    prestart) prestart "$@" ;;
    run) run "$@" ;;
    *) echo "Usage: $0 init | update <uninstall> <install> | prestart <user> <password> | run [args...]"; exit 2 ;;
esac
