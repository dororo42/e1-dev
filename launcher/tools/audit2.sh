#!/bin/sh
# read-only timeline audit: what we touched, when, and who owns WiFi.
# Redacts credentials; prints no token/psk values.
echo "== date/uptime/btime"
date; uptime; awk '/^btime/{print}' /proc/stat
echo
echo "== processes (full)"
ps
echo
echo "== process start times (tick/100 = seconds after boot)"
for p in $(pidof SogouE1 wpa_supplicant dhcpcd adbd qmlscene inetd 2>/dev/null); do
    st=$(awk '{print $22}' /proc/$p/stat 2>/dev/null)
    pp=$(awk '{print $4}' /proc/$p/stat 2>/dev/null)
    cmd=$(tr '\0' ' ' < /proc/$p/cmdline 2>/dev/null)
    echo "pid=$p ppid=$pp boot+$((st / 100))s cmd=$cmd"
done
echo
echo "== key file mtimes"
stat -c '%y %s %n' \
    /userdata/system/SogouE1 \
    /userdata/system/launcher/run.sh \
    /userdata/system/launcher/qml/main.qml \
    /mnt/sdcard/e1-linux/e1web/api.sh \
    /mnt/sdcard/e1-linux/e1web/ftpctl.sh \
    /mnt/sdcard/e1-linux/e1web/start.sh \
    /mnt/sdcard/e1-linux/drum/net-diag.sh \
    /etc/hosts /etc/resolv.conf /etc/dhcpcd.conf /data/cfg/wpa_supplicant.conf \
    /etc/inittab /usr/bin/SogouLunch.sh \
    /etc/init.d/S40network /etc/init.d/S41dhcpcd /etc/init.d/S50usbdevice \
    /etc/init.d/S66load_wifi_modules /etc/init.d/S98_lunch_init /etc/init.d/S99_bootcontrol \
    2>&1
echo
echo "== files under /userdata/system by mtime (last 25)"
find /userdata/system -maxdepth 3 -type f -exec stat -c '%Y %y %s %n' {} \; 2>/dev/null | sort -n | tail -25
echo
echo "== files under /mnt/sdcard/e1-linux by mtime (last 30)"
find /mnt/sdcard/e1-linux -maxdepth 3 -type f -exec stat -c '%Y %y %s %n' {} \; 2>/dev/null | sort -n | tail -30
echo
echo "== /etc files by mtime (last 12)"
find /etc -maxdepth 3 -type f -exec stat -c '%Y %y %n' {} \; 2>/dev/null | sort -n | tail -12
echo
echo "== wpa config sections (values hidden)"
sed -n 's/^\(network=\|ssid=\|key_mgmt=\|proto=\)/\1.../p' /data/cfg/wpa_supplicant.conf 2>/dev/null | head -20
echo
echo "== init scripts that mention wpa/dhcpcd"
grep -l "wpa_supplicant\|dhcpcd" /etc/init.d/* 2>/dev/null
echo
echo "== S98_lunch_init"
cat /etc/init.d/S98_lunch_init 2>/dev/null
echo
echo "== S99_bootcontrol"
cat /etc/init.d/S99_bootcontrol 2>/dev/null
echo
echo "== inittab"
cat /etc/inittab 2>/dev/null
echo
echo "== launcher log"
cat /tmp/e1launcher.log 2>/dev/null
echo
echo "== net-events.log (tail 30)"
tail -30 /mnt/sdcard/e1-linux/drum/net-events.log 2>/dev/null
echo
echo "== ftpd log (tail 20)"
tail -20 /tmp/e1-ftp/ftpd.log 2>/dev/null
echo
echo "== launch.err (tail 10)"
tail -10 /mnt/sdcard/e1-linux/e1web/launch.err 2>/dev/null
echo
echo "== dmesg wlan"
dmesg 2>/dev/null | grep -iE "wlan0|wpa|dhcp" | tail -25
echo
echo "== persistent logs in /userdata/log (last 10 files)"
ls -lt /userdata/log 2>/dev/null | head -10
