#!/bin/sh
set -eu

# Stop the E1 web drum machine and invalidate its short-lived token.
# The synth engine is left stopped; run `sh /mnt/sdcard/e1-linux/e1web/control.sh start`
# to bring picoloop back.

BASE=/mnt/sdcard/e1-linux/e1web

if [ -f "$BASE/drum-bridge.pid" ]; then
    P=$(cat "$BASE/drum-bridge.pid" 2>/dev/null || :)
    [ -n "$P" ] && kill -TERM "$P" 2>/dev/null || :
    rm -f "$BASE/drum-bridge.pid"
fi

PIDS=$(pidof drumd 2>/dev/null || :)
if [ -n "$PIDS" ]; then
    kill -TERM $PIDS 2>/dev/null || :
    sleep 1
    kill -KILL $PIDS 2>/dev/null || :
fi

# Safety net for a setsid-detached bridge that outlived its pidfile: it would
# keep writing into a FIFO inode the next drumd no longer reads.  Match comm
# and cmdline like control.sh does so a caller mentioning the script in its
# own cmdline is never killed.
for d in /proc/[0-9]*; do
    [ -d "$d" ] || continue
    p=${d#/proc/}
    [ "$p" = "$$" ] && continue
    c=$(cat "$d/comm" 2>/dev/null || :)
    case "$c" in
        e1-ble-midi-br*) ;;
        *) continue ;;
    esac
    if tr '\0' ' ' < "$d/cmdline" 2>/dev/null | grep -q 'e1-ble-midi-bridge.sh'; then
        kill -TERM "$p" 2>/dev/null || :
    fi
done

rm -f "$BASE/drumd.pid" "$BASE/token.drum" "$BASE/token.drum.exp"
rm -f /tmp/e1-drum-state.json /tmp/e1-drum.cmd /tmp/e1-drum-midi.fifo

echo "drum stopped (token invalidated)"
echo "restore synth: sh $BASE/control.sh start"
