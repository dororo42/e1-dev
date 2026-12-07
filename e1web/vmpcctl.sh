#!/bin/sh
# vmpcctl.sh - start/stop the VMPC headless audio engine for the E1 launcher.
#
#   vmpcctl.sh status
#   vmpcctl.sh start
#   vmpcctl.sh stop
#
# Backend: vmpc-headless, an aarch64 cross-built ALSA host for the VMPC2000XL
# sampler core (no GUI, audio only).  It renders to an ALSA playback device
# (default hw:0,0) and is driven by BLE/raw MIDI over a FIFO.  There is NO LAN
# port: this is a local audio engine, like drumd/picoloop, not a web server.
#
# Isolation from drum/picoloop (never touch their FIFO/process):
#   * own state dir /tmp/e1-vmpc.
#   * --midi-fifo / --ctl-fifo point at VMPC-only paths, never the drum FIFO
#     (/tmp/e1-drum-midi.fifo is the vmpc-headless built-in default, so it is
#     always overridden here).
#   * process identity is matched by cmdline vmpc-headless AND environ
#     E1_VMPC_MARKER=1, so leftover cleanup can never kill another engine.
#
# Deployment reality: the binary, its sysroot libs (libasound/glibc-2.26) and
# the documents (sound/project data) must be present on the device.  Until
# then `start` reports error=no_server / bad_root and the button shows 失败.
#
# Prints key=value lines, never credentials:
#   running=0|1 pid= alsa= root= released=0|1 error=CODE
# Exit 0 when the requested state holds, 1 otherwise.
set -u
PATH=/usr/sbin:/sbin:/usr/bin:/bin:${PATH:-}
export PATH

STATE=${E1_VMPC_STATE:-/tmp/e1-vmpc}
DATA=${E1_VMPC_DATA:-/mnt/sdcard/e1-linux/vmpc/documents}
ALSA=${E1_VMPC_ALSA:-hw:0,0}
MIDI=${E1_VMPC_MIDI_FIFO:-/tmp/e1-vmpc-midi.fifo}
CTL=${E1_VMPC_CTL_FIFO:-/tmp/e1-vmpc-ctl.fifo}
PIDF="$STATE/pid"
ENVF="$STATE/env"
LOG="$STATE/vmpc.log"

SELF_DIR=$(cd "$(dirname "$0")" 2>/dev/null && pwd || :)
BIN=${E1_VMPC_BIN:-}
[ -n "$BIN" ] || BIN="$SELF_DIR/vmpc-headless"

mkdir -p "$STATE" 2>/dev/null || :
chmod 700 "$STATE" 2>/dev/null || :

die() { printf 'error=%s\n' "$1"; exit 1; }
kv() { sed -n "s/^$1=//p" "$ENVF" 2>/dev/null | head -1 | tr -d '\r'; }

# True only for OUR vmpc-headless instance: cmdline matches AND environ carries
# the VMPC marker.  drumd/picoloop/e1rs never match, so cleanup is safe.
is_vmpc() {
    rp=$1
    rc=$(tr '\0' ' ' < "/proc/$rp/cmdline" 2>/dev/null || :)
    case "$rc" in *vmpc-headless*) ;; *) return 1 ;; esac
    tr '\0' '\n' < "/proc/$rp/environ" 2>/dev/null | grep -q "^E1_VMPC_MARKER=1$"
}

running_pid() {
    [ -f "$PIDF" ] || return 1
    rp=$(cat "$PIDF" 2>/dev/null || :)
    case "$rp" in ''|*[!0-9]*) return 1 ;; esac
    kill -0 "$rp" 2>/dev/null || return 1
    is_vmpc "$rp" || return 1
    printf '%s' "$rp"; return 0
}

leftover_pids() {
    for d in /proc/[0-9]*; do
        lp=${d#/proc/}
        [ "$lp" = "$$" ] && continue
        [ -r "$d/cmdline" ] || continue
        lc=$(tr '\0' ' ' <"$d/cmdline" 2>/dev/null || :)
        case "$lc" in *vmpc-headless*) ;; *) continue ;; esac
        is_vmpc "$lp" && printf '%s\n' "$lp"
    done
}

clean_leftovers() {
    cpids=$(leftover_pids)
    [ -n "$cpids" ] || return 0
    printf '[vmpcctl] cleaning leftover vmpc-headless: %s\n' "$(echo $cpids)" >>"$LOG" 2>/dev/null || :
    for cp in $cpids; do kill -TERM "$cp" 2>/dev/null || :; done
    cn=0
    while [ "$cn" -lt 3 ]; do
        calive=
        for cp in $cpids; do kill -0 "$cp" 2>/dev/null && calive=1; done
        [ -z "$calive" ] && break
        sleep 1
        cn=$((cn + 1))
    done
    for cp in $cpids; do kill -KILL "$cp" 2>/dev/null || :; done
    sleep 1
    [ -z "$(leftover_pids)" ]
}

emit_up() {
    printf 'running=1\npid=%s\nalsa=%s\nroot=%s\n' "$1" "$ALSA" "$DATA"
}

do_start() {
    if p=$(running_pid); then
        emit_up "$p"; return 0
    fi
    rm -f "$PIDF" "$ENVF"
    clean_leftovers || die leftover_stuck
    [ -x "$BIN" ] || die no_server
    [ -d "$DATA" ] || die bad_root

    : >"$LOG" 2>/dev/null || :
    # Audio engine: no LAN bind, no port.  VMPC-only FIFO paths are created by
    # vmpc-headless itself (mkfifo); they never collide with the drum FIFO.
    if command -v setsid >/dev/null 2>&1; then
        setsid sh -c 'echo $$ >"$1"; shift; exec "$@"' sh "$PIDF" \
            env E1_VMPC_MARKER=1 \
            "$BIN" --device="$ALSA" --documents="$DATA" \
                   --midi-fifo="$MIDI" --ctl-fifo="$CTL" \
                   --fifo-format=ble --duration=0 \
            >>"$LOG" 2>&1 </dev/null &
    else
        sh -c 'echo $$ >"$1"; shift; exec "$@"' sh "$PIDF" \
            env E1_VMPC_MARKER=1 \
            "$BIN" --device="$ALSA" --documents="$DATA" \
                   --midi-fifo="$MIDI" --ctl-fifo="$CTL" \
                   --fifo-format=ble --duration=0 \
            >>"$LOG" 2>&1 </dev/null &
    fi
    sleep 1
    if p=$(running_pid); then
        printf 'alsa=%s\nroot=%s\n' "$ALSA" "$DATA" >"$ENVF"
        emit_up "$p"; return 0
    fi
    reason=$(tail -n 2 "$LOG" 2>/dev/null | tr '\n' ' ' || :)
    printf '[vmpcctl] start failed: %s\n' "$reason" >>"$LOG" 2>/dev/null || :
    p=$(cat "$PIDF" 2>/dev/null || :)
    case "$p" in ''|*[!0-9]*) ;; *)
        kill -TERM -"$p" 2>/dev/null || kill -TERM "$p" 2>/dev/null || :
        kill -KILL -"$p" 2>/dev/null || kill -KILL "$p" 2>/dev/null || : ;;
    esac
    rm -f "$PIDF"
    die start_failed
}

do_stop() {
    p=$(running_pid) || p=
    if [ -z "$p" ]; then
        rm -f "$PIDF" "$ENVF"
        clean_leftovers || :
        printf 'running=0\nalsa=%s\nroot=%s\nreleased=1\n' "$ALSA" "$DATA"; return 0
    fi
    kill -TERM -"$p" 2>/dev/null || kill -TERM "$p" 2>/dev/null || :
    n=0
    while [ "$n" -lt 5 ] && kill -0 "$p" 2>/dev/null; do sleep 1; n=$((n + 1)); done
    if kill -0 "$p" 2>/dev/null; then
        kill -KILL -"$p" 2>/dev/null || kill -KILL "$p" 2>/dev/null || :
        sleep 1
    fi
    clean_leftovers || :
    rm -f "$PIDF" "$ENVF"
    released=1
    kill -0 "$p" 2>/dev/null && released=0
    printf 'running=0\nalsa=%s\nroot=%s\nreleased=%s\n' "$ALSA" "$DATA" "$released"
    [ "$released" = 1 ] || { printf 'error=stop_failed\n'; return 1; }
    return 0
}

cmd=${1:-status}
shift 2>/dev/null || :
case "$cmd" in
    status)
        if p=$(running_pid); then
            emit_up "$p"
        else
            printf 'running=0\nalsa=%s\nroot=%s\n' "$ALSA" "$DATA"
        fi
        ;;
    start) do_start ;;
    stop)  do_stop ;;
    *)     die bad_action ;;
esac