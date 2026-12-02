#!/bin/sh
set -eu

BASE=${1:-/mnt/sdcard/e1-linux/e1web}
TOKEN=$(cat "$BASE/token" 2>/dev/null || :)
TONE_FILE=${E1_TONE_FILE:-/tmp/e1-tone.conf}
cr=$(printf '\r')

# Must match the engine defaults in patch_e1_midi.py (8-bit lead).
default_tone() {
    printf 'osc1=0 osc2=0 osc2_scale=12 attack=4 decay=30 sustain=110 release=24 cutoff=110 resonance=50 env_depth=96 lfo=0 trig_time=0 duration=96 vol=127\n'
}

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

# Session auth: ?token=... (legacy), e1tok cookie (set after first token-path
# visit) — so a single bookmark like http://<ip>:18080/<TOKEN> works from
# then on with no query string in any URL.
is_authed() {
    has_query_token "$1" && return 0
    case " $(printf '%s' "$cookie_hdr" | tr ';' ' ') " in
        *" e1tok=$TOKEN "*) return 0 ;;
        *) return 1 ;;
    esac
}

cookie_hdr=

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
        cookie:*)
            cookie_hdr=$(printf '%s' "$header" | cut -d: -f2-)
            ;;
    esac
    count=$((count + 1))
done

[ "$content_length" -le 1024 ] || { reply '413' 'text/plain' 'body too large'; exit 0; }
body_in=
if [ "$content_length" -gt 0 ]; then
    body_in=$(dd bs=1 count="$content_length" 2>/dev/null || :)
fi

# Token-in-path entry: /<TOKEN> or /<TOKEN>/rest...  -> set session cookie,
# 302 to the clean path.  Bookmark once; no ?token= anywhere afterwards.
if [ -n "$TOKEN" ] && { [ "$path" = "/$TOKEN" ] || [ "${path#/$TOKEN/}" != "$path" ]; }; then
    subpath=${path#/$TOKEN}
    [ -n "$subpath" ] || subpath=/
    printf 'HTTP/1.1 302 Found\r\nSet-Cookie: e1tok=%s; Path=/; Max-Age=2592000; SameSite=Lax\r\nLocation: %s\r\nConnection: close\r\n\r\n' "$TOKEN" "$subpath"
    exit 0
fi

case "$path" in
    /|/api/status)
        [ "$method" = GET ] || { reply '405' 'text/plain' 'method not allowed'; exit 0; }
        is_authed "$query" || {
            body='<!doctype html><meta charset="utf-8"><title>E1 token</title><h1>E1 Audio Node</h1><form method="get" action="/">Token: <input name="token"><input type="submit"></form>'
            reply '200' 'text/html; charset=utf-8' "$body"
            exit 0
        }
        ;;
    /api/control)
        [ "$method" = POST ] || { reply '405' 'text/plain' 'use POST'; exit 0; }
        has_csrf "$body_in" || { reply '403' 'application/json; charset=utf-8' '{"error":"bad_csrf"}'; exit 0; }
        ;;
    /tone)
        [ "$method" = GET ] || { reply '405' 'text/plain' 'method not allowed'; exit 0; }
        is_authed "$query" || {
            body='<!doctype html><meta charset="utf-8"><title>E1 token</title><h1>E1 Audio Node</h1><form method="get" action="/tone">Token: <input name="token"><input type="submit"></form>'
            reply '200' 'text/html; charset=utf-8' "$body"
            exit 0
        }
        ;;
    /api/tone)
        if [ "$method" = GET ]; then
            is_authed "$query" || { reply '401' 'application/json; charset=utf-8' '{"error":"bad_token"}'; exit 0; }
        elif [ "$method" = POST ]; then
            has_csrf "$query" || { reply '403' 'application/json; charset=utf-8' '{"error":"bad_csrf"}'; exit 0; }
        else
            reply '405' 'text/plain' 'method not allowed'
            exit 0
        fi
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
<p><a href="/tone?token=$TOKEN">Tone editor</a> &middot; <a href="/api/status?token=$TOKEN">JSON status</a></p>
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
    /tone)
        if [ -f "$TONE_FILE" ]; then
            tone=$(cat "$TONE_FILE")
        else
            tone=$(default_tone)
        fi
        tone=$(printf '%s' "$tone" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/')
        body=$(cat <<EOF
<!doctype html><meta charset="utf-8"><title>E1 tone</title>
<h1>Tone</h1>
<form id="f">
<textarea id="t" rows="8" cols="60" style="width:100%;max-width:640px;font-family:monospace">$tone</textarea>
<p><button type="submit">Apply</button> <span id="msg"></span></p>
</form>
<p>keys (0-127): osc1 osc2 osc2_scale attack decay sustain release cutoff resonance env_depth lfo trig_time duration vol<br>
osc: 0=square 1=triangle 2=saw &middot; trig_time=0 sustains while the pad key is held</p>
<p><a href="/?token=$TOKEN">back</a></p>
<script>
document.getElementById('f').onsubmit=function(e){
  e.preventDefault();
  fetch('/api/tone?csrf=$TOKEN',{method:'POST',headers:{'Content-Type':'text/plain'},
    body:document.getElementById('t').value})
  .then(function(r){return r.json()})
  .then(function(j){document.getElementById('msg').textContent=j.ok?'saved':'error: '+(j.error||'?')})
  .catch(function(){document.getElementById('msg').textContent='fetch failed'});
};
</script>
EOF
)
        reply '200' 'text/html; charset=utf-8' "$body"
        ;;
    /api/tone)
        if [ "$method" = GET ]; then
            if [ -f "$TONE_FILE" ]; then
                reply '200' 'text/plain; charset=utf-8' "$(cat "$TONE_FILE")"
            else
                reply '200' 'text/plain; charset=utf-8' "$(default_tone)"
            fi
        else
            printf '%s\n' "$body_in" > "$TONE_FILE"
            cp "$TONE_FILE" "$BASE/tone.conf" 2>/dev/null || :
            reply '200' 'application/json; charset=utf-8' '{"ok":true}'
        fi
        ;;
esac
