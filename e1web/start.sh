#!/bin/sh
set -eu

BASE=/mnt/sdcard/e1-linux/e1web
AUDIO=/mnt/sdcard/e1-linux/picoloop
FIFO=/tmp/e1-picoloop-midi.fifo
PORT=18080

mkdir -p "$BASE" "$AUDIO/tools"

if [ ! -s "$BASE/token" ]; then
    (date +%s; cat /proc/sys/kernel/random/uuid 2>/dev/null || :) | sha256sum | cut -c1-24 > "$BASE/token"
    chmod 600 "$BASE/token"
fi
TOKEN=$(cat "$BASE/token")

if [ ! -p "$FIFO" ]; then
    rm -f "$FIFO"
    mkfifo "$FIFO"
fi

if [ ! -f "$AUDIO/picoloop_e1_headless" ]; then
    echo "missing $AUDIO/picoloop_e1_headless" >&2
    exit 1
fi
chmod 755 "$AUDIO/picoloop_e1_headless" "$AUDIO/tools/e1-ble-midi-bridge.sh" 2>/dev/null || :

printf '0.0.0.0:%s stream tcp nowait root /bin/sh sh %s/api.sh %s\n' \
    "$PORT" "$BASE" "$BASE" > "$BASE/inetd.conf"

if [ ! -f "$BASE/inetd.pid" ] || ! kill -0 "$(cat "$BASE/inetd.pid")" 2>/dev/null; then
    /usr/sbin/inetd -f -e "$BASE/inetd.conf" >"$BASE/inetd.log" 2>&1 &
    printf '%s\n' "$!" > "$BASE/inetd.pid"
fi

printf 'e1web started on port %s\n' "$PORT"
printf 'access token: %s\n' "$TOKEN"
printf 'open: http://<E1-IP>:%s/?token=%s\n' "$PORT" "$TOKEN"
sh "$BASE/status.sh" | head -20
