#!/bin/sh
set -eu

# Stop the E1 web drum machine and invalidate its short-lived token.
# The synth engine is left stopped; run `sh /mnt/sdcard/e1-linux/e1web/control.sh start`
# to bring picoloop back.

BASE=/mnt/sdcard/e1-linux/e1web
DRUM_STATE_FILE=${E1_DRUM_STATE_FILE:-/tmp/e1-drum-state.json}

# Remember the kit that is running now, so the next start comes back on it no
# matter who stops Drummer.  /api/launch saves before it calls this script, but
# poweroff.sh and control.sh (synth start) call it directly, and a session that
# ended that way lost its kit: the next start restored the kit saved at the last
# launcher stop.  Same extraction and the same narrow name set as
# launch_save_kit() in api.sh (the tests pin the two together): the FIRST "kit"
# field is the running kit and the last one is in the presets array.  Padwolf's
# pw-trap1 is left out on purpose: capture_original() there reads the running
# kit as the one to restore to, so a start on pw-trap1 would corrupt that.  The
# state file is RAM-only and is removed below, so this is the last moment to
# read it.
save_running_kit() {
    [ -f "$DRUM_STATE_FILE" ] || return 0
    k=$(grep -o '"kit":"[a-z0-9_]*"' "$DRUM_STATE_FILE" 2>/dev/null | head -1 \
        | sed 's/^"kit":"//; s/"$//' || :)
    case "$k" in ''|*[!a-z0-9_]*) return 0 ;; esac
    printf '%s\n' "$k" > "$BASE/drum-kit.last" 2>/dev/null || :
}

save_running_kit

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
rm -f "$DRUM_STATE_FILE" /tmp/e1-drum.cmd /tmp/e1-drum-midi.fifo

echo "drum stopped (token invalidated)"
echo "restore synth: sh $BASE/control.sh start"
