#!/bin/sh
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin

json_escape() {
    printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

case "${1:-list}" in
    list)
        printf '{"files":['
        first=true
        for f in $(ls -1t /mnt/sdcard/tempUser/*/*.wav 2>/dev/null | head -n 20); do
            name=${f##*/}
            [ "$first" = true ] || printf ','
            first=false
            printf '{"path":"%s","name":"%s"}' "$(json_escape "$f")" "$(json_escape "$name")"
        done
        printf ']}'
        ;;
    *)
        printf '{"error":"unknown"}'
        ;;
esac
