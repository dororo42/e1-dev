#!/bin/sh
set -eu

# E1 web drum machine (Stage C): start the sample drum daemon plus the BLE
# MIDI bridge, generate a short-lived access token, print the URL and a
# terminal QR code for scanning.
#
# The main picoloop engine must be stopped: both open the same ALSA device.
# LAN only: the HTTP server listens on the private wlan0/p2p0 addresses and
# this device has no WAN interface or port forwarding.  Use stop-drum.sh to
# return to the synth engine (control.sh start).

BASE=/mnt/sdcard/e1-linux/e1web
DRUM=/mnt/sdcard/e1-linux/drum
PORT=18080
TTL=${E1_DRUM_TTL:-1800}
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
    kill -TERM "$(cat "$BASE/drum-bridge.pid" 2>/dev/null || echo 0)" 2>/dev/null || :
    rm -f "$BASE/drum-bridge.pid"
fi
OLD=$(pidof drumd 2>/dev/null || :)
if [ -n "$OLD" ]; then
    kill -TERM $OLD 2>/dev/null || :
    sleep 1
    kill -KILL $OLD 2>/dev/null || :
fi
sleep 1

# 2. Short-lived token.  api.sh checks token.drum.exp (epoch seconds).
TOKEN=$(dd if=/dev/urandom bs=16 count=1 2>/dev/null | sha256sum | cut -c1-24)
[ -n "$TOKEN" ] || { echo "cannot generate token" >&2; exit 1; }
printf '%s\n' "$TOKEN" > "$BASE/token.drum"
chmod 600 "$BASE/token.drum"
printf '%s\n' $(( $(date +%s) + TTL )) > "$BASE/token.drum.exp"

# 3. HTTP server (inetd) and the runtime FIFOs.
sh "$BASE/start.sh" >/dev/null 2>&1 || :
rm -f "$CMD" "$FIFO" /tmp/e1-drum-state.json
mkfifo "$CMD" "$FIFO"

# 4. Drum daemon.  /tmp is RAM: the state file is cheap to rewrite per hit.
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

# 5. BLE MIDI bridge -> drumd.  Same bridge/filter as the synth path, with a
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

# 6. Reachable address + QR.
IP=$(ip -4 addr show wlan0 2>/dev/null | sed -n 's/.*inet \([0-9.]*\).*/\1/p' | head -1)
[ -n "$IP" ] || IP=192.168.2.194
URL="http://$IP:$PORT/$TOKEN/drum"

echo "E1 DRUM ready"
echo "  url   : $URL"
echo "  token : (short-lived, ${TTL}s, also printed as QR below)"
echo "  kit   : $KIT   device: $DEV"
echo "  stop  : sh $BASE/stop-drum.sh"
echo
"$DRUM/e1qr" "$URL"
