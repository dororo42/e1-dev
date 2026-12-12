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

# Kill processes whose /proc/pid/comm starts with $2 and whose cmdline
# contains $1.  Needed because setsid can detach the real worker from the pid
# recorded by the shell ($!), and because a bridge/engine can outlive a stale
# pidfile.  Matching comm (not just cmdline) keeps a caller such as
# `sh -c '... picoloop_e1_headless ...'` from killing itself.
kill_strays() {
    needle=$1
    prefix=$2
    for d in /proc/[0-9]*; do
        [ -d "$d" ] || continue
        p=${d#/proc/}
        [ "$p" = "$$" ] && continue
        c=$(cat "$d/comm" 2>/dev/null || :)
        case "$c" in
            "$prefix"*) ;;
            *) continue ;;
        esac
        if tr '\0' ' ' < "$d/cmdline" 2>/dev/null | grep -q "$needle"; then
            kill -TERM "$p" 2>/dev/null || :
        fi
    done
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
    # drumd opens the same ALSA device.  The API path stops it first, but a
    # direct `control.sh start` must free the card too, or both engines run.
    if pidof drumd >/dev/null 2>&1 && [ -x "$BASE/stop-drum.sh" ]; then
        sh "$BASE/stop-drum.sh" >/dev/null 2>&1 || :
    fi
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
        # Stale pidfile or an untracked setsid child: clear all of them so
        # only one engine can own hw:0,0.
        kill_strays picoloop_e1_headless picoloop_e1_h
        sleep 1
        : >"$BASE/picoloop.log" 2>/dev/null || :
        (
            cd "$AUDIO"
            exec setsid nohup ./picoloop_e1_headless
        ) >>"$BASE/picoloop.log" 2>&1 &
        PLPID=$!
        printf '%s\n' "$PLPID" > "$BASE/picoloop.pid"
        # P0-2: the engine logs one line per xrun/scene change and outlives both
        # this CGI request and the launcher watchdog, so cap it for its lifetime.
        # Truncate + `>>` (not `>`) keeps the writer on O_APPEND, which is what
        # makes an in-place trim free space instead of punching a sparse hole.
        [ -f "$BASE/logcap.sh" ] && setsid sh "$BASE/logcap.sh" "$PLPID" \
            "$BASE/picoloop.log" "${E1_LOG_MAX:-262144}" "${E1_LOG_KEEP:-65536}" \
            </dev/null >/dev/null 2>&1 &
        # A freshly started headless engine must be silent until the user
        # presses PLAY (web button or pad CC27).  The rebuilt binary already
        # defaults to stopped; this also covers older binaries.
        # Go through setsid+sh, not a `( ... ) &` subshell: a fork of this
        # script inherits the high fds of api.sh's sout=$( control.sh ... )
        # substitution pipe, and a fifo with no reader blocks in open() forever,
        # so the CGI would never answer (see the cap_log_loop note above and
        # vmpcctl.sh).  An exec'd child drops those fds (CLOEXEC) for free.
        play_done=$BASE/.play0.done.$$
        rm -f "$play_done"
        setsid sh -c 'sleep 1; printf "play 0\n" >"$1"; : >"$2"' \
            sh "$CMD_FIFO" "$play_done" </dev/null >/dev/null 2>&1 &
        play_writer=$!
        setsid sh -c 'sleep 4; [ -f "$1" ] || kill -KILL "$2" 2>/dev/null || :; rm -f "$1"' \
            sh "$play_done" "$play_writer" </dev/null >/dev/null 2>&1 &
    fi

    sleep 2
    if pid_valid "$BASE/bridge.pid" 'e1-ble-midi-bridge.sh'; then
        printf 'bridge already running\n'
    else
        # One bridge only: drop any untracked instance before starting.
        kill_strays e1-ble-midi-bridge.sh e1-ble-midi-br
        sleep 1
        # Run from RAM: busybox ash re-reads the script from disk while the
        # supervisor loop runs, and /mnt/sdcard has logged ext2 read errors.
        cp "$AUDIO/tools/e1-ble-midi-bridge.sh" /tmp/e1-ble-midi-bridge.sh
        chmod 755 /tmp/e1-ble-midi-bridge.sh
        cp "$AUDIO/tools/e1-ble-midi-filter.awk" /tmp/e1-ble-midi-filter.awk
        chmod 644 /tmp/e1-ble-midi-filter.awk
        : >"$BASE/bridge.log" 2>/dev/null || :
        (
            exec setsid nohup /tmp/e1-ble-midi-bridge.sh
        ) >>"$BASE/bridge.log" 2>&1 &
        BGPID=$!
        printf '%s\n' "$BGPID" > "$BASE/bridge.pid"
        [ -f "$BASE/logcap.sh" ] && setsid sh "$BASE/logcap.sh" "$BGPID" \
            "$BASE/bridge.log" "${E1_LOG_MAX:-262144}" "${E1_LOG_KEEP:-65536}" \
            </dev/null >/dev/null 2>&1 &
    fi
    printf 'started\n'
}

stop_engine() {
    kill_pidfile "$BASE/bridge.pid" 'e1-ble-midi-bridge.sh'
    kill_pidfile "$BASE/picoloop.pid" 'picoloop_e1_headless'
    # Safety net for stale pidfiles: a stop request must always free the
    # sound card and cut MIDI injection.
    kill_strays e1-ble-midi-bridge.sh e1-ble-midi-br
    kill_strays picoloop_e1_headless picoloop_e1_h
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
