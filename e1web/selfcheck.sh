#!/bin/sh
# Post-deploy self check for the E1 launcher / e1web / e1rs stack.
#
#   sh selfcheck.sh [--json]
#
# Checks: e1rs process, 18090/18080 listeners, homepage 200, webroot integrity,
# launcher process, Bluetooth service, disk headroom.  Prints one PASS/FAIL
# line per item and exits 1 if any item fails.  Read-only: it starts nothing,
# stops nothing and does not touch the webroot.
set -u
PATH=/usr/sbin:/sbin:/usr/bin:/bin:${PATH:-}
export PATH

BASE=${E1WEB_BASE:-/mnt/sdcard/e1-linux/e1web}
ROOT=${E1_SHUFFLE_ROOT:-/mnt/sdcard/e1-linux/shuffle/webroot}
PORT_WEB=${E1_WEB_PORT:-18080}
PORT_RS=${E1_SHUFFLE_PORT:-18090}
MIN_USERDATA=${E1_MIN_USERDATA_KB:-2048}
MIN_SDCARD=${E1_MIN_SDCARD_KB:-10240}
JSON=0
[ "${1:-}" = "--json" ] && JSON=1

pass=0
fail=0
json_items=
json_add() {
    kind=$1
    name=$2
    detail=$3
    if [ "$JSON" = 1 ]; then
        esc=$(printf '%s' "$detail" | sed 's/\\/\\\\/g; s/"/\\"/g')
        [ -n "$json_items" ] && json_items="$json_items,"
        json_items="$json_items$(printf '{"check":"%s","status":"%s","detail":"%s"}' "$name" "$kind" "$esc")"
    else
        printf '%-4s %-18s %s\n' "$kind" "$name" "$detail"
    fi
}

ok() { pass=$((pass + 1)); json_add PASS "$1" "$2"; }
bad() { fail=$((fail + 1)); json_add FAIL "$1" "$2"; }

port_listening() {
    hx=$(printf '%04X' "$1" 2>/dev/null) || return 1
    grep -qiE ":$hx [0-9A-F]+:[0-9A-F]+ 0A " /proc/net/tcp /proc/net/tcp6 2>/dev/null
}

http_get() {
    # http_get PORT OUTFILE -> wget exit status
    wget -q -T 5 -O "$2" "http://127.0.0.1:$1/" 2>/dev/null
}

# ---- 1. e1rs process -------------------------------------------------------
sout=$(E1_SHUFFLE_STATE=/tmp/e1-shuffle sh "$BASE/shufflectl.sh" status 2>/dev/null || :)
srun=$(printf '%s\n' "$sout" | sed -n 's/^running=//p' | head -1 | tr -d '\r')
spid=$(printf '%s\n' "$sout" | sed -n 's/^pid=//p' | head -1 | tr -d '\r')
case "$spid" in ''|*[!0-9]*) spid=0 ;; esac
if [ "$srun" = 1 ] && [ "$spid" -gt 0 ] && kill -0 "$spid" 2>/dev/null; then
    ok e1rs_process "pid=$spid"
else
    bad e1rs_process "not running (status=${srun:-none} pid=${spid:-0})"
fi

# ---- 2. listeners ----------------------------------------------------------
if port_listening "$PORT_RS"; then
    ok listen_18090 "LISTEN"
else
    bad listen_18090 "port not listening"
fi
if port_listening "$PORT_WEB"; then
    ok listen_18080 "LISTEN"
else
    bad listen_18080 "port not listening"
fi

# ---- 3. homepage 200 -------------------------------------------------------
tmp=/tmp/e1-selfcheck.$$.html
if http_get "$PORT_RS" "$tmp" && [ -s "$tmp" ]; then
    bytes=$(wc -c <"$tmp" | tr -d ' ')
    ok homepage_18090 "status=200 bytes=$bytes"
else
    bad homepage_18090 "request failed"
fi
if http_get "$PORT_WEB" "$tmp" && [ -s "$tmp" ]; then
    bytes=$(wc -c <"$tmp" | tr -d ' ')
    ok homepage_18080 "status=200 bytes=$bytes"
else
    bad homepage_18080 "request failed"
fi
rm -f "$tmp"

# ---- 4. webroot integrity -------------------------------------------------
if [ ! -d "$ROOT" ]; then
    bad webroot "missing: $ROOT"
else
    nf=$(find "$ROOT" -type f 2>/dev/null | wc -l | tr -d ' ')
    if [ -s "$ROOT/index.html" ] && [ -s "$ROOT/e1-midi-shim.js" ] \
       && [ -d "$ROOT/assets" ] && [ -f "$ROOT/src/main.js" ] && [ "$nf" -ge 100 ]; then
        ok webroot "files=$nf index+shim+assets+main.js"
    else
        bad webroot "files=$nf missing index/shim/assets/main.js"
    fi
fi

# ---- 5. launcher process --------------------------------------------------
lpid=
for p in $(pidof qmlscene 2>/dev/null); do
    if tr '\0' ' ' <"/proc/$p/cmdline" 2>/dev/null | grep -q 'main.qml'; then
        lpid=$p
        break
    fi
done
if [ -n "$lpid" ]; then
    ok launcher "pid=$lpid qmlscene main.qml"
else
    bad launcher "qmlscene main.qml not found"
fi

# ---- 6. Bluetooth ---------------------------------------------------------
if [ -e /sys/class/bluetooth/hci0 ]; then
    ok bluetooth "hci0 present"
elif pidof bluetoothd >/dev/null 2>&1; then
    ok bluetooth "bluetoothd present"
else
    bad bluetooth "no hci0 and no bluetoothd"
fi

# ---- 7. disk headroom -----------------------------------------------------
uav=$(df -Pk /userdata 2>/dev/null | awk 'NR==2 {print $4}')
sav=$(df -Pk /mnt/sdcard 2>/dev/null | awk 'NR==2 {print $4}')
case "$uav" in ''|*[!0-9]*) uav=0 ;; esac
case "$sav" in ''|*[!0-9]*) sav=0 ;; esac
if [ "$uav" -ge "$MIN_USERDATA" ] && [ "$sav" -ge "$MIN_SDCARD" ]; then
    ok disk "userdata=${uav}KB sdcard=${sav}KB"
else
    bad disk "userdata=${uav}KB(<${MIN_USERDATA}) sdcard=${sav}KB(<${MIN_SDCARD})"
fi

if [ "$JSON" = 1 ]; then
    printf '{"ok":%s,"pass":%s,"fail":%s,"checks":[%s]}\n' \
        "$([ "$fail" -eq 0 ] && echo true || echo false)" "$pass" "$fail" "$json_items"
else
    printf 'SUMMARY pass=%s fail=%s\n' "$pass" "$fail"
fi
[ "$fail" -eq 0 ]
