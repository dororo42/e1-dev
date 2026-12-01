#!/bin/sh
set -eu

MAC=57:05:F9:DA:62:17
CHAR=/org/bluez/hci0/dev_57_05_F9_DA_62_17/service0070/char0071
CHAR_SHORT=/service0070/char0071
FIFO=${E1_MIDI_FIFO:-/tmp/e1-picoloop-midi.fifo}
# Runtime files live in RAM: /mnt/sdcard (ext2 on eMMC) has logged read
# errors, and a failed mkfifo/append must not kill the supervisor.
BASE=${E1_BRIDGE_BASE:-/tmp/e1-bridge}
LOG=$BASE/ble-midi-bridge.log
HEXLOG=$BASE/ble-midi-hex.log
CTRL=$BASE/ble-midi-btctl.in

mkdir -p "$BASE"
# Never recreate an existing FIFO: a running picoloop holds the old inode.
if [ ! -p "$FIFO" ]; then
    rm -f "$FIFO"
    mkfifo "$FIFO"
fi

CMD=
PIPE=
cleanup() {
    [ -n "$CMD" ] && kill "$CMD" 2>/dev/null || :
    [ -n "$PIPE" ] && kill "$PIPE" 2>/dev/null || :
    CMD=
    PIPE=
}
trap cleanup EXIT
trap 'cleanup; exit 0' INT TERM

run_once() {
    rm -f "$CTRL"
    mkfifo "$CTRL" || return 1

    {
        printf 'connect %s\n' "$MAC"
        sleep 3
        printf 'menu gatt\n'
        printf 'select-attribute %s\n' "$CHAR"
        printf 'notify on\n'
        sleep 1000000
    } >"$CTRL" &
    CMD=$!

    bluetoothctl <"$CTRL" 2>&1 | tee -a "$LOG" | awk -v want="$CHAR_SHORT" '
        {
            line = $0
            if (index(line, "Value:") && index(line, want)) {
                seen = 1
                next
            }
            if (seen) {
                sub(/^.*#/, "", line)
                n = split(line, a, /[[:space:]]+/)
                hex = ""
                for (i = 1; i <= n; i++) {
                    if (a[i] ~ /^[0-9a-fA-F][0-9a-fA-F]$/) hex = hex a[i]
                    else if (hex != "") break
                }
                if (hex != "") print hex
                seen = 0
            }
        }
    ' | while IFS= read -r hex; do
        printf '%s\n' "$hex" >>"$HEXLOG"
        rest=$hex
        while [ -n "$rest" ]; do
            byte=${rest%${rest#??}}
            rest=${rest#??}
            dec=$((0x$byte))
            oct=$(printf '%03o' "$dec")
            printf "\\$oct" >>"$FIFO"
        done
    done &
    PIPE=$!

    wait "$PIPE"
}

# Supervisor loop: if bluetoothctl exits (BLE disconnect, BlueZ restart),
# respawn it so MIDI input does not die silently. Transient failures (e.g.
# FIFO errors) retry instead of killing the bridge.
while :; do
    run_once || :
    cleanup
    sleep 2
done
