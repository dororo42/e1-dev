#!/bin/sh
set -eu

BASE=/mnt/sdcard/e1-linux/e1web/ap

stop_pid() {
    f=$1
    if [ -f "$f" ]; then
        p=$(cat "$f" 2>/dev/null || :)
        if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then
            kill -TERM "$p" 2>/dev/null || :
            sleep 1
            kill -KILL "$p" 2>/dev/null || :
        fi
        rm -f "$f"
    fi
}

stop_pid "$BASE/dnsmasq.pid"
stop_pid "$BASE/hostapd.pid"

if ip addr show dev p2p0 | grep -q '172\.31\.240\.1/24'; then
    ip addr del 172.31.240.1/24 dev p2p0
fi

if [ -f "$BASE/p2p-addr-original" ]; then
    orig=$(cat "$BASE/p2p-addr-original")
    if [ -n "$orig" ] && ! ip addr show dev p2p0 | grep -q "inet $orig/"; then
        ip addr add "$orig/16" dev p2p0 2>/dev/null || :
    fi
fi

printf 'AP stopped\n'
