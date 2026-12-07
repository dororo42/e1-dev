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
KIT=${E1_DRUM_KIT:-r808}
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
(
    cd "$DRUM"
    exec setsid nohup ./drumd --device "$DEV" --base "$DRUM" --kit "$KIT"
) >"$BASE/drumd.log" 2>&1 &
printf '%s\n' "$!" > "$BASE/drumd.pid"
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
    (
        E1_MIDI_FIFO="$FIFO" E1_BRIDGE_BASE=/tmp/e1-drum-bridge \
            exec setsid nohup /tmp/e1-ble-midi-bridge.sh
    ) >"$BASE/drum-bridge.log" 2>&1 &
    printf '%s\n' "$!" > "$BASE/drum-bridge.pid"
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
