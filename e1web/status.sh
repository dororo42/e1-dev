#!/bin/sh
set -eu

BASE=/mnt/sdcard/e1-linux/e1web
AUDIO=/mnt/sdcard/e1-linux/picoloop
TRIG=/tmp/e1-picoloop-triggers.log
HEX=${E1_BRIDGE_HEXLOG:-/tmp/e1-bridge/ble-midi-hex.log}

pid_of() {
    f=$1
    needle=$2
    if [ -f "$f" ]; then
        p=$(cat "$f" 2>/dev/null || :)
        if [ -n "$p" ] && kill -0 "$p" 2>/dev/null && tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -q "$needle"; then
            printf '%s\n' "$p"
            return
        fi
    fi
    printf '0\n'
}

line_count() {
    if [ -f "$1" ]; then
        wc -l < "$1" | tr -d ' '
    else
        printf '0\n'
    fi
}

PICOPID=$(pid_of "$BASE/picoloop.pid" 'picoloop_e1_headless')
BRIDGEPID=$(pid_of "$BASE/bridge.pid" 'e1-ble-midi-bridge.sh')
INETDPID=$(pid_of "$BASE/inetd.pid" '/usr/sbin/inetd')
PCM=$(sed -n 's/^state: //p' /proc/asound/card0/pcm0p/sub0/status 2>/dev/null | head -1 || :)
[ -n "$PCM" ] || PCM=UNKNOWN
TRIGGERS=$(line_count "$TRIG")
MIDIHEX=$(line_count "$HEX")
LAST_MIDI=$(tail -n 1 "$HEX" 2>/dev/null | tr -d '\r\n' || :)
[ -n "$LAST_MIDI" ] || LAST_MIDI=none
LAST_TRIGGER=$(tail -n 1 "$TRIG" 2>/dev/null | tr -d '\r\n' || :)
[ -n "$LAST_TRIGGER" ] || LAST_TRIGGER=none
UPTIME=$(cat /proc/uptime 2>/dev/null | cut -d. -f1 || printf '0')

printf 'picoloop_pid=%s\n' "$PICOPID"
printf 'bridge_pid=%s\n' "$BRIDGEPID"
printf 'inetd_pid=%s\n' "$INETDPID"
printf 'pcm_state=%s\n' "$PCM"
printf 'midi_packets=%s\n' "$MIDIHEX"
printf 'trigger_events=%s\n' "$TRIGGERS"
printf 'last_midi=%s\n' "$LAST_MIDI"
printf 'last_trigger=%s\n' "$LAST_TRIGGER"
printf 'uptime_s=%s\n' "$UPTIME"
printf 'addrs='
ifconfig 2>/dev/null | sed -n 's/.*inet addr:\([^ ]*\).*/\1/p' | tr '\n' ' '
printf '\n'
