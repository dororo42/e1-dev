#!/bin/sh
set -eu

BASE=/mnt/sdcard/e1-linux/e1web
AUDIO=/mnt/sdcard/e1-linux/picoloop
FIFO=/tmp/e1-picoloop-midi.fifo
PORT=18080
VMPC_PORT=18097   # independent VMPC status/control page (headless engine)

mkdir -p "$BASE" "$AUDIO/tools"

if [ ! -s "$BASE/token" ]; then
    TOKEN=$(dd if=/dev/urandom bs=16 count=1 2>/dev/null | sha256sum | cut -c1-24)
    [ -n "$TOKEN" ] || { echo "cannot generate token" >&2; exit 1; }
    printf '%s\n' "$TOKEN" > "$BASE/token"
    chmod 600 "$BASE/token"
fi
TOKEN=$(cat "$BASE/token")
case "$TOKEN" in
    ''|*[!0-9a-fA-F]*) echo "invalid token file" >&2; exit 1 ;;
esac

if [ ! -p "$FIFO" ]; then
    rm -f "$FIFO"
    mkfifo "$FIFO"
fi

if [ ! -f "$AUDIO/picoloop_e1_headless" ]; then
    echo "missing $AUDIO/picoloop_e1_headless" >&2
    exit 1
fi
chmod 755 "$AUDIO/picoloop_e1_headless" "$AUDIO/tools/e1-ble-midi-bridge.sh" 2>/dev/null || :

# Two independent listeners: 18080 = e1web (drum/picoloop/launch + control API),
# 18097 = VMPC's own status/control page (vmpcweb.sh).  VMPC is headless and must
# not advertise the shared 18080, whose bare / serves PicoLoop's "E1 Stage".
printf '0.0.0.0:%s stream tcp nowait root /bin/sh sh %s/api.sh %s\n0.0.0.0:%s stream tcp nowait root /bin/sh sh %s/vmpcweb.sh %s\n' \
    "$PORT" "$BASE" "$BASE" "$VMPC_PORT" "$BASE" "$BASE" > "$BASE/inetd.conf"

# Validate cmdline identity, not just PID: PID reuse must not mask a dead inetd.
inetd_alive=0
if [ -f "$BASE/inetd.pid" ]; then
    p=$(cat "$BASE/inetd.pid" 2>/dev/null || :)
    if [ -n "$p" ] && kill -0 "$p" 2>/dev/null \
        && tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -q "$BASE/inetd.conf"; then
        inetd_alive=1
    fi
fi
if [ "$inetd_alive" -eq 0 ]; then
    # setsid: survive the launcher terminal (adb session teardown kills
    # plain backgrounded processes on this device).
    setsid sh -c "exec /usr/sbin/inetd -f -e $BASE/inetd.conf >$BASE/inetd.log 2>&1" </dev/null &
    sleep 1
    pidof inetd | tr ' ' '\n' | head -1 > "$BASE/inetd.pid"
fi

# Print only a detected LAN address, never the management token.
IP=
for iface in wlan0 p2p0 usb0; do
    IP=$(ip -4 addr show "$iface" 2>/dev/null | sed -n 's/.*inet \([0-9.]*\).*/\1/p' | head -1 || :)
    [ -n "$IP" ] || IP=$(ifconfig "$iface" 2>/dev/null | sed -n 's/.*inet addr:\([0-9.]*\).*/\1/p' | head -1 || :)
    [ -n "$IP" ] || IP=$(ifconfig "$iface" 2>/dev/null | sed -n 's/.*inet \([0-9.]*\).*/\1/p' | head -1 || :)
    case "$IP" in
        ''|0.0.0.0|127.*|169.254.*) IP= ;;
        *) break ;;
    esac
done

printf 'e1web started on port %s\n' "$PORT"
if [ -n "$IP" ]; then
    printf 'open: http://%s:%s/\n' "$IP" "$PORT"
else
    printf 'open: unavailable (no LAN IPv4 address; connect WiFi and retry)\n'
fi
printf 'vmpc page on port %s (independent)\n' "$VMPC_PORT"
sh "$BASE/status.sh" | head -20
