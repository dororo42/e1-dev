#!/bin/sh
set -eu

# E1 web drum machine (Stage C): start the sample drum daemon plus the BLE
# MIDI bridge, print the token-free root URL and a terminal QR code.
#
# The main picoloop engine must be stopped: both open the same ALSA device.
# LAN only: root web access has no token; keep port 18080 on a trusted LAN.
# Use stop-drum.sh to return to the synth engine (control.sh start).

BASE=/mnt/sdcard/e1-linux/e1web
DRUM=/mnt/sdcard/e1-linux/drum
PORT=18080
KIT=${E1_DRUM_KIT:-dmx}   # fresh start; api.sh passes the last kit played via E1_DRUM_KIT
DEV=${E1_DRUM_DEVICE:-hw:0,0}   # speaker codec; `default` here routes into snd-aloop
FIFO=/tmp/e1-drum-midi.fifo
CMD=/tmp/e1-drum.cmd

mkdir -p "$BASE" "$DRUM"
[ -x "$DRUM/drumd" ] || { echo "missing $DRUM/drumd" >&2; exit 1; }
[ -x "$DRUM/e1qr" ] || { echo "missing $DRUM/e1qr" >&2; exit 1; }
[ -d "$DRUM/samples/$KIT" ] || { echo "missing samples for kit $KIT" >&2; exit 1; }

# 1. Stop the synth engine (frees ALSA) and any previous drum daemon.
if [ -x "$BASE/control.sh" ]; then
    sh "$BASE/control.sh" stop >/dev/null 2>&1 || :
fi
if [ -f "$BASE/drum-bridge.pid" ]; then
    BP=$(cat "$BASE/drum-bridge.pid" 2>/dev/null || :)
    # Never fall back to pid 0: `kill -TERM 0` signals this script's whole
    # process group, which includes the inetd/api.sh request that called it.
    [ -n "$BP" ] && kill -TERM "$BP" 2>/dev/null || :
    rm -f "$BASE/drum-bridge.pid"
fi
OLD=$(pidof drumd 2>/dev/null || :)
if [ -n "$OLD" ]; then
    kill -TERM $OLD 2>/dev/null || :
    sleep 1
    kill -KILL $OLD 2>/dev/null || :
fi
sleep 1

# 2. HTTP server (inetd) and the runtime FIFOs.
sh "$BASE/start.sh" >/dev/null 2>&1 || :
rm -f "$CMD" "$FIFO" /tmp/e1-drum-state.json
mkfifo "$CMD" "$FIFO"

# 3. Drum daemon.  /tmp is RAM: the state file is cheap to rewrite per hit.
#
# Log ceiling (P0-2): drumd logs one line per event/underrun and is meant to run
# for days, so the log is truncated here and then opened for APPEND, and
# logcap.sh trims it in place for as long as the daemon lives.  Truncate + `>>`
# is deliberate: with a plain `>` the writer keeps a non-append file offset, so
# trimming the file would make the next write punch a sparse hole instead of
# freeing space.  /tmp/e1-drum-state.json is not a log and is never touched by
# either: its mtime is the launcher idle keep-alive (api.sh activity_now).
LOGCAP="$BASE/logcap.sh"
LOG_MAX=${E1_DRUM_LOG_MAX:-262144}
LOG_KEEP=${E1_DRUM_LOG_KEEP:-65536}
case "$LOG_MAX" in ''|*[!0-9]*) LOG_MAX=262144 ;; esac
case "$LOG_KEEP" in ''|*[!0-9]*) LOG_KEEP=65536 ;; esac
: >"$BASE/drumd.log" 2>/dev/null || :
(
    cd "$DRUM"
    exec setsid nohup ./drumd --device "$DEV" --base "$DRUM" --kit "$KIT"
) >>"$BASE/drumd.log" 2>&1 &
DPID=$!
printf '%s\n' "$DPID" > "$BASE/drumd.pid"
if [ -f "$LOGCAP" ]; then
    setsid sh "$LOGCAP" "$DPID" "$BASE/drumd.log" "$LOG_MAX" "$LOG_KEEP" \
        </dev/null >/dev/null 2>&1 &
fi
sleep 1
if ! kill -0 "$(cat "$BASE/drumd.pid")" 2>/dev/null; then
    echo "drumd failed to start:" >&2
    tail -5 "$BASE/drumd.log" >&2
    exit 1
fi

# 4. BLE MIDI bridge -> drumd.  Same bridge/filter as the synth path, with a
#    different output FIFO.  RAM copies protect against sdcard read errors.
cp "$DRUM/../picoloop/tools/e1-ble-midi-bridge.sh" /tmp/e1-ble-midi-bridge.sh 2>/dev/null || :
cp "$DRUM/../picoloop/tools/e1-ble-midi-filter.awk" /tmp/e1-ble-midi-filter.awk 2>/dev/null || :
chmod 755 /tmp/e1-ble-midi-bridge.sh 2>/dev/null || :
if [ ! -x /tmp/e1-ble-midi-bridge.sh ]; then
    echo "warning: MIDI bridge script missing, web pads still work" >&2
else
    : >"$BASE/drum-bridge.log" 2>/dev/null || :
    (
        E1_MIDI_FIFO="$FIFO" E1_BRIDGE_BASE=/tmp/e1-drum-bridge \
            exec setsid nohup /tmp/e1-ble-midi-bridge.sh
    ) >>"$BASE/drum-bridge.log" 2>&1 &
    BRPID=$!
    printf '%s\n' "$BRPID" > "$BASE/drum-bridge.pid"
    if [ -f "$LOGCAP" ]; then
        # The supervisor re-execs into the bridge, so $! is the long-lived pid.
        setsid sh "$LOGCAP" "$BRPID" "$BASE/drum-bridge.log" "$LOG_MAX" "$LOG_KEEP" \
            </dev/null >/dev/null 2>&1 &
    fi
fi

# 5. Reachable root address + QR; never guess an address.
IP=
for iface in wlan0 p2p0 usb0; do
    IP=$(ip -4 addr show "$iface" 2>/dev/null | sed -n 's/.*inet \([0-9.]*\).*/\1/p' | head -1 || :)
    [ -n "$IP" ] || IP=$(ifconfig "$iface" 2>/dev/null | sed -n 's/.*inet addr:\([0-9.]*\).*/\1/p' | head -1 || :)
    [ -n "$IP" ] || IP=$(ifconfig "$iface" 2>/dev/null | sed -n 's/.*inet \([0-9.]*\).*/\1/p' | head -1 || :)
    case "$IP" in
        ''|0.0.0.0|127.*|169.254.*) IP= ;;
        *) break ;;
    esac
done
URL=
if [ -n "$IP" ]; then
    URL="http://$IP:$PORT/"
fi

echo "E1 DRUM ready"
echo "  url   : ${URL:-unavailable (no LAN IPv4 address; connect WiFi and retry)}"
echo "  kit   : $KIT   device: $DEV"
echo "  stop  : sh $BASE/stop-drum.sh"
if [ -n "$URL" ]; then
    echo
    "$DRUM/e1qr" "$URL"
fi
