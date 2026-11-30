#!/bin/sh
set -eu

BASE=/mnt/sdcard/e1-linux/e1web
AUDIO=/mnt/sdcard/e1-linux/picoloop
TRIG=/tmp/e1-picoloop-triggers.log
HEX="$AUDIO/ble-midi-hex.log"

pid_of() {
    f=$1
    if [ -f "$f" ]; then
        p=$(cat "$f" 2>/dev/null || :)
        if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then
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

PICOPID=$(pid_of "$BASE/picoloop.pid")
BRIDGEPID=$(pid_of "$BASE/bridge.pid")
INETDPID=$(pid_of "$BASE/inetd.pid")
PCM=$(sed -n 's/^state: //p' /proc/asound/card0/pcm0p/sub0/status 2>/dev/null | head -1 || :)
[ -n "$PCM" ] || PCM=UNKNOWN
TRIGGERS=$(line_count "$TRIG")
MIDIHEX=$(line_count "$HEX")
UPTIME=$(cat /proc/uptime 2>/dev/null | cut -d. -f1 || printf '0')

printf 'picoloop_pid=%s\n' "$PICOPID"
printf 'bridge_pid=%s\n' "$BRIDGEPID"
printf 'inetd_pid=%s\n' "$INETDPID"
printf 'pcm_state=%s\n' "$PCM"
printf 'midi_packets=%s\n' "$MIDIHEX"
printf 'trigger_events=%s\n' "$TRIGGERS"
printf 'uptime_s=%s\n' "$UPTIME"
printf 'addrs='
ifconfig 2>/dev/null | sed -n 's/.*inet addr:\([^ ]*\).*/\1/p' | tr '\n' ' '
printf '\n'
