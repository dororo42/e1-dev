#!/bin/sh
set -eu

BASE=/mnt/sdcard/e1-linux/e1web
AUDIO=/mnt/sdcard/e1-linux/picoloop
FIFO=/tmp/e1-picoloop-midi.fifo
CMD_FIFO=/tmp/e1-cmd.fifo

pid_valid() {
    f=$1
    needle=$2
    if [ -f "$f" ]; then
        p=$(cat "$f" 2>/dev/null || :)
        if [ -n "$p" ] && kill -0 "$p" 2>/dev/null && tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -q "$needle"; then
            return 0
        fi
    fi
    return 1
}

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
    # /tmp is wiped on reboot; restore the persisted tone/map from sdcard.
    if [ -f "$BASE/tone.conf" ]; then
        cp "$BASE/tone.conf" /tmp/e1-tone.conf
    fi
    if [ -f "$BASE/map.conf" ]; then
        cp "$BASE/map.conf" /tmp/e1-map.conf
    fi
    if [ ! -p "$CMD_FIFO" ]; then
        rm -f "$CMD_FIFO"
        mkfifo "$CMD_FIFO"
    fi
    if [ ! -p "$FIFO" ]; then
        rm -f "$FIFO"
        mkfifo "$FIFO"
    fi
    if [ ! -x "$AUDIO/picoloop_e1_headless" ]; then
        echo "missing picoloop binary" >&2
        return 1
    fi

    if pid_valid "$BASE/picoloop.pid" 'picoloop_e1_headless'; then
        printf 'picoloop already running\n'
    else
        (
            cd "$AUDIO"
            exec nohup ./picoloop_e1_headless
        ) >"$BASE/picoloop.log" 2>&1 &
        printf '%s\n' "$!" > "$BASE/picoloop.pid"
    fi

    sleep 2
    if pid_valid "$BASE/bridge.pid" 'e1-ble-midi-bridge.sh'; then
        printf 'bridge already running\n'
    else
        # Run from RAM: busybox ash re-reads the script from disk while the
        # supervisor loop runs, and /mnt/sdcard has logged ext2 read errors.
        cp "$AUDIO/tools/e1-ble-midi-bridge.sh" /tmp/e1-ble-midi-bridge.sh
        chmod 755 /tmp/e1-ble-midi-bridge.sh
        (
            exec nohup /tmp/e1-ble-midi-bridge.sh
        ) >"$BASE/bridge.log" 2>&1 &
        printf '%s\n' "$!" > "$BASE/bridge.pid"
    fi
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
