#!/bin/sh
set -eu

BASE=${1:-/mnt/sdcard/e1-linux/e1web}
TOKEN=$(cat "$BASE/token" 2>/dev/null || :)
cr=$(printf '\r')

reply() {
    code=$1
    type=$2
    body=$3
    size=$(printf '%s' "$body" | wc -c)
    printf 'HTTP/1.1 %s\r\nContent-Type: %s\r\nContent-Length: %s\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n%s' \
        "$code" "$type" "$size" "$body"
}

has_query_token() {
    case "$1" in
        token=$TOKEN|token=$TOKEN\&*|*\&token=$TOKEN|*\&token=$TOKEN\&*) return 0 ;;
        *) return 1 ;;
    esac
}

has_csrf() {
    case "$1" in
        csrf=$TOKEN|csrf=$TOKEN\&*|*\&csrf=$TOKEN|*\&csrf=$TOKEN\&*) return 0 ;;
        *) return 1 ;;
    esac
}

IFS= read -r -t 3 -n 1024 line || exit 0
line=${line%"$cr"}
method=${line%% *}
tail=${line#* }
path=${tail%% *}
query=
case "$path" in *\?*) query=${path#*\?}; path=${path%%\?*} ;; esac

content_length=0
count=0
while [ "$count" -lt 24 ]; do
    IFS= read -r -t 1 -n 2048 header || break
    header=${header%"$cr"}
    [ -n "$header" ] || break
    lname=$(printf '%s' "$header" | tr 'A-Z' 'a-z')
    case "$lname" in
        content-length:*)
            value=$(printf '%s' "$header" | cut -d: -f2 | tr -d ' ')
            case "$value" in ''|*[!0-9]*) content_length=0 ;; *) content_length=$value ;; esac
            ;;
    esac
    count=$((count + 1))
done

[ "$content_length" -le 1024 ] || { reply '413' 'text/plain' 'body too large'; exit 0; }
body_in=
if [ "$content_length" -gt 0 ]; then
    body_in=$(dd bs=1 count="$content_length" 2>/dev/null || :)
fi

case "$path" in
    /|/api/status)
        [ "$method" = GET ] || { reply '405' 'text/plain' 'method not allowed'; exit 0; }
        has_query_token "$query" || {
            body='<!doctype html><meta charset="utf-8"><title>E1 token</title><h1>E1 Audio Node</h1><form method="get" action="/">Token: <input name="token"><input type="submit"></form>'
            reply '200' 'text/html; charset=utf-8' "$body"
            exit 0
        }
        ;;
    /api/control)
        [ "$method" = POST ] || { reply '405' 'text/plain' 'use POST'; exit 0; }
        has_csrf "$body_in" || { reply '403' 'application/json; charset=utf-8' '{"error":"bad_csrf"}'; exit 0; }
        ;;
    *)
        reply '404' 'text/plain' 'not found'
        exit 0
        ;;
esac

case "$path" in
    /)
        status=$(sh "$BASE/status.sh" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g')
        body=$(cat <<EOF
<!doctype html><meta charset="utf-8"><meta http-equiv="refresh" content="3;url=/?token=$TOKEN"><title>E1 Audio Node</title>
<h1>E1 Audio Node</h1>
<p>Auto-refresh: 3s</p>
<form method="post" action="/api/control">
<input type="hidden" name="csrf" value="$TOKEN">
<button name="action" value="start">START</button>
<button name="action" value="stop">STOP</button>
<button name="action" value="restart">RESTART</button>
</form>
<pre>$status</pre>
<p><a href="/api/status?token=$TOKEN">JSON status</a></p>
EOF
)
        reply '200' 'text/html; charset=utf-8' "$body"
        ;;
    /api/status)
        TMP="$BASE/status.tmp.$$"
        sh "$BASE/status.sh" > "$TMP"
        body=$(awk '
            BEGIN { printf "{" }
            {
                eq = index($0, "=")
                k = substr($0, 1, eq - 1)
                v = substr($0, eq + 1)
                gsub(/[\\"]/, "", v)
                if (NR > 1) printf ","
                printf "\"%s\":\"%s\"", k, v
            }
            END { printf "}" }
        ' "$TMP")
        rm -f "$TMP"
        reply '200' 'application/json; charset=utf-8' "$body"
        ;;
    /api/control)
        case "$body_in" in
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
esac
