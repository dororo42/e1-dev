#!/bin/sh
set -eu

BASE=/mnt/sdcard/e1-linux/e1web

# Start the web control plane first so token/auth files exist before audio starts.
sh "$BASE/start.sh" >"$BASE/headless-start.log" 2>&1

# Start audio engine + BLE MIDI bridge once. Web STOP remains effective; this
# launcher does not supervise/restart them automatically.
sh "$BASE/control.sh" start >"$BASE/headless-engine.log" 2>&1

# Keep SogouLunchProbe.sh / inittab from respawning a short-lived process.
while true; do
    sleep 3600
done
