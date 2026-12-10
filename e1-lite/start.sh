#!/bin/sh
set -eu
BASE=/userdata/system/e1-lite
RUNTIME=/tmp/e1-lite
mkdir -p "$RUNTIME"

export QT_QPA_PLATFORM_PLUGIN_PATH=/usr/lib/qt/plugins/
export QT_QPA_FONTDIR=/data/fonts/
export QMLSCENE_DEVICE=softwarecontext
export QT_QUICK_BACKEND=software
export QT_QUICK_RENDER_LOOP=basic
export QT_QPA_FB_DRM=1
export QT_LINUXFB_DRM_LOGO=/etc/sogou/boot.bmp
export QT_QPA_PLATFORM=linuxfb:fb=/dev/fb0:size=320x320:mmSize=320x320:offset=0x0:tty=/dev/ttyS4
export QT_QPA_EVDEV_KEYBOARD_PARAMETERS=/dev/input/event3:/dev/input/event1
export QT_QPA_EVDEV_TOUCHSCREEN_PARAMETERS=/dev/input/event0:rotate=0
export LC_CTYPE=C.UTF-8

printf '127.0.0.1:18081 stream tcp nowait root /bin/sh sh %s/api.sh %s\n' "$BASE" "$BASE" > "$RUNTIME/inetd.conf"
inetd -f -e "$RUNTIME/inetd.conf" &
HTTPD=$!
cleanup() {
    kill "$HTTPD" 2>/dev/null || :
    wait "$HTTPD" 2>/dev/null || :
}
trap cleanup EXIT INT TERM
# P0-2: qmlscene is exec'd, so this shell has no pid to hand a trimmer and the
# log would otherwise grow for the whole life of the session (Qt prints one line
# per warning, and a stalled render loop repeats them).  The watcher form matches
# the process by cmdline and exits with it.  The file stays append-only, which is
# what makes the in-place trim free space.
: >>"$RUNTIME/qml.log" 2>/dev/null || :
LC=/mnt/sdcard/e1-linux/e1web/logcap.sh
if [ -f "$LC" ] && command -v setsid >/dev/null 2>&1; then
    setsid sh "$LC" -watch "$BASE/qml/main.qml" "$RUNTIME/qml.log" \
        "${E1_LOG_MAX:-262144}" "${E1_LOG_KEEP:-65536}" \
        </dev/null >/dev/null 2>&1 &
fi
exec qmlscene "$BASE/qml/main.qml" >>"$RUNTIME/qml.log" 2>&1
