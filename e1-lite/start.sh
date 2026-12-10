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
export LC_CTYPE=C.UTF-8

# --- input nodes by capability, not by enumeration number -------------------
# Same problem the launcher solved in launcher/run.sh: event3/event1/event0 are
# registration order, not identity, so a USB/BLE HID device appearing first
# leaves this app looking at the wrong nodes.  The probe is duplicated rather
# than sourced from a library on purpose -- e1-lite runs from /userdata and must
# not depend on anything on the SD card that could be absent or mid-update, the
# way it already keeps its own copy of the Qt environment above.  Unlike the
# launcher, a failed probe here falls back to the historic nodes instead of
# handing the screen to native: nothing supervises this script, and exiting
# would leave a black display.
input_nodes() { # input_nodes touch|key -> "eventN eventM ..." in preference order
    awk -v want="${1:-key}" '
        function evbit(hexv, b,  d) {
            # Busybox awk builds exist with no math support at all (no ^, no
            # int()) and awk has no and()/or() anywhere, so the B: EV bitfield is
            # tested the only portable way left: bits 0-3 are the last hex digit,
            # and a bit is then just membership in that digit set.  EV_KEY is
            # bit 1 and EV_ABS is bit 3, which is all this probe needs.
            d = toupper(substr(hexv, length(hexv), 1))
            if (d == "") return 0
            if (b == 1) return index("2367ABEF", d) > 0
            if (b == 3) return index("89ABCDEF", d) > 0
            return 0
        }
        function note() {
            if (ev == "") return
            if (want == "touch") {
                if (evbit(evhex, 3)) {
                    nabs = nabs + 1
                    if (name ~ /touch|[Gg]oodix|gt[0-9]|fts|cap|st16|panel/) {
                        if (hit == "") hit = ev; else hit = hit " " ev
                    } else if (miss == "") miss = ev; else miss = miss " " ev
                }
            } else if (evbit(evhex, 1) && !evbit(evhex, 3) && phys !~ /ALSA/) {
                if (name ~ /keys/) {
                    if (hit == "") hit = ev; else hit = hit " " ev
                } else if (miss == "") miss = ev; else miss = miss " " ev
            }
            ev = ""; evhex = ""; phys = ""; name = ""
        }
        BEGIN { ev = ""; evhex = ""; phys = ""; name = ""; hit = ""; miss = ""; nabs = 0 }
        /^N: / { if (match($0, /Name="[^"]*"/)) name = substr($0, RSTART + 6, RLENGTH - 7) }
        /^P: / { phys = substr($0, index($0, "=") + 1) }
        /^H: / { h = $0; sub(/^H: Handlers=/, "", h); nh = split(h, ha, " "); for (j = 1; j <= nh; j++) if (ha[j] ~ /^event[0-9]+$/) { ev = ha[j]; break } }
        /^B: EV=/ { evhex = substr($0, 7); sub(/[ \t]+$/, "", evhex) }
        /^[ \t]*$/ { note() }
        END {
            note()
            # A gamepad also declares EV_ABS, and Qt reading two touchscreen
            # nodes turns its axes into taps.  So an EV_ABS device whose name
            # says nothing about touch is only used when it is the one and only
            # absolute device on the board.
            if (want == "touch") {
                if (hit == "" && nabs == 1) hit = miss
                printf "%s\n", hit
            } else {
                if (hit == "") printf "%s\n", miss
                else if (miss == "") printf "%s\n", hit
                else printf "%s %s\n", hit, miss
            }
        }
    ' "${E1_INPUT_TABLE:-/proc/bus/input/devices}" 2>/dev/null || :
}

# dev_join SEP NODES... -> SEP-joined /dev/input/<node>, existing nodes only.
dev_join() {
    dj_sep=$1; shift; dj_out=""
    for dj_n in "$@"; do
        [ -n "$dj_n" ] || continue
        [ -c "/dev/input/$dj_n" ] || continue
        dj_new="/dev/input/$dj_n"
        case "$dj_sep$dj_out$dj_sep" in
            *"$dj_sep$dj_new$dj_sep"*) continue ;;
        esac
        if [ -z "$dj_out" ]; then dj_out="$dj_new"; else dj_out="$dj_out$dj_sep$dj_new"; fi
    done
    printf '%s' "$dj_out"
}

TS_PROBED=$(input_nodes touch)
KBD_PROBED=$(input_nodes key)
TS_PARAM=$(dev_join : $TS_PROBED ${E1_INPUT_TOUCH:-event0})
KBD_PARAM=$(dev_join : $KBD_PROBED ${E1_INPUT_KEYS:-event3 event1})
printf '[input] probed touch=[%s] keys=[%s] -> touch="%s" keys="%s"\n' \
    "$TS_PROBED" "$KBD_PROBED" "$TS_PARAM" "$KBD_PARAM" >>"$RUNTIME/qml.log" 2>/dev/null || :
[ -n "$TS_PARAM" ] || TS_PARAM=/dev/input/${E1_INPUT_TOUCH:-event0}

TTY_DEV=${E1_LAUNCHER_TTY:-/dev/ttyS4}
QT_PLAT=linuxfb:fb=/dev/fb0:size=320x320:mmSize=320x320:offset=0x0
if [ -c "$TTY_DEV" ]; then QT_PLAT="$QT_PLAT:tty=$TTY_DEV"; fi
export QT_QPA_PLATFORM=$QT_PLAT
export QT_QPA_EVDEV_KEYBOARD_PARAMETERS=$KBD_PARAM
export QT_QPA_EVDEV_TOUCHSCREEN_PARAMETERS=$TS_PARAM:rotate=0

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
