#!/bin/sh
# apctl.sh - standalone AP manager for E1 (p2p0 only, no Wi-Fi dependency).
#
#   sh apctl.sh [preflight|start|stop|status]
#
# Owns tools/ap-start.sh + tools/ap-stop.sh, prints key=value lines like
# ftpctl.sh, never prints the passphrase (only writes it to ap/ap.conf with
# umask 077 for local launcher use).  Exit 0 on success, 1 on failure.
set -u
PATH=/usr/sbin:/sbin:/usr/bin:/bin:${PATH:-}
export PATH

BASE=${E1_AP_BASE:-/mnt/sdcard/e1-linux/e1web}
APDIR=$BASE/ap
ACT_DIR=${E1_ACTIVITY_DIR:-/tmp}
ACTION=${1:-status}
IFACE=${E1_AP_IFACE:-p2p0}
AP_IP=172.31.240.1
PORT=18080
SSID=${E1_AP_SSID:-E1-Audio}
PASS=${E1_AP_PASS:-e1audio2026}

kv() { printf '%s=%s\n' "$1" "$2"; }
note_activity() { date +%s > "$ACT_DIR/e1-act-ap" 2>/dev/null || :; }

alive() {
    f=$1; n=$2; p=
    [ -f "$f" ] || return 1
    p=$(cat "$f" 2>/dev/null || :)
    case "$p" in ''|*[!0-9]*) return 1 ;; esac
    kill -0 "$p" 2>/dev/null || return 1
    tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -q "$n"
}
clients() {
    [ -f "$APDIR/leases" ] || { printf '0'; return; }
    awk '/^[0-9a-fA-F:]+ /{n++} END{printf "%d", n+0}' "$APDIR/leases"
}
preflight() {
    [ -d "/sys/class/net/$IFACE" ] || { kv error no_iface; return 1; }
    for f in /sys/class/rfkill/*/state; do
        [ -f "$f" ] || continue
        t=$(cat "${f%state}type" 2>/dev/null || :)
        [ "$t" = wlan ] || continue
        s=$(cat "$f" 2>/dev/null || :)
        # Kernel rfkill sysfs: 0=soft blocked, 1=unblocked, 2=hard blocked.
        case "$s" in 0|2) kv error rfkill; return 1 ;; esac
    done
    command -v hostapd >/dev/null 2>&1 || { kv error no_binary; return 1; }
    command -v dnsmasq >/dev/null 2>&1 || { kv error no_binary; return 1; }
    if ip route 2>/dev/null | grep -q '172\.31\.240\.0/24'; then
        kv error route_conflict; return 1
    fi
    mkdir -p "$APDIR" 2>/dev/null || { kv error no_space; return 1; }
    : > "$APDIR/.w" 2>/dev/null || { kv error no_space; return 1; }
    rm -f "$APDIR/.w"
    [ -s "$BASE/token" ] || { kv error no_token; return 1; }
    kv error ''
    return 0
}
status() {
    if alive "$APDIR/hostapd.pid" hostapd && alive "$APDIR/dnsmasq.pid" dnsmasq; then
        kv running 1
        kv ssid "$SSID"
        kv ip "$AP_IP"
        kv port "$PORT"
        kv url "http://$AP_IP:$PORT/"
        kv clients "$(clients)"
        kv error ''
    else
        kv running 0
        kv ssid "$SSID"
        kv ip ''
        kv port "$PORT"
        kv url ''
        kv clients 0
        # Only surface a log tail when a PID file lingers (failed start),
        # not after a clean stop with no hostapd process.
        if [ -f "$APDIR/hostapd.pid" ]; then
            kv error "$(tail -3 "$APDIR/hostapd.log" 2>/dev/null | tr '\n' ' ')"
        else
            kv error ''
        fi
    fi
    return 0
}
start() {
    if [ "$(status | sed -n 's/^running=//p' | head -1)" = 1 ]; then
        status; kv changed 0; return 0
    fi
    # Half-started state: one daemon died (or never came up), a pid file and
    # the 172.31.240.0/24 route linger.  preflight would then fail on
    # route_conflict forever (until a reboot): tear the leftovers down first.
    if [ -f "$APDIR/hostapd.pid" ] || [ -f "$APDIR/dnsmasq.pid" ] || \
       ip route 2>/dev/null | grep -q '172\.31\.240\.0/24'; then
        sh "$BASE/tools/ap-stop.sh" >/dev/null 2>&1 || :
    fi
    err=$(preflight 2>&1) || {
        kv running 0; kv changed 0
        kv error "$(printf '%s\n' "$err" | sed -n 's/^error=//p' | head -1)"
        return 1
    }
    err=$(sh "$BASE/tools/ap-start.sh" "$SSID" "$PASS" 2>&1) || {
        sh "$BASE/tools/ap-stop.sh" >/dev/null 2>&1 || :
        kv running 0; kv changed 0
        kv error "$(printf '%s\n' "$err" | tail -2 | tr '\n' ' ')"
        return 1
    }
    if [ "$(status | sed -n 's/^running=//p' | head -1)" != 1 ]; then
        sh "$BASE/tools/ap-stop.sh" >/dev/null 2>&1 || :
        kv running 0; kv changed 0; kv error ap_start_no_enable
        return 1
    fi
    umask 077
    printf 'ssid=%s\npass=%s\nip=%s\nport=%s\n' "$SSID" "$PASS" "$AP_IP" "$PORT" \
        > "$APDIR/ap.conf"
    note_activity
    status; kv changed 1
    return 0
}
stop() {
    sh "$BASE/tools/ap-stop.sh" >/dev/null 2>&1 || :
    rm -f "$APDIR/ap.conf"
    note_activity
    status; kv changed 1
    return 0
}
case "$ACTION" in
    start)     start ;;
    stop)      stop ;;
    status)    status ;;
    preflight) preflight ;;
    *)         kv error bad_action; exit 2 ;;
esac
