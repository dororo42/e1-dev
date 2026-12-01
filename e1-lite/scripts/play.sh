#!/bin/sh
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
RUNTIME=/tmp/e1-lite
PIDFILE="$RUNTIME/play.pid"
mkdir -p "$RUNTIME"

json_escape() {
    printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

case "${1:-status}" in
    play)
        file=${2:-}
        case "$file" in
            /mnt/sdcard/tempUser/*) ;;
            *) printf '{"error":"bad_path"}'; exit 0 ;;
        esac
        [ -f "$file" ] || { printf '{"error":"not_found"}'; exit 0; }
        if [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
            kill -TERM "$(cat "$PIDFILE")" 2>/dev/null || :
            sleep 1
        fi
        aplay "$file" >/dev/null 2>&1 &
        printf '%s\n' "$!" > "$PIDFILE"
        printf '{"playing":true,"file":"%s"}' "$(json_escape "$file")"
        ;;
    stop)
        if [ -f "$PIDFILE" ]; then
            kill -TERM "$(cat "$PIDFILE")" 2>/dev/null || :
            rm -f "$PIDFILE"
        fi
        printf '{"playing":false}'
        ;;
    *)
        printf '{"error":"unknown"}'
        ;;
esac
