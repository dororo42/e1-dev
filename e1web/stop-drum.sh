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

rm -f "$BASE/drumd.pid" "$BASE/token.drum" "$BASE/token.drum.exp"
rm -f /tmp/e1-drum-state.json

echo "drum stopped (token invalidated)"
echo "restore synth: sh $BASE/control.sh start"
