#!/bin/bash
# Design-host (144) watcher: wait for the E1 on adb, deploy the BT round and
# exercise the scan API.  Files only: no reboot, no engine start, no native
# restart.  The web token is read from the device into a shell variable and is
# never echoed.  Results: /tmp/drum-deploy-bt.log and /tmp/drum-deploy-bt.done
set -u
D=9bf85236432e9459
SRC=/tmp/drum-bt
OUT=/tmp/drum-deploy-bt.log
DONE=/tmp/drum-deploy-bt.done
: >"$OUT"
rm -f "$DONE"
echo "waiting for $D at $(date '+%F %T')" >>"$OUT"
adb start-server >/dev/null 2>&1 || :
i=0
while [ "$i" -lt 240 ]; do
    adb devices | grep -q "$D[[:space:]]*device$" && break
    i=$((i + 1))
    sleep 30
done
if ! adb devices | grep -q "$D[[:space:]]*device$"; then
    echo "gave up at $(date '+%F %T')" >>"$OUT"
    echo TIMEOUT >"$DONE"
    exit 1
fi
sleep 6
j=0
while [ "$j" -lt 20 ]; do
    adb -s "$D" shell true >/dev/null 2>&1 && break
    j=$((j + 1))
    sleep 3
done
{
    echo "== device appeared $(date '+%F %T')"
    adb -s "$D" push "$SRC/run.sh"               /tmp/run.sh.new
    adb -s "$D" push "$SRC/api.sh"               /tmp/api.sh.new
    adb -s "$D" push "$SRC/bt-up.sh"             /tmp/bt-up.sh.new
    adb -s "$D" push "$SRC/drum.html"            /tmp/drum.html.new
    adb -s "$D" push "$SRC/ondevice-deploy-bt.sh" /tmp/deploy-bt.sh
    adb -s "$D" shell "sh /tmp/deploy-bt.sh"
} >>"$OUT" 2>&1
rc=$?
{
    echo "== deploy rc=$rc at $(date '+%F %T')"
    T=$(adb -s "$D" shell cat /mnt/sdcard/e1-linux/e1web/token 2>/dev/null | tr -d '\r\n')
    IP=$(adb -s "$D" shell ip -4 addr show wlan0 2>/dev/null | sed -n 's/.*inet \([0-9.]*\).*/\1/p' | head -1 | tr -d '\r')
    case "$T" in
    ''|*[!0-9a-fA-F]*) echo "token unreadable; skipping API probe" ;;
    *)
        case "$IP" in
        ''|*[!0-9.]*) echo "no wlan0 address yet" ;;
        *)
            echo "-- scan POST via $IP"
            curl -s -m25 -X POST -d "action=scan&csrf=$T" "http://$IP:18080/api/bt"; echo
            sleep 2
            echo "-- devices GET"
            curl -s -m10 "http://$IP:18080/api/bt/devices?token=$T" | head -c 2000; echo
            echo "-- status GET"
            curl -s -m10 "http://$IP:18080/api/bt?token=$T" | head -c 500; echo
            ;;
        esac
        ;;
    esac
    adb -s "$D" shell "tail -20 /tmp/e1launcher.log; echo ---BTLOG; tail -20 /tmp/e1-bt.log 2>/dev/null"
} >>"$OUT" 2>&1
echo "rc=$rc" >"$DONE"
