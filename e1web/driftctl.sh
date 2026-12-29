#!/bin/sh
# driftctl.sh - headless Drift ambient mixer host for the E1 launcher.
#
#   driftctl.sh status
#   driftctl.sh start
#   driftctl.sh stop
#
# Runs driftd in the background: decodes the Drift MP3 segments once to a PCM
# cache, mixes up to 8 layers with crossfades, and plays directly to the E1
# speaker codec hw:0,0 (E1_DRIFT_PCM override) — bypassing the vendor LADSPA
# EQ/DRC on hw:7,1,0->hw:0,0 which distorts Drift's broadband ambient PCM.
# Mutually exclusive with the RemoteFM1 panel host on the speaker path.
# Prints key=value lines and never prints credentials:
#   running=0|1 pid= port= url= error=
set -u
PATH=/usr/sbin:/sbin:/usr/bin:/bin:${PATH:-}
export PATH

SELF_DIR=$(cd "$(dirname "$0")" 2>/dev/null && pwd || :)
STATE=${E1_DRIFT_STATE:-/tmp/e1-drift}
PORT=${E1_DRIFT_PORT:-18099}
BIN=${E1_DRIFT_BIN:-$SELF_DIR/drift/driftd}
PIDF="$STATE/pid"
LOG="$STATE/driftd.log"

mkdir -p "$STATE" 2>/dev/null || :
chmod 700 "$STATE" 2>/dev/null || :

die() { printf 'error=%s\n' "$1"; exit 1; }
pid() { sed -n '1p' "$PIDF" 2>/dev/null | tr -d ' \r\n'; }
alive() {
    p=$(pid)
    # P2-04: numeric + /proc cmdline ownership check before signalling anything
    case "$p" in ''|*[!0-9]*) return 1 ;; esac
    kill -0 "$p" 2>/dev/null || return 1
    tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -q driftd
}

case "${1:-status}" in
    stop)
        p=$(pid)
        case "$p" in ''|*[!0-9]*) p= ;; esac
        if [ -n "$p" ] && kill -0 "$p" 2>/dev/null \
           && tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -q driftd; then
            kill -TERM "$p" 2>/dev/null || :
            i=0
            while kill -0 "$p" 2>/dev/null && [ $i -lt 30 ]; do sleep 0.2; i=$((i+1)); done
            kill -KILL "$p" 2>/dev/null || :
        fi
        rm -f "$PIDF"
        printf 'running=0\n'
        ;;
    start)
        alive && { printf 'running=1 pid=%s port=%s url=http://0.0.0.0:%s/\n' "$(pid)" "$PORT" "$PORT"; exit 0; }
        [ -x "$BIN" ] || die "missing_driftd"
        # Mutually exclusive with the RemoteFM1 panel host (same loopback).
        if [ -x "$SELF_DIR/remotefmctl.sh" ]; then
            sh "$SELF_DIR/remotefmctl.sh" stop >/dev/null 2>&1 || :
        fi
        rm -f "$PIDF"
        (
            export E1_DRIFT_PORT="$PORT"
            export E1_DRIFT_PCM="${E1_DRIFT_PCM:-hw:0,0}"
            nohup "$BIN" </dev/null >>"$LOG" 2>&1 &
            echo $! > "$PIDF"
        )
        sleep 1
        alive || die "start_failed"
        printf 'running=1 pid=%s port=%s url=http://0.0.0.0:%s/\n' "$(pid)" "$PORT" "$PORT"
        ;;
    status)
        if alive; then
            printf 'running=1 pid=%s port=%s url=http://0.0.0.0:%s/\n' "$(pid)" "$PORT" "$PORT"
        else
            printf 'running=0 pid= port=%s url= error=not_running\n' "$PORT"
        fi
        ;;
    *)
        die "usage_driftctl"
        ;;
esac
