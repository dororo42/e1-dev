#!/bin/sh
# E1 QR access diagnosis.  Run on the device (adb shell sh qr-diag.sh).
# Never prints the token or the full URL: the URL is summarised by length
# and sha256 so the decoded QR payload can be compared on the host.
BASE=/mnt/sdcard/e1-linux/e1web
DRUM=/mnt/sdcard/e1-linux/drum

echo "== date"; date; echo "now=$(date +%s)"
echo "== addr"; ip -4 addr show 2>&1 | sed -n 's/^[[:space:]]*inet /inet /p'
echo "== default route"; ip route 2>/dev/null | head -5
echo "== listen 18080"
netstat -ltn 2>/dev/null | grep 18080 || echo "no 18080 in netstat"
if command -v ss >/dev/null 2>&1; then
    ss -lntp 2>/dev/null | grep 18080 || echo "no 18080 in ss"
fi

echo "== token files"
ls -l "$BASE/token.drum" "$BASE/token.drum.exp" 2>&1
T=$(cat "$BASE/token.drum" 2>/dev/null || :)
EXP=$(cat "$BASE/token.drum.exp" 2>/dev/null || :)
echo "token_len=${#T} exp=$EXP"

# Use the patched picker when it is deployed; otherwise wlan0 + old fallback.
IP=
if [ -f "$BASE/api.sh" ]; then
    sed -n '/^launch_ip()/,/^}/p' "$BASE/api.sh" > /tmp/qr-diag-ip.sh 2>/dev/null
    if [ -s /tmp/qr-diag-ip.sh ]; then
        . /tmp/qr-diag-ip.sh
        IP=$(launch_ip)
    fi
fi
if [ -z "$IP" ]; then
    IP=$(ip -4 addr show wlan0 2>/dev/null | sed -n 's/.*inet \([0-9.]*\).*/\1/p' | head -1 || :)
    [ -n "$IP" ] || IP=192.168.2.194
fi
echo "pick_ip=$IP"

URL="http://$IP:18080/$T/drum"
echo "url_len=${#URL} url_sha256=$(printf '%s' "$URL" | sha256sum | cut -d' ' -f1)"

# Self-request via the LAN address: proves bind + routing independently of
# the phone.  "/" may be 401/403/302 - any code means the TCP/HTTP path works.
for p in "/" "/$T/drum"; do
    code=$(wget -S -O /dev/null "http://$IP:18080$p" 2>&1 \
           | sed -n 's/^[[:space:]]*HTTP\/[0-9.]* \([0-9][0-9][0-9]\).*/\1/p' | head -1)
    [ -n "$code" ] || code=no_response
    echo "self_get $p -> $code"
done

if "$DRUM/e1qr" -b 1 -o /tmp/qr-diag.pbm "$URL" >/dev/null 2>&1; then
    echo "pbm_sha256=$(sha256sum /tmp/qr-diag.pbm | cut -d' ' -f1)"
    head -2 /tmp/qr-diag.pbm | tr '\n' ' '; echo
else
    echo "e1qr failed"
fi

echo "== ftp tools"
for a in ftpd tcpsvd ftpget ftpput nc wget; do
    if busybox --list 2>/dev/null | grep -qx "$a"; then
        echo "busybox_$a=yes"
    else
        echo "busybox_$a=no"
    fi
done
if [ -x "$BASE/e1ftpd" ]; then
    echo "e1ftpd=yes"
    md5sum "$BASE/e1ftpd"
    "$BASE/e1ftpd" 2>&1 | head -1
else
    echo "e1ftpd=missing"
fi
command -v vsftpd >/dev/null 2>&1 && echo "vsftpd=yes" || echo "vsftpd=no"
command -v curl >/dev/null 2>&1 && echo "curl=yes" || echo "curl=no"
FTP_ROOT=/mnt/sdcard/e1-linux/drum/samples
[ -d "$FTP_ROOT" ] && echo "ftp_root_dir=yes" || echo "ftp_root_dir=no"
[ -w "$FTP_ROOT" ] && echo "ftp_root_writable=yes" || echo "ftp_root_writable=no"
[ -f "$BASE/ftpctl.sh" ] && sh "$BASE/ftpctl.sh" status
