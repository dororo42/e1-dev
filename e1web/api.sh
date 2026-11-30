#!/bin/sh
set -eu

BASE=${1:-/mnt/sdcard/e1-linux/e1web}
TOKEN=$(cat "$BASE/token" 2>/dev/null || :)

reply() {
    code=$1
    type=$2
    body=$3
    size=$(printf '%s' "$body" | wc -c)
    printf 'HTTP/1.1 %s\r\nContent-Type: %s\r\nContent-Length: %s\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n%s' \
        "$code" "$type" "$size" "$body"
}

IFS= read -r -t 3 -n 1024 line || exit 0
method=${line%% *}
tail=${line#* }
path=${tail%% *}
query=
case "$path" in *\?*) query=${path#*\?}; path=${path%%\?*} ;; esac

count=0
while [ "$count" -lt 24 ]; do
    IFS= read -r -t 1 -n 1024 header || break
    [ -n "$header" ] || break
    count=$((count + 1))
done

[ "$method" = GET ] || { reply '405' 'text/plain' 'method not allowed'; exit 0; }

authorized=0
case "$query" in
    token=$TOKEN|token=$TOKEN\&*|*\&token=$TOKEN|*\&token=$TOKEN\&*) authorized=1 ;;
esac
if [ "$authorized" -ne 1 ]; then
    body='<!doctype html><meta charset="utf-8"><title>E1 token</title><h1>E1 Audio Node</h1><form method="get" action="/">Token: <input name="token"><input type="submit"></form>'
    reply '200' 'text/html; charset=utf-8' "$body"
    exit 0
fi

case "$path" in
    /)
        status=$(sh "$BASE/status.sh" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g')
        body=$(cat <<EOF
<!doctype html><meta charset="utf-8"><meta http-equiv="refresh" content="3;url=/?token=$TOKEN"><title>E1 Audio Node</title>
<h1>E1 Audio Node</h1>
<p>Auto-refresh: 3s</p>
<p><a href="/api/control?action=start&token=$TOKEN">START</a> |
<a href="/api/control?action=stop&token=$TOKEN">STOP</a> |
<a href="/api/control?action=restart&token=$TOKEN">RESTART</a></p>
<pre>$status</pre>
<p><a href="/api/status?token=$TOKEN">JSON status</a></p>
EOF
)
        reply '200' 'text/html; charset=utf-8' "$body"
        ;;
    /api/status)
        sh "$BASE/status.sh" > "$BASE/status.tmp"
        body=$(awk '
            BEGIN { printf "{" }
            {
                eq = index($0, "=")
                k = substr($0, 1, eq - 1)
                v = substr($0, eq + 1)
                gsub(/"/, "", v)
                if (NR > 1) printf ","
                printf "\"%s\":\"%s\"", k, v
            }
            END { printf "}" }
        ' "$BASE/status.tmp")
        reply '200' 'application/json; charset=utf-8' "$body"
        ;;
    /api/control)
        case "$query" in
            *action=start*) action=start ;;
            *action=stop*) action=stop ;;
            *action=restart*) action=restart ;;
            *) action= ;;
        esac
        case "$action" in
            start|stop|restart)
                result=$(sh "$BASE/control.sh" "$action" 2>&1 | tr '\n' ' ')
                body=$(printf '{"action":"%s","result":"%s"}' "$action" "$result")
                reply '200' 'application/json; charset=utf-8' "$body"
                ;;
            *)
                reply '400' 'application/json; charset=utf-8' '{"error":"bad_action"}'
                ;;
        esac
        ;;
    *)
        reply '404' 'text/plain' 'not found'
        ;;
esac
