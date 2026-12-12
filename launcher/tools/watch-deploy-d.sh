#!/bin/sh
# Host-side (144) watcher: wait for the E1 to reappear on adb, then deploy the
# round-D files and capture evidence.  Files only: no reboot, no engine start.
# Runs detached; results in /tmp/drum-deploy-d.log and /tmp/drum-deploy-d.done.
set -u
D=9bf85236432e9459
OUT=/tmp/drum-deploy-d.log
SRC=/tmp/drum-d
DONE=/tmp/drum-deploy-d.done
: >"$OUT"
rm -f "$DONE"
echo "waiting for $D at $(date '+%F %T')" >>"$OUT"
adb start-server >/dev/null 2>&1 || :
i=0
while [ "$i" -lt 2880 ]; do
    if adb devices | grep -q "$D[[:space:]]*device\$"; then break; fi
    i=$((i + 1))
    sleep 30
done
if ! adb devices | grep -q "$D[[:space:]]*device\$"; then
    echo "gave up after 24h at $(date '+%F %T')" >>"$OUT"
    echo "TIMEOUT" >"$DONE"
    exit 1
fi
# Wait until the adb shell answers (device may still be booting).
j=0
while [ "$j" -lt 20 ]; do
    adb -s "$D" shell true >/dev/null 2>&1 && break
    j=$((j + 1))
    sleep 3
done
{
    echo "== device appeared $(date '+%F %T')"
    adb -s "$D" push "$SRC/run.sh"                /tmp/run.sh.new
    adb -s "$D" push "$SRC/api.sh"                /tmp/api.sh.new
    adb -s "$D" push "$SRC/main.qml"              /tmp/main.qml.new
    adb -s "$D" push "$SRC/token-stub.js"         /tmp/token-stub.js
    adb -s "$D" push "$SRC/ondevice-deploy-d.sh"  /tmp/deploy-d.sh
    adb -s "$D" shell "sh /tmp/deploy-d.sh"
} >>"$OUT" 2>&1
rc=$?
{
    echo "== deploy rc=$rc at $(date '+%F %T')"
    adb -s "$D" shell "date; uptime; ps | grep -E '[q]mlscene|[w]pa_supplicant|[d]hcpcd|[S]ogouE1|[d]rumd'; iw dev wlan0 link | head -6; ip -4 addr show wlan0 | head -4; ip route | head -4"
    adb -s "$D" shell "tail -25 /tmp/e1launcher.log; echo ---NETEVENTS; tail -25 /mnt/sdcard/e1-linux/drum/net-events.log 2>/dev/null"
    echo "== host probe"
    ping -c2 -W1 192.168.2.194 2>&1 || :
    curl -s -m3 -o /dev/null -w "http18080=%{http_code}\n" http://192.168.2.194:18080/ 2>&1 || :
} >>"$OUT" 2>&1
echo "rc=$rc" >"$DONE"
