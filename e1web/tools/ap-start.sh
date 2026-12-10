#!/bin/sh
set -eu

BASE=/mnt/sdcard/e1-linux/e1web/ap
SSID=${1:-E1-Audio}
PASS=${2:-e1audio2026}

case "$SSID" in
    ''|*[!A-Za-z0-9_-]*) echo 'invalid SSID' >&2; exit 1 ;;
esac
case "$PASS" in
    ''|*[!A-Za-z0-9_-]*) echo 'invalid passphrase' >&2; exit 1 ;;
esac

mkdir -p "$BASE"

cat > "$BASE/hostapd.conf" <<EOF
interface=p2p0
driver=nl80211
ctrl_interface=$BASE/ctrl
ssid=$SSID
hw_mode=g
channel=6
auth_algs=1
wpa=2
wpa_passphrase=$PASS
wpa_key_mgmt=WPA-PSK
rsn_pairwise=CCMP
EOF

cat > "$BASE/dhcp.conf" <<EOF
port=0
interface=p2p0
except-interface=wlan0
bind-interfaces
dhcp-range=172.31.240.20,172.31.240.29,255.255.255.0,5m
dhcp-option=3
dhcp-option=6
dhcp-leasefile=$BASE/leases
log-facility=-
EOF

if [ ! -f "$BASE/p2p-addr-original" ]; then
    ip -4 addr show dev p2p0 | awk '/inet / {print $2}' > "$BASE/p2p-addr-original"
fi

if ! ip addr show dev p2p0 | grep -q '172\.31\.240\.1/24'; then
    ip addr add 172.31.240.1/24 dev p2p0
fi

if [ ! -f "$BASE/hostapd.pid" ] || ! kill -0 "$(cat "$BASE/hostapd.pid")" 2>/dev/null; then
    # setsid: on this device nohup alone is not enough when the launcher
    # terminal (adb shell) disappears; a new session survives.
    # P0-2: truncate once then append, so the ceiling below (and the launcher
    # watchdog) can trim the file in place while hostapd keeps holding it.
    : >"$BASE/hostapd.log" 2>/dev/null || :
    setsid sh -c "exec nohup hostapd $BASE/hostapd.conf >> $BASE/hostapd.log 2>&1" </dev/null &
    sleep 1
    pidof hostapd | tr ' ' '\n' | head -1 > "$BASE/hostapd.pid"
    lc="$BASE/../logcap.sh"
    hp=$(cat "$BASE/hostapd.pid" 2>/dev/null || :)
    if [ -f "$lc" ] && [ -n "$hp" ]; then
        setsid sh "$lc" "$hp" "$BASE/hostapd.log" \
            "${E1_LOG_MAX:-262144}" "${E1_LOG_KEEP:-65536}" \
            </dev/null >/dev/null 2>&1 &
    fi
fi

sleep 3
grep -q 'AP-ENABLED' "$BASE/hostapd.log"

if [ ! -f "$BASE/dnsmasq.pid" ] || ! kill -0 "$(cat "$BASE/dnsmasq.pid")" 2>/dev/null; then
    : >"$BASE/dnsmasq.log" 2>/dev/null || :
    setsid sh -c "exec nohup dnsmasq -k -C $BASE/dhcp.conf >> $BASE/dnsmasq.log 2>&1" </dev/null &
    sleep 1
    pidof dnsmasq | tr ' ' '\n' | head -1 > "$BASE/dnsmasq.pid"
    lc="$BASE/../logcap.sh"
    dp=$(cat "$BASE/dnsmasq.pid" 2>/dev/null || :)
    if [ -f "$lc" ] && [ -n "$dp" ]; then
        setsid sh "$lc" "$dp" "$BASE/dnsmasq.log" \
            "${E1_LOG_MAX:-262144}" "${E1_LOG_KEEP:-65536}" \
            </dev/null >/dev/null 2>&1 &
    fi
fi

printf 'AP started: %s\n' "$SSID"
printf 'Web UI: http://172.31.240.1:18080/\n'
