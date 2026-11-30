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

bluetoothctl connect "$MAC" >/dev/null 2>&1 || true
sleep 1

{
    printf 'menu gatt\n'
    printf 'select-attribute %s\n' "$CHAR"
    printf 'notify on\n'
    sleep 1000000
} | bluetoothctl >>"$LOG" 2>&1 &
BT=$!

gdbus monitor --system --dest org.bluez 2>/dev/null | awk -v path="$CHAR" '
    index($0, path) { inpath = 1 }
    inpath && /array of bytes \[/ { inbytes = 1; hex = ""; next }
    inbytes && /^[[:space:]]*\]/ {
        if (hex != "") print hex
        inbytes = 0
        hex = ""
        inpath = 0
        next
    }
    inbytes {
        line = $0
        if (line ~ /^[[:space:]]*[0-9a-fA-F][0-9a-fA-F]([[:space:]]+[0-9a-fA-F][0-9a-fA-F])*[[:space:]]*$/) {
            gsub(/[^0-9a-fA-F]/, "", line)
            hex = hex line
        }
    }
' | while IFS= read -r hex; do
    printf '%s' "$hex" | xxd -r -p >>"$FIFO"
done &
PIPE=$!

cleanup() {
    kill "$BT" "$PIPE" 2>/dev/null || :
}
trap cleanup EXIT INT TERM
wait
