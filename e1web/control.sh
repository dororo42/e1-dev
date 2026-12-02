#!/bin/sh
set -eu

BASE=/mnt/sdcard/e1-linux/e1web
AUDIO=/mnt/sdcard/e1-linux/picoloop
FIFO=/tmp/e1-picoloop-midi.fifo
CMD_FIFO=/tmp/e1-cmd.fifo

LOCKDIR=$BASE/.ctl.lock

pid_matches() {
    p=$1
    needle=$2
    [ -n "$p" ] && kill -0 "$p" 2>/dev/null &&
        tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -q "$needle"
}

pid_valid() {
    f=$1
    needle=$2
    if [ -f "$f" ]; then
        p=$(cat "$f" 2>/dev/null || :)
        pid_matches "$p" "$needle" && return 0
    fi
    return 1
}

acquire_lock() {
    n=0
    while [ "$n" -lt 3 ]; do
        if mkdir "$LOCKDIR" 2>/dev/null; then
            printf '%s\n' "$$" > "$LOCKDIR/pid"
            return 0
        fi
        p=$(cat "$LOCKDIR/pid" 2>/dev/null || :)
        if [ -n "$p" ] && ! kill -0 "$p" 2>/dev/null; then
            rm -rf "$LOCKDIR"
            continue
        fi
        sleep 1
        n=$((n + 1))
    done
    return 1
}

release_lock() {
    rm -rf "$LOCKDIR"
}

kill_pidfile() {
    f=$1
    needle=$2
    if [ -f "$f" ]; then
        p=$(cat "$f" 2>/dev/null || :)
        if pid_matches "$p" "$needle"; then
            kill -TERM -"$p" 2>/dev/null || kill -TERM "$p" 2>/dev/null || :
            sleep 1
            if pid_matches "$p" "$needle"; then
                kill -KILL -"$p" 2>/dev/null || kill -KILL "$p" 2>/dev/null || :
            fi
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
    if [ -f "$BASE/map.default.conf" ] && ! grep -q '^knobcc1=' "$BASE/map.conf" 2>/dev/null; then
        cp "$BASE/map.default.conf" "$BASE/map.conf"
    fi
    if [ -f "$BASE/map.conf" ]; then
        cp "$BASE/map.conf" /tmp/e1-map.conf
    fi
    for s in 0 1 2 3 4 5 6 7; do
        if [ -f "$BASE/presets/preset$s.conf" ]; then
            cp "$BASE/presets/preset$s.conf" "/tmp/e1-preset$s.conf"
        fi
    done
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
            exec setsid nohup ./picoloop_e1_headless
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
            exec setsid nohup /tmp/e1-ble-midi-bridge.sh
        ) >"$BASE/bridge.log" 2>&1 &
        printf '%s\n' "$!" > "$BASE/bridge.pid"
    fi
    printf 'started\n'
}

stop_engine() {
    kill_pidfile "$BASE/bridge.pid" 'e1-ble-midi-bridge.sh'
    kill_pidfile "$BASE/picoloop.pid" 'picoloop_e1_headless'
    printf 'stopped\n'
}

case "${1:-}" in
    start|stop|restart)
        if ! acquire_lock; then
            printf 'control busy\n' >&2
            exit 1
        fi
        trap release_lock EXIT HUP INT TERM
        ;;
    *)
        echo "usage: $0 {start|stop|restart}" >&2
        exit 1
        ;;
esac

case "${1:-}" in
    start) start_engine ;;
    stop) stop_engine ;;
    restart)
        stop_engine
        sleep 1
        start_engine
        ;;
esac
