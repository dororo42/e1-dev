#!/bin/sh
# remotefmctl.sh - headless RemoteFM1 panel host for the E1 launcher.
#
#   remotefmctl.sh status
#   remotefmctl.sh start
#   remotefmctl.sh stop
#
# Runs e1-remotefm1 in the background.  It renders the 240x240 RemoteFM1 panel
# in C, encodes changes as TILES, and serves them to a LAN browser over SSE on
# port 18098.  The browser sends key/knob events back to the same process.
# Prints key=value lines and never prints credentials:
#   running=0|1 pid= port= url= error=
set -u
PATH=/usr/sbin:/sbin:/usr/bin:/bin:${PATH:-}
export PATH

SELF_DIR=$(cd "$(dirname "$0")" 2>/dev/null && pwd || :)
STATE=${E1_RFM_STATE:-/tmp/e1-remotefm1}
PORT=${E1_RFM_PORT:-18098}
BIN=${E1_REMOTEFM1:-$SELF_DIR/e1-remotefm1}
WEB=${E1_RFM_WEB:-$SELF_DIR/remotefm1/index.html}
PIDF="$STATE/pid"
LOG="$STATE/remotefm1.log"

mkdir -p "$STATE" 2>/dev/null || :
chmod 700 "$STATE" 2>/dev/null || :

die() { printf 'error=%s\n' "$1"; exit 1; }
pid() { sed -n '1p' "$PIDF" 2>/dev/null | tr -d ' \r\n'; }
alive() {
    p=$(pid)
    case "$p" in ''|*[!0-9]*) return 1 ;; esac
    kill -0 "$p" 2>/dev/null || return 1
    tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -q 'e1-remotefm1'
}
lan_ip() {
    ip -4 addr show 2>/dev/null | awk '/inet / {split($2,a,"/"); if(a[1]!="127.0.0.1") {print a[1]; exit}}'
}
url() {
    # LAN-open panel: no token in the URL, matching the other E1 web pages.
    ip=$(lan_ip)
    [ -n "$ip" ] || return 0
    printf 'http://%s:%s/' "$ip" "$PORT"
}

case "${1:-status}" in
    status)
        if alive; then
            printf 'running=1\npid=%s\nport=%s\nurl=%s\n' "$(pid)" "$PORT" "$(url)"
        else
            printf 'running=0\npid=\nport=%s\nurl=\n' "$PORT"
        fi
        ;;
    start)
        if alive; then
            printf 'running=1\npid=%s\nport=%s\nurl=%s\n' "$(pid)" "$PORT" "$(url)"
            exit 0
        fi
        [ -x "$BIN" ] || die no_binary
        # The MIDI FIFO has one reader: stop the drum/picoloop engines so the
        # SMC-PAD's notes light up the RemoteFM1 panel instead of being eaten
        # by drumd.
        [ -x "$SELF_DIR/stop-drum.sh" ] && sh "$SELF_DIR/stop-drum.sh" >/dev/null 2>&1 || :
        [ -x "$SELF_DIR/control.sh" ] && sh "$SELF_DIR/control.sh" stop >/dev/null 2>&1 || :
        # BLE-MIDI bridge (same script/filter as drummed) so SMC-PAD notes
        # reach /tmp/e1-drum-midi.fifo and light up the RemoteFM1 panel.
        cp "$SELF_DIR/../picoloop/tools/e1-ble-midi-bridge.sh" /tmp/e1-ble-midi-bridge.sh 2>/dev/null || :
        cp "$SELF_DIR/../picoloop/tools/e1-ble-midi-filter.awk" /tmp/e1-ble-midi-filter.awk 2>/dev/null || :
        chmod 755 /tmp/e1-ble-midi-bridge.sh /tmp/e1-ble-midi-filter.awk 2>/dev/null || :
        if [ -x /tmp/e1-ble-midi-bridge.sh ]; then
            : > "$SELF_DIR/remotefm-bridge.log" 2>/dev/null || :
            ( E1_MIDI_FIFO=/tmp/e1-drum-midi.fifo E1_BRIDGE_BASE=/tmp/e1-drum-bridge                 exec setsid nohup /tmp/e1-ble-midi-bridge.sh ) >>"$SELF_DIR/remotefm-bridge.log" 2>&1 &
            printf '%s\n' "$!" > "$SELF_DIR/drum-bridge.pid"
        fi
        # Mutually exclusive with the Drift mixer (same loopback device).
        if [ -x "$SELF_DIR/driftctl.sh" ]; then
            sh "$SELF_DIR/driftctl.sh" stop >/dev/null 2>&1 || :
        fi
        # No setsid: on busybox/util-linux setsid can fork when the caller is
        # a process-group leader, so $! would be the short-lived parent and
        # the pidfile would point at a dead process.  nohup + background gives
        # $! as the real binary pid; the CGI parent exits and init reparents it.
        E1_RFM_PORT="$PORT" E1_RFM_WEB="$WEB" \
            nohup "$BIN" </dev/null >>"$LOG" 2>&1 &
        p=$!
        printf '%s\n' "$p" > "$PIDF"
        n=0
        while [ "$n" -lt 20 ]; do
            sleep 0.2
            alive && break
            n=$((n + 1))
        done
        if alive; then
            printf 'running=1\npid=%s\nport=%s\nurl=%s\n' "$(pid)" "$PORT" "$(url)"
        else
            rm -f "$PIDF"
            die start_failed
        fi
        ;;
    stop)
        if alive; then
            p=$(pid)
            kill -TERM "$p" 2>/dev/null || :
            n=0
            while kill -0 "$p" 2>/dev/null && [ "$n" -lt 10 ]; do
                sleep 0.2
                n=$((n + 1))
            done
            kill -0 "$p" 2>/dev/null && kill -KILL "$p" 2>/dev/null || :
        fi
        if [ -f "$SELF_DIR/drum-bridge.pid" ]; then
            bp=$(cat "$SELF_DIR/drum-bridge.pid" 2>/dev/null || :)
            if [ -n "$bp" ]; then
                kill -TERM "$bp" 2>/dev/null || :
                n=0
                while kill -0 "$bp" 2>/dev/null && [ "$n" -lt 5 ]; do
                    sleep 0.2
                    n=$((n + 1))
                done
                kill -0 "$bp" 2>/dev/null && kill -KILL "$bp" 2>/dev/null || :
            fi
            rm -f "$SELF_DIR/drum-bridge.pid"
        fi
        for d in /proc/[0-9]*; do
            [ -d "$d" ] || continue
            p=${d#/proc/}
            [ "$p" = "$$" ] && continue
            c=$(cat "$d/comm" 2>/dev/null || :)
            case "$c" in e1-ble-midi-br*) ;; *) continue ;; esac
            if tr '\0' ' ' < "$d/cmdline" 2>/dev/null | grep -q 'e1-ble-midi-bridge.sh'; then
                kill -TERM "$p" 2>/dev/null || :
                kill -KILL "$p" 2>/dev/null || :
            fi
        done
        rm -f "$PIDF"
        printf 'running=0\npid=\nport=%s\nurl=\n' "$PORT"
        ;;
    *)
        die bad_action
        ;;
esac
