#!/bin/sh
set -eu
BASE=${1:-/userdata/system/e1-lite}
RUNTIME=/tmp/e1-lite
PATH=/usr/bin:/bin:/usr/sbin:/sbin
cr=$(printf '\r')

reply() {
    code=$1
    body=$2
    size=$(printf '%s' "$body" | wc -c)
    printf 'HTTP/1.1 %s\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: %s\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n%s' \
        "$code" "$size" "$body"
}

IFS= read -r -t 3 -n 1024 line || exit 0
line=${line%"$cr"}
method=${line%% *}
tail=${line#* }
path=${tail%% *}
[ "$method" = GET ] || { reply '405' '{"error":"method"}'; exit 0; }

count=0
while [ "$count" -lt 24 ]; do
    IFS= read -r -t 1 -n 2048 h || break
    h=${h%"$cr"}
    [ -n "$h" ] || break
    count=$((count + 1))
done

query=
case "$path" in *\?*) query=${path#*\?}; path=${path%%\?*} ;; esac
param() {
    [ -n "$query" ] || return 0
    printf '%s\n' "$query" | tr '&' '\n' | grep "^$1=" | head -n 1 | cut -d= -f2-
}

case "$path" in
    /api/status)
        body=$(sh "$BASE/scripts/record.sh" status)
        reply '200' "$body"
        ;;
    /api/scenes)
        reply '200' '{"scenes":[{"id":"music","name":"音乐/鸟鸣"},{"id":"meeting","name":"会议"},{"id":"interview","name":"采访"},{"id":"memo","name":"备忘"}]}'
        ;;
    /api/record)
        action=$(param action)
        scene=$(param scene)
        case "$action" in
            start)
                body=$(sh "$BASE/scripts/record.sh" start "$scene")
                reply '200' "$body"
                ;;
            stop)
                body=$(sh "$BASE/scripts/record.sh" stop)
                reply '200' "$body"
                ;;
            *)
                reply '400' '{"error":"action"}'
                ;;
        esac
        ;;
    /api/files)
        body=$(sh "$BASE/scripts/files.sh" list)
        reply '200' "$body"
        ;;
    /api/play)
        body=$(sh "$BASE/scripts/play.sh" play "$(param file)")
        reply '200' "$body"
        ;;
    /api/stopplay)
        body=$(sh "$BASE/scripts/play.sh" stop)
        reply '200' "$body"
        ;;
    /api/settings)
        body=$(sh "$BASE/scripts/settings.sh" "$(param key)" "$(param value)")
        reply '200' "$body"
        ;;
    *)
        reply '404' '{"error":"not_found"}'
        ;;
esac
