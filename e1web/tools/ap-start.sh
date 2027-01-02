#!/bin/sh
set -eu

BASE=/mnt/sdcard/e1-linux/e1web/ap
SSID=${1:-E1-Audio}
PASS=${2:-e1audio2026}

# 802.11 SSID: 1-32 bytes; WPA-PSK passphrase: 8-63 characters.  hostapd
# only reports these as a failed start, after the interface was reconfigured.
case "$SSID" in
    ''|*[!A-Za-z0-9_-]*) echo 'invalid SSID' >&2; exit 1 ;;
esac
[ "${#SSID}" -le 32 ] || { echo 'invalid SSID (max 32 characters)' >&2; exit 1; }
case "$PASS" in
    ''|*[!A-Za-z0-9_-]*) echo 'invalid passphrase' >&2; exit 1 ;;
esac
[ "${#PASS}" -ge 8 ] && [ "${#PASS}" -le 63 ] || \
    { echo 'invalid passphrase (8-63 characters)' >&2; exit 1; }

mkdir -p "$BASE"

# P1-1: quoted templates, the three interpolated values written by printf.  The SSID and
# passphrase are whitelisted above and a here-doc does not re-scan an expanded value, so
# the bytes written here are unchanged (the old and new blocks diff byte-for-byte).  The point is that hostapd.conf and dhcp.conf stop being text that a
# shell parses: a future line containing $ or a backquote can no longer be substituted,
# and with set -eu an unset name can no longer abort the AP start halfway.
{
    cat <<'HCONF'
interface=p2p0
driver=nl80211
HCONF
    printf 'ctrl_interface=%s/ctrl\n' "$BASE"
    printf 'ssid=%s\n' "$SSID"
    cat <<'HCONF2'
hw_mode=g
channel=6
auth_algs=1
wpa=2
HCONF2
    printf 'wpa_passphrase=%s\n' "$PASS"
    cat <<'HCONF3'
wpa_key_mgmt=WPA-PSK
rsn_pairwise=CCMP
HCONF3
} > "$BASE/hostapd.conf"

{
    cat <<'DCONF'
port=0
interface=p2p0
except-interface=wlan0
bind-interfaces
dhcp-range=172.31.240.20,172.31.240.29,255.255.255.0,5m
dhcp-option=3
dhcp-option=6
DCONF
    printf 'dhcp-leasefile=%s/leases\n' "$BASE"
    cat <<'DCONF2'
log-facility=-
DCONF2
} > "$BASE/dhcp.conf"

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
