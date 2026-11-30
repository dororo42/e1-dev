#!/bin/sh
set -eu

MAC=57:05:F9:DA:62:17
CHAR=/org/bluez/hci0/dev_57_05_F9_DA_62_17/service0070/char0071
FIFO=/tmp/e1-picoloop-midi.fifo
BASE=/mnt/sdcard/e1-linux/picoloop
LOG=$BASE/ble-midi-bridge.log

mkdir -p "$BASE"
if [ ! -p "$FIFO" ]; then
    rm -f "$FIFO"
    mkfifo "$FIFO"
fi

{
    printf 'connect %s\n' "$MAC"
    sleep 3
    printf 'menu gatt\n'
    printf 'select-attribute %s\n' "$CHAR"
    printf 'notify on\n'
    sleep 1000000
} | bluetoothctl >>"$LOG" 2>&1 &
BT=$!

gdbus monitor --system --dest org.bluez 2>/dev/null | awk -v path="$CHAR" '
    index($0, path) && index($0, "Value") && index($0, "@ay [") {
        line = $0
        sub(/^.*@ay \[/, "", line)
        sub(/\].*$/, "", line)
        gsub(/0x/, "", line)
        gsub(/[^0-9a-fA-F]/, "", line)
        if (line != "") print line
    }
' | while IFS= read -r hex; do
    printf '%s\n' "$hex" >>"$BASE/ble-midi-hex.log"
    printf '%s' "$hex" | xxd -r -p >>"$FIFO"
done &
PIPE=$!

cleanup() {
    kill "$BT" "$PIPE" 2>/dev/null || :
}
trap cleanup EXIT INT TERM
wait
