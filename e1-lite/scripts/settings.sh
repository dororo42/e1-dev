#!/bin/sh
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin

case "${1:-status}" in
    volume)
        value=${2:-}
        case "$value" in ''|*[!0-9]*) printf '{"error":"bad_value"}'; exit 0 ;; esac
        [ "$value" -le 100 ] || value=100
        amixer -c 0 sset Master "$value%" >/dev/null 2>&1 || :
        printf '{"volume":%s}' "$value"
        ;;
    brightness)
        value=${2:-}
        case "$value" in ''|*[!0-9]*) printf '{"error":"bad_value"}'; exit 0 ;; esac
        [ "$value" -le 100 ] || value=100
        for node in /sys/class/backlight/*/brightness; do
            [ -w "$node" ] || continue
            max=$(cat "${node%/brightness}/max_brightness" 2>/dev/null || echo 100)
            scaled=$((value * max / 100))
            printf '%s\n' "$scaled" > "$node" 2>/dev/null || :
        done
        printf '{"brightness":%s}' "$value"
        ;;
    *)
        printf '{"volume":100,"brightness":75}'
        ;;
esac
