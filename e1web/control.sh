#!/bin/sh
set -eu

BASE=/mnt/sdcard/e1-linux/e1web
AUDIO=/mnt/sdcard/e1-linux/picoloop
FIFO=/tmp/e1-picoloop-midi.fifo

kill_pidfile() {
    f=$1
    if [ -f "$f" ]; then
        p=$(cat "$f" 2>/dev/null || :)
        if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then
            kill -TERM "$p" 2>/dev/null || :
            sleep 1
            kill -KILL "$p" 2>/dev/null || :
        fi
        rm -f "$f"
    fi
}

start_engine() {
    mkdir -p "$BASE" "$AUDIO/tools"
    if [ ! -p "$FIFO" ]; then
        rm -f "$FIFO"
        mkfifo "$FIFO"
    fi
    if [ ! -x "$AUDIO/picoloop_e1_headless" ]; then
        echo "missing picoloop binary" >&2
        return 1
    fi
    (
        cd "$AUDIO"
        exec ./picoloop_e1_headless
    ) >"$BASE/picoloop.log" 2>&1 &
    printf '%s\n' "$!" > "$BASE/picoloop.pid"
    sleep 2
    (
        exec "$AUDIO/tools/e1-ble-midi-bridge.sh"
    ) >"$BASE/bridge.log" 2>&1 &
    printf '%s\n' "$!" > "$BASE/bridge.pid"
    printf 'started\n'
}

stop_engine() {
    kill_pidfile "$BASE/bridge.pid"
    kill_pidfile "$BASE/picoloop.pid"
    printf 'stopped\n'
}

case "${1:-}" in
    start) start_engine ;;
    stop) stop_engine ;;
    restart)
        stop_engine
        sleep 1
        start_engine
        ;;
    *)
        echo "usage: $0 {start|stop|restart}" >&2
        exit 1
        ;;
esac
