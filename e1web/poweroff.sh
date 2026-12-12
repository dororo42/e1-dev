#!/bin/sh
# Power off from the launcher Tools page (POST /api/poweroff).
#
# Order: stop the project services this box can leave running, sync, then let
# the kernel cut power.  Every stop script is idempotent, so a second call or a
# service that is already down is fine.  E1_POWEROFF_DRY=1 prints the sequence
# and executes nothing (used to verify the command line without powering off).

BASE=/mnt/sdcard/e1-linux/e1web
LOG=/tmp/e1-poweroff.log
PATH=/usr/sbin:/sbin:/usr/bin:/bin:${PATH:-}
export PATH

DRY=${E1_POWEROFF_DRY:-}
LOCK=/tmp/e1-poweroff.lock

log() { printf '[poweroff] %s\n' "$*"; }

mkdir "$LOCK" 2>/dev/null || { log "already running ($LOCK)"; exit 0; }
trap 'rmdir "$LOCK" 2>/dev/null || :' EXIT HUP INT TERM

run() {
    log "run: $*"
    if [ "$DRY" = 1 ]; then
        log "dry-run: skipped"
        return 0
    fi
    "$@" || log "warn: failed rc=$? : $*"
}

stop_pidfile() {
    f=$1
    pat=$2
    [ -f "$f" ] || return 0
    p=$(cat "$f" 2>/dev/null || :)
    case "$p" in
        ''|*[!0-9]*) rm -f "$f"; return 0 ;;
    esac
    if [ -r "/proc/$p/cmdline" ] &&
       tr '\0' ' ' <"/proc/$p/cmdline" 2>/dev/null | grep -q "$pat"; then
        log "stop $pat pid=$p"
        if [ "$DRY" != 1 ]; then
            kill -TERM "$p" 2>/dev/null || :
            sleep 1
            kill -KILL "$p" 2>/dev/null || :
        fi
    fi
    [ "$DRY" = 1 ] || rm -f "$f"
}

log "begin (dry=${DRY:-0})"

# Synth engine, then the drum engine and its BLE MIDI bridges.
run sh "$BASE/control.sh" stop
run sh "$BASE/stop-drum.sh"
stop_pidfile "$BASE/bridge.pid" e1-ble-midi-bridge.sh
stop_pidfile "$BASE/drum-bridge.pid" e1-ble-midi-bridge.sh

# Web-side services started from the launcher Tools page.
run sh "$BASE/ftpctl.sh" stop
run sh "$BASE/readerctl.sh" stop
run sh "$BASE/shufflectl.sh" stop

if [ "$DRY" = 1 ]; then
    log "dry-run: would sync; /sbin/poweroff -f (fallback /sbin/reboot -p)"
    exit 0
fi

# The services are down; flush the ext2 sdcard and tmpfs before cutting power.
sync
sync

log "poweroff now"
# -f: no init signalling/wait; we already stopped our services and synced.
# If the kernel refuses poweroff, busybox reboot -p asks for the same action.
/sbin/poweroff -f || /sbin/reboot -p
# Only reached when both refused.
log "poweroff/reboot returned; system still up"
