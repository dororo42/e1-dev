#!/bin/sh
# Framebuffer launcher for E1 (320x320), started from /userdata/system/SogouE1
# (the hook read by /usr/bin/SogouLunch.sh) on every boot by default.
#
# Exit-code contract with the hook:
#   42     explicit native choice / idle timeout -> native for this boot
#   other  startup failure / crash              -> hook handles fallback
BASE=/userdata/system/launcher
# E1_LAUNCHER_RT lets a test instance use its own runtime dir (token.js) so it
# never disturbs the launcher that is on screen.
RT=${E1_LAUNCHER_RT:-/tmp/e1launcher}
LOG=/tmp/e1launcher.log
WEB=/mnt/sdcard/e1-linux/e1web
DRUM=/mnt/sdcard/e1-linux/drum
# The init environment may lack the sbin dirs where ip/ifconfig/wpa/dhcpcd are.
PATH=/usr/sbin:/sbin:/usr/bin:/bin:${PATH:-}
export PATH

# --- bounded logs -----------------------------------------------------------
# /tmp is a 245 MB tmpfs and $WEB is the SD card, and every log below is
# append-only across restarts, so a crash loop or a multi-day soak can fill the
# same filesystem the engines write their state and FIFOs to (a 30 MB
# ble-midi-bridge.log was seen).  One budget everywhere, matching the rule
# vmpcctl.sh/shufflectl.sh already use: once a file passes MAX, keep only the
# newest KEEP bytes and truncate IN PLACE.  Renaming instead would be wrong --
# a writer that opened the file with O_APPEND keeps its inode and would carry on
# appending to an orphan copy that nothing ever trims.
LOG_MAX=${E1_LOG_MAX:-262144}
LOG_KEEP=${E1_LOG_KEEP:-65536}
# The launcher log is the noisiest and the least valuable, so it keeps its own
# tighter budget: newest 64 KiB once past 128 KiB.
LOG_MAX_SELF=${E1_LOG_MAX_SELF:-131072}
case "$LOG_MAX" in ''|*[!0-9]*) LOG_MAX=262144 ;; esac
case "$LOG_KEEP" in ''|*[!0-9]*) LOG_KEEP=65536 ;; esac
case "$LOG_MAX_SELF" in ''|*[!0-9]*) LOG_MAX_SELF=131072 ;; esac
[ "$LOG_KEEP" -lt "$LOG_MAX" ] 2>/dev/null || LOG_KEEP=$((LOG_MAX / 4))

# Every unbounded writer the launcher can see, whether or not the owning script
# trims its own file (defence in depth; a trim is a no-op below the threshold).
# NO state files are listed here on purpose: /tmp/e1-drum-state.json is the idle
# keep-alive source (api.sh activity_now() reads its mtime and drumd rewrites it
# only on a real state change), and $WEB/status.tmp, drum-kit.last, bt-*.active,
# token and the *.pid files are engine/session state, not logs.
LOGGED="$WEB/bt.log $WEB/bt-scan.log $WEB/launch.err $WEB/poweroff.log \
$WEB/drumd.log $WEB/drum-bridge.log $WEB/picoloop.log $WEB/bridge.log \
$WEB/inetd.log $WEB/ap/hostapd.log $WEB/ap/dnsmasq.log $WEB/headless-start.log \
$WEB/headless-engine.log $DRUM/net-events.log $DRUM/drumd.log \
/tmp/e1-act.log /tmp/e1-bt.log /tmp/e1-poweroff.log \
/tmp/e1-picoloop-triggers.log /tmp/e1-vmpc-cgi/note.log \
/tmp/e1-ftp/ftpd.log /tmp/e1-webdav/webdavd.log /tmp/e1-shuffle/e1rs.log \
/tmp/e1-vmpc/vmpc.log /tmp/padwolf-events.log /tmp/padwolf-inetd.log \
/tmp/e1-bridge/ble-midi-bridge.log /tmp/e1-bridge/ble-midi-hex.log \
/tmp/e1-bridge/ble-midi-discovery.log \
/tmp/e1-drum-bridge/ble-midi-bridge.log /tmp/e1-drum-bridge/ble-midi-hex.log \
/tmp/e1-drum-bridge/ble-midi-discovery.log"

trim_log() { # trim_log FILE [MAX] [KEEP] -- cap one append-only log in place
    tf=${1:-}
    [ -f "$tf" ] || return 0
    tmax=${2:-$LOG_MAX}
    tkeep=${3:-$LOG_KEEP}
    tsz=$(wc -c <"$tf" 2>/dev/null || echo 0)
    case "$tsz" in ''|*[!0-9]*) return 0 ;; esac
    [ "$tsz" -gt "$tmax" ] || return 0
    # Scratch copy in RAM: a full SD card must not be made worse by the trimmer,
    # and a killed trimmer must not leave a .rot file next to the log.
    # mktemp is O_EXCL: a predictable /tmp name could be symlinked to a root-owned
    # file and truncated by the launcher's watchdog.
    [ -L "$tf" ] && return 0
    ttmp=$(mktemp /tmp/.e1trim.XXXXXX 2>/dev/null || :)
    [ -n "$ttmp" ] || return 0
    if tail -c "$tkeep" "$tf" >"$ttmp" 2>/dev/null; then
        cat "$ttmp" >"$tf" 2>/dev/null || :
    fi
    rm -f "$ttmp" 2>/dev/null || :
}

# trim_logs: the launcher log on its own budget, everything else on LOG_MAX.
trim_logs() {
    trim_log "$LOG" "$LOG_MAX_SELF" "$LOG_KEEP"
    for lf in $LOGGED; do
        trim_log "$lf"
    done
}

if [ -L "$LOG" ]; then
    echo "refusing symlink launcher log: $LOG" >&2
    exit 1
fi
touch "$LOG"
chmod 600 "$LOG"
# Trim at boot as well as from the watchdog: the launcher may hand over to the
# native app long before its next 30 s round, and engines outlive this script.
trim_logs
# A second UI can open card0 and the same evdev devices without owning the
# display. Never launch behind native or overwrite a live runtime directory.
for p in $(pidof SogouE1 qmlscene 2>/dev/null); do
    exe=$(readlink "/proc/$p/exe" 2>/dev/null || :)
    if [ "$exe" = /usr/bin/SogouE1 ] ||
       { [ "${exe##*/}" = qmlscene ] &&
         tr '\0' '\n' < "/proc/$p/cmdline" 2>/dev/null | grep -Fxq "$RT/main.qml"; }; then
        echo "[run] refuse concurrent UI pid=$p; restart through existing UI hook" >>"$LOG"
        exit 75
    fi
done
mkdir -p "$RT"
chmod 700 "$RT"
QPID=
KEEP_PID=
BT_BOOT_PID=
ATTACH_PID=
UI_UP=0

# --- keep Bluetooth alive across the handover to the native app ------------
# Nothing the launcher runs closes Bluetooth: the hook only stops the web
# audio engines (stop_web_audio), run.sh's cleanup kills its own UI and
# keep-alive, and every BT code path (ensure_bt here, bt-up.sh, the MIDI
# bridge, stop-drum.sh) is bring-up only.  The native UI, however, re-opens
# the radio its own way when it takes the screen (libDeviceIo rk_bt_init:
# "echo 0 >/sys/class/rfkill/rfkill0/state && usleep 10000", then one
# "cat /usr/bin/bt_init.sh | grep rtk_hciattach" attempt, then its own
# bluetoothd, and it kills the running bluetoothd first).  That single attach
# attempt has no retry, so a controller left by the launcher at 1.5 Mbaud and
# only 10 ms of power-off can come back as "no hci0 at all", which is the
# reported "Bluetooth was turned off after the idle return".
# Repair it from outside the UI instead of changing the vendor path: self-
# limiting checks after the handover, using the installed bt-up.sh (idempotent;
# when hci0 exists it only does hciconfig up + BlueZ power on, and when it is
# missing it performs the real ~2 s rfkill cycle before re-attaching).  No
# service is installed, the child exits by itself, and WiFi / the sound card /
# padwolf / vmpc are not touched.
#
# The window is bounded but no longer fixed at two rounds (40 s, which is what
# the risk list called P2-5).  Rounds are E1_BT_GUARD_GAP seconds apart and run
# up to E1_BT_GUARD_ROUNDS times (default 20 s x 9 = ~3 min):
#   - rounds 1-2 are unconditional, as before.  The vendor's own rk_bt_init is
#     still finishing there and a transient "no hci0" for 7-14 s is normal, so
#     the early rounds only ever issue idempotent bring-up.
#   - from round 3 on the guard stops as soon as hci0 exists again.  A missing
#     node is the failure signature (the single rtk_hciattach attempt gave up);
#     a present adapter is a finished handover, and continuing to poke it would
#     only risk overriding a deliberate "Bluetooth off" in the native UI.
# So the guarantee becomes "a controller that never came back is re-attached
# for up to three minutes", not "the launcher keeps Bluetooth on forever".
bt_handover_guard() {
    [ "${E1_SKIP_BT_GUARD:-0}" = 1 ] && return 0
    [ -f "$WEB/bt-up.sh" ] || return 0
    rounds=${E1_BT_GUARD_ROUNDS:-9}
    case "$rounds" in ''|*[!0-9]*) rounds=9 ;; esac
    gap=${E1_BT_GUARD_GAP:-20}
    case "$gap" in ''|*[!0-9]*) gap=20 ;; esac
    # Override point for the health probe: a rehearsal can point it at a scratch
    # file and exercise the round logic without touching the radio.
    hci=${E1_BT_HCI_NODE:-/sys/class/bluetooth/hci0}
    setsid sh -c '
        w=$1
        r=$2
        g=$3
        h=$4
        i=1
        while [ "$i" -le "$r" ]; do
            sleep "$g"
            if [ "$i" -gt 2 ] && [ -e "$h" ]; then
                echo "[bt] handover guard round=$i hci0=present, done"
                break
            fi
            echo "[bt] handover guard round=$i $(sh "$w/bt-up.sh" 2>&1 || :)"
            i=$((i + 1))
        done
        echo "[bt] handover guard complete rounds=$((i - 1))"
    ' _ "$WEB" "$rounds" "$gap" "$hci" </dev/null >>"$LOG" 2>&1 &
    return 0
}

# Cancel only the bootstrap children this launcher spawned, before the hook
# hands the UART/rfkill to the native UI.  Never kill by global process name:
# that can take down an attach process the native UI just started.
bt_bootstrap_cancel() {
    if [ -n "$BT_BOOT_PID" ]; then
        if kill -0 "$BT_BOOT_PID" 2>/dev/null; then
            kill -TERM "$BT_BOOT_PID" 2>/dev/null || :
            sleep 0.3
            kill -0 "$BT_BOOT_PID" 2>/dev/null && kill -KILL "$BT_BOOT_PID" 2>/dev/null || :
        fi
        wait "$BT_BOOT_PID" 2>/dev/null || :
        BT_BOOT_PID=
    fi
    if [ -n "$ATTACH_PID" ]; then
        if kill -0 "$ATTACH_PID" 2>/dev/null; then
            kill -TERM "$ATTACH_PID" 2>/dev/null || :
            sleep 0.3
            kill -0 "$ATTACH_PID" 2>/dev/null && kill -KILL "$ATTACH_PID" 2>/dev/null || :
        fi
        wait "$ATTACH_PID" 2>/dev/null || :
        ATTACH_PID=
    fi
}

cleanup_ui() {
    bt_bootstrap_cancel
    if [ -n "$QPID" ] && kill -0 "$QPID" 2>/dev/null; then
        kill -TERM "$QPID" 2>/dev/null || :
        sleep 1
        kill -0 "$QPID" 2>/dev/null && kill -KILL "$QPID" 2>/dev/null
        wait "$QPID" 2>/dev/null || :
    fi
    # Leave KEEP_PID alone: watchdog_loop is backgrounded with its stdio off,
    # has a bounded tail (E1_KEEP_TAIL rounds after QPID dies), skips ensure_bt
    # during that tail, and exits by itself.  Killing it here defeated the very
    # crash/handover upkeep window the loop exists to provide; the hook can
    # exec the native app without waiting for the tail to finish.
    # The UI is gone and the hook is about to exec the native app: arm the
    # Bluetooth re-check.  Gated on UI_UP so a refused/never-started instance
    # (exit 75) and a QA instance that never owned the screen leave the live
    # stack alone.
    [ "${UI_UP:-0}" = 1 ] && bt_handover_guard
    rm -rf "$RT"
}
trap cleanup_ui EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
trap 'exit 129' HUP
TOK=$(cat "$WEB/token" 2>/dev/null || :)
case "$TOK" in ''|*[!0-9a-fA-F]*) TOK= ;; esac
IDLE=${E1_LAUNCHER_IDLE:-300}
case "$IDLE" in ''|*[!0-9]*) IDLE=300 ;; esac
# Page-2 title; the page is a list of launch tools, so the default is neutral.
# Override at boot with E1_LAUNCHER_TOOLS="..."; quotes/backslashes are dropped
# because the value is embedded in a JS string literal.
TOOLS=$(printf '%s' "${E1_LAUNCHER_TOOLS:-工具}" | tr -d '"\\')
printf '.pragma library\nvar TOK = "%s";\nvar IDLE = %s;\nvar TOOLS_TITLE = "%s";\n' \
    "$TOK" "$IDLE" "$TOOLS" > "$RT/token.js"
chmod 600 "$RT/token.js"
cp -f "$BASE/qml/main.qml" "$RT/main.qml"
cp -f "$BASE/qml/api-gen.js" "$RT/api-gen.js"
# Split pages/components are loaded by relative imports from main.qml.  Clear
# the old copies so a renamed/removed component never lingers in /tmp.
rm -rf "$RT/pages" "$RT/components"
mkdir -p "$RT/pages" "$RT/components"
cp -R "$BASE/qml/pages/." "$RT/pages/" 2>/dev/null || :
cp -R "$BASE/qml/components/." "$RT/components/" 2>/dev/null || :

# The launcher buttons POST to the local API.  After a cold boot nothing else
# starts it, so bring it up here (idempotent, LAN-only).  Backgrounded so the
# UI appears without waiting for inetd.  Its token lines are filtered out.
if [ -f "$WEB/start.sh" ]; then
    ( /bin/sh "$WEB/start.sh" 2>&1 | sed -e '/access token:/d' -e '/open: http/d' >>"$LOG" ) &
fi

export QT_QPA_PLATFORM_PLUGIN_PATH=/usr/lib/qt/plugins/
export QT_QPA_FONTDIR=/usr/share/fonts
export QMLSCENE_DEVICE=softwarecontext
export QT_QUICK_BACKEND=software
export QT_QUICK_RENDER_LOOP=basic
export QT_QPA_FB_DRM=1
export QT_LINUXFB_DRM_LOGO=/etc/sogou/boot.bmp

# --- input nodes by capability, not by enumeration number -------------------
# These exports used to name event3 (adc-keys), event1 (rk8xx_pwrkey) and event0
# (the panel) outright.  Those numbers are registration order, not identity: a
# USB/BLE HID device, or a kernel that probes the panel after another input
# driver, moves the panel to a different node and Qt then reports nothing at all
# -- the launcher just stops answering taps and buttons.  Resolve the same two
# channels from what each node declares instead: EV_ABS (bit 3 of B: EV) is the
# touchscreen, EV_KEY (bit 1) without EV_ABS and not an ALSA sound-card jack is
# the keys.  A name that says so ranks ahead of one that does not, and the
# historic numbers stay in the list, so a kernel that numbers them the old way
# gets byte-for-byte the previous value -- which is pinned, along with the
# renumbered case, by launcher/tests/run-input-probe-test.sh.  The table is
# parsed with awk because a `while read` loop over a block file hangs this
# shell; E1_INPUT_TABLE points the probe at a captured table for that test and
# for bench diagnosis, and defaults to the kernel's own view.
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

# dev_join SEP NODES... -> SEP-joined /dev/input/<node> for nodes that exist,
# duplicates dropped, order preserved.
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
# The channels this file has always used, kept as the fallback list.
TS_ORIG=${E1_INPUT_TOUCH:-event0}
KBD_ORIG=${E1_INPUT_KEYS:-event3 event1}
TS_PARAM=$(dev_join : $TS_PROBED $TS_ORIG)
KBD_PARAM=$(dev_join : $KBD_PROBED $KBD_ORIG)
printf '[input] probed touch=[%s] keys=[%s] -> touch="%s" keys="%s"\n' \
    "$TS_PROBED" "$KBD_PROBED" "$TS_PARAM" "$KBD_PARAM" >>"$LOG"
if [ -z "$TS_PARAM" ]; then
    # No touchscreen node at all: a 320x320 UI you cannot touch is worse than the
    # native app, so hand the screen back for this boot instead of guessing.
    echo "[input] no touchscreen evdev node, going native" >>"$LOG"
    exit 42
fi

# This board routes one serial to two jobs: the linuxfb console below and the
# rtk_h5 Bluetooth UART in bt_attach.  Overridable, default unchanged; named
# only when the node exists, because a linuxfb that is told to use a missing tty
# fails to open the console instead of just having no console.
TTY_DEV=${E1_LAUNCHER_TTY:-/dev/ttyS4}
HCI_NODE=${E1_BT_HCI_NODE:-/sys/class/bluetooth/hci0}
QT_PLAT=linuxfb:fb=/dev/fb0:size=320x320:mmSize=320x320:offset=0x0
if [ -c "$TTY_DEV" ]; then
    QT_PLAT="$QT_PLAT:tty=$TTY_DEV"
else
    echo "[run] $TTY_DEV absent, starting linuxfb without a tty" >>"$LOG"
fi
export QT_QPA_PLATFORM=$QT_PLAT
export QT_QPA_EVDEV_KEYBOARD_PARAMETERS=$KBD_PARAM
export QT_QPA_EVDEV_TOUCHSCREEN_PARAMETERS=$TS_PARAM:rotate=0
export LC_CTYPE=C.UTF-8
export LD_LIBRARY_PATH=/data/system/lib:/data:$LD_LIBRARY_PATH

# adb must stay available while this launcher owns the screen.  The native
# UI is what normally brings up the USB gadget and adbd (it runs
# /etc/init.d/S50usbdevice start adb); in launcher mode that app never runs,
# so the gadget/adbd are set up here, idempotently, and re-checked while the
# UI is up.  Nothing here touches the sound card or any engine.
adbd_up() {
    pidof adbd >/dev/null 2>&1 && return 0
    ps | grep -q '[a]dbd' && return 0
    return 1
}

ensure_adb() {
    cf=/sys/kernel/config/usb_gadget/rockchip
    cfg=$cf/configs/b.1
    oem=/oem/.usb_config
    udc=$(cat "$cf/UDC" 2>/dev/null || :)
    # The vendor gadget reads /oem/.usb_config on every start.  A bare
    # "S50usbdevice start" only re-reads that file: it cannot recover a
    # MTP-only binding or a commented-out usb_adb_en.  Force the explicit
    # "start adb" path (which rewrites /oem/.usb_config and rebinds UDC)
    # whenever the persistent switch or the adb function is missing.
    adb_enabled=0
    grep -Eq '^usb_adb_en$' "$oem" 2>/dev/null && adb_enabled=1
    adb_function=0
    for f in "$cfg"/f[0-9]; do
        [ -L "$f" ] || continue
        case "$(readlink "$f")" in
            */ffs.adb) adb_function=1 ;;
        esac
    done
    if [ -z "$udc" ] || [ "$adb_enabled" != 1 ] || [ "$adb_function" != 1 ]; then
        echo "[run] adb usb function down, forcing S50usbdevice start adb" >>"$LOG"
        /etc/init.d/S50usbdevice start adb >>"$LOG" 2>&1 || :
        sleep 1
    fi
    if ! adbd_up; then
        echo "[run] adbd missing, starting it directly" >>"$LOG"
        start-stop-daemon --start --quiet --background --exec /usr/bin/adbd >>"$LOG" 2>&1 || :
    fi
}

# --- station WiFi while the launcher owns the screen ----------------------
# The native SogouE1 app is what normally starts wpa_supplicant and dhcpcd.
# In launcher mode that app never runs, so wlan0 would stay down and FTP/QR
# would never get an address.  Start the same station link here: read-only use
# of the native config, no file is written, an already running daemon is
# reused, and nothing is stopped when the launcher exits so the native UI can
# keep using the same daemons.
net_addr4() {
    a=$(ip -4 addr show "$1" 2>/dev/null \
        | sed -n 's/.*inet \([0-9.]*\).*/\1/p' | head -1 || :)
    [ -n "$a" ] || a=$(ifconfig "$1" 2>/dev/null \
        | sed -n 's/.*inet addr:\([0-9.]*\).*/\1/p' | head -1 || :)
    [ -n "$a" ] || a=$(ifconfig "$1" 2>/dev/null \
        | sed -n 's/.*inet \([0-9.]*\).*/\1/p' | head -1 || :)
    printf '%s' "$a"
}

net_ready() {
    a=$(net_addr4 wlan0)
    case "$a" in ''|127.*|169.254.*) return 1 ;; esac
    return 0
}

ensure_net() {
    wpac=/data/cfg/wpa_supplicant.conf
    if [ ! -f "$wpac" ]; then
        echo "[net] $wpac missing; leaving WiFi to the native app" >>"$LOG"
        return 1
    fi
    wpab=$(command -v wpa_supplicant 2>/dev/null || printf '/usr/sbin/wpa_supplicant')
    dhcb=$(command -v dhcpcd 2>/dev/null || printf '/sbin/dhcpcd')
    [ -x "$wpab" ] || { echo "[net] wpa_supplicant not found" >>"$LOG"; return 1; }
    n=0
    dhcp_child=
    while [ "$n" -lt 12 ]; do
        if net_ready; then
            echo "[net] wlan0 ready: $(net_addr4 wlan0)" >>"$LOG"
            return 0
        fi
        ip link set wlan0 up >>"$LOG" 2>&1 || :
        if ! pidof wpa_supplicant >/dev/null 2>&1; then
            echo "[net] starting wpa_supplicant (native config, read-only)" >>"$LOG"
            "$wpab" -B -i wlan0 -c "$wpac" >>"$LOG" 2>&1 || :
        fi
        if ! pidof dhcpcd >/dev/null 2>&1; then
            if [ -n "$dhcp_child" ] && kill -0 "$dhcp_child" 2>/dev/null; then
                :   # previous dhcpcd is still waiting for its lease
            elif [ -x "$dhcb" ]; then
                echo "[net] starting dhcpcd" >>"$LOG"
                "$dhcb" wlan0 -AL -t 0 >>"$LOG" 2>&1 &
                dhcp_child=$!
            fi
        fi
        sleep 5
        n=$((n + 1))
    done
    if net_ready; then
        echo "[net] wlan0 ready: $(net_addr4 wlan0)" >>"$LOG"
        return 0
    fi
    echo "[net] no address after ${n}x5s; check /data/cfg/wpa_supplicant.conf" >>"$LOG"
    return 1
}

# --- Bluetooth while the launcher owns the screen --------------------------
# The native SogouE1 app is what normally unblocks the BT rfkill, attaches the
# Realtek H5 UART and starts BlueZ:
#   rtk_hciattach -n -s 115200 /dev/ttyS4 rtk_h5
#   /usr/libexec/bluetooth/bluetoothd -C -n -d -E
# (both visible in native-mode process baselines).  In launcher mode that app
# never runs, so hci0 stays absent, rfkill stays soft-blocked and every
# bluetoothctl scan in drum/PicoLoop fails silently.  Bring the same stack up
# here: read-only, idempotent, existing daemons are reused, nothing is killed
# on exit so the native UI can keep using them.
bt_up() {
    [ -e "$HCI_NODE" ] && return 0
    command -v rfkill >/dev/null 2>&1 && rfkill unblock bluetooth >/dev/null 2>&1 || :
    # Vendor power gate on this board (rfkill0 = bt_default).
    if [ -e /sys/class/rfkill/rfkill0/state ]; then
        cat /sys/class/rfkill/rfkill0/state 2>/dev/null | grep -q '^1$' \
            || echo 1 > /sys/class/rfkill/rfkill0/state 2>/dev/null || :
    fi
    return 0
}

# The N_HCI line discipline lives in hci_uart.ko.  Native SogouE1 loads it;
# a launcher-only boot does not, and rtk_hciattach then aborts with
# "Can't set line discipline 22, Invalid argument" and hci0 never appears.
bt_ldisc() {
    grep -q 'n_hci' /proc/tty/ldiscs 2>/dev/null && return 0
    for m in /usr/lib/modules/hci_uart.ko /lib/modules/hci_uart.ko; do
        [ -f "$m" ] || continue
        insmod "$m" >/dev/null 2>&1 || :
        grep -q 'n_hci' /proc/tty/ldiscs 2>/dev/null && return 0
    done
    echo "[bt] no n_hci ldisc (hci_uart.ko missing?)" >>"$LOG"
    return 1
}

bt_attach() {
    # Without the UART node there is nothing to attach and the wait below would
    # burn 10 s on every watchdog round; say so once and let ensure_bt report it.
    [ -c "$TTY_DEV" ] || { echo "[bt] $TTY_DEV absent, cannot attach the BT UART" >>"$LOG"; return 1; }
    if { [ -z "$ATTACH_PID" ] || ! kill -0 "$ATTACH_PID" 2>/dev/null; } && \
       [ -x /usr/bin/rtk_hciattach ]; then
        echo "[bt] starting rtk_hciattach ($TTY_DEV rtk_h5)" >>"$LOG"
        if command -v setsid >/dev/null 2>&1; then
            # Passed as a positional, not spliced into the script text, so a
            # path with metacharacters in E1_LAUNCHER_TTY stays data.
            setsid sh -c 'exec /usr/bin/rtk_hciattach -n -s 115200 "$1" rtk_h5' \
                x "$TTY_DEV" >>"$LOG" 2>&1 </dev/null &
        else
            /usr/bin/rtk_hciattach -n -s 115200 "$TTY_DEV" rtk_h5 \
                >>"$LOG" 2>&1 </dev/null &
        fi
        # Own the child we spawned; never infer ownership from global pidof.
        ATTACH_PID=$!
    fi
    # hci0 registers a couple of seconds after the firmware handshake.
    n=0
    while [ ! -e "$HCI_NODE" ] && [ "$n" -lt 10 ]; do
        sleep 1
        n=$((n + 1))
    done
    [ -e "$HCI_NODE" ]
}

# A chip left half-initialised by an earlier aborted attach answers no H5
# sync ("OP_H5_SYNC Transmission timeout"); toggling the rfkill power gate
# resets it.
bt_power_cycle() {
    [ -e /sys/class/rfkill/rfkill0/state ] || return 0
    echo 0 > /sys/class/rfkill/rfkill0/state 2>/dev/null
    sleep 1
    echo 1 > /sys/class/rfkill/rfkill0/state 2>/dev/null
    sleep 1
}

ensure_bt() {
    if [ -e "$HCI_NODE" ]; then
        # Already attached (native leftovers or an earlier round): only make
        # sure the adapter is up and BlueZ is running.
        hciconfig hci0 up >/dev/null 2>&1 || :
        if ! pidof bluetoothd >/dev/null 2>&1 && [ -x /usr/libexec/bluetooth/bluetoothd ]; then
            echo "[bt] hci0 present, starting bluetoothd" >>"$LOG"
            start-stop-daemon --start --quiet --background \
                --exec /usr/libexec/bluetooth/bluetoothd -- -C -n -d -E >>"$LOG" 2>&1 || :
            n=0
            while ! pidof bluetoothd >/dev/null 2>&1 && [ "$n" -lt 5 ]; do
                sleep 1
                n=$((n + 1))
            done
        fi
        # BlueZ may have been restarted with the adapter powered off.
        if pidof bluetoothd >/dev/null 2>&1 && command -v bluetoothctl >/dev/null 2>&1; then
            bluetoothctl --timeout 3 power on >/dev/null 2>&1 || :
        fi
        return 0
    fi
    bt_up
    bt_ldisc || :
    if ! bt_attach; then
        # The earlier EINVAL attaches can leave the controller without H5
        # sync; one power-cycle plus retry is enough to recover it.  Only stop
        # the attach process this launcher owns, never a native UI attach.
        if [ -n "$ATTACH_PID" ] && kill -0 "$ATTACH_PID" 2>/dev/null; then
            kill -KILL "$ATTACH_PID" 2>/dev/null || :
            wait "$ATTACH_PID" 2>/dev/null || :
            ATTACH_PID=
        fi
        bt_power_cycle
        if ! bt_attach; then
            echo "[bt] no hci0 after retry; check rfkill/ttyS4" >>"$LOG"
            return 1
        fi
    fi
    hciconfig hci0 up >/dev/null 2>&1 || :
    if ! pidof bluetoothd >/dev/null 2>&1 && [ -x /usr/libexec/bluetooth/bluetoothd ]; then
        echo "[bt] starting bluetoothd" >>"$LOG"
        start-stop-daemon --start --quiet --background \
            --exec /usr/libexec/bluetooth/bluetoothd -- -C -n -d -E >>"$LOG" 2>&1 || :
        n=0
        while ! pidof bluetoothd >/dev/null 2>&1 && [ "$n" -lt 5 ]; do
            sleep 1
            n=$((n + 1))
        done
    fi
    # BlueZ starts with the adapter powered off in some builds; a short
    # power-on makes the first drum/PicoLoop scan work without an extra tap.
    if pidof bluetoothd >/dev/null 2>&1 && command -v bluetoothctl >/dev/null 2>&1; then
        bluetoothctl --timeout 3 power on >/dev/null 2>&1 || :
    fi
    echo "[bt] hci0 ready" >>"$LOG"
    return 0
}

ensure_adb

qmlscene "$RT/main.qml" >>"$LOG" 2>&1 &
QPID=$!
# UI_UP is set only after DRM master is confirmed below; a refused/never-
# started instance must not arm the handover guard or touch the live radio.

# Network comes up in the background so the UI never waits for it.  The QML
# side retries the start action with a reason ("wlan0 未就绪" / "等待分配
# 地址") while this bootstrap runs.  Daemons are intentionally left running
# when the launcher exits: the native UI reuses them.
ensure_net >>"$LOG" 2>&1 &
# BT comes up in parallel; drum/PicoLoop retry their scan while it attaches.
ensure_bt >>"$LOG" 2>&1 &
BT_BOOT_PID=$!

# Keep adb, WiFi and the BT stack alive for the whole launcher session (e.g. if
# a USB reconfig or a stray kill takes adbd/bluetoothd/wlan0 down).  Cheap: one
# round per E1_KEEP_GAP (default 30 s).
#
# Two changes over the old loop, both from the P1-3 review:
#   - The condition used to be `while kill -0 "$QPID"`, so every form of UI
#     death -- including a crash, which is exactly when nobody is watching --
#     ended all upkeep.  And ensure_net ran once, 6 lines above, never again:
#     an address lost later in a session was only repaired by the next launcher
#     start.  The loop now keeps a bounded tail of E1_KEEP_TAIL rounds (default
#     2, so ~60 s) after the UI is gone and re-asserts the network every round,
#     so a crash cannot strand a session that was otherwise working.  The tail
#     is what the handover has to survive; the loop still exits by itself, so it
#     can never outlive the native app.
#   - BT upkeep stays gated on the UI.  When hci0 is missing, ensure_bt does a
#     real rfkill cycle and re-attaches /dev/ttyS4; running that while the
#     native app is re-initialising the same chip would fight it for the UART.
#     After the UI is gone the Bluetooth repair belongs to bt_handover_guard
#     alone, so the tail rounds deliberately skip ensure_bt.
# Wrapped in a function (and called backgrounded) so launcher/tests can run the
# real loop under stubs instead of copying it.
watchdog_loop() {
    tail=${E1_KEEP_TAIL:-2}
    case "$tail" in ''|*[!0-9]*) tail=2 ;; esac
    gap=${E1_KEEP_GAP:-30}
    case "$gap" in ''|*[!0-9]*) gap=30 ;; esac
    gone=0
    net_pid=
    while : ; do
        sleep "$gap"
        if kill -0 "$QPID" 2>/dev/null; then
            gone=0
            ensure_bt
        else
            gone=$((gone + 1))
            [ "$gone" -gt "$tail" ] && break
        fi
        ensure_adb
        if ! net_ready; then
            # ensure_net itself waits up to 60 s; keep it off the round path and
            # let only one instance be in flight, so two dhcpcd clients never
            # race for the same lease.
            if [ -z "$net_pid" ] || ! kill -0 "$net_pid" 2>/dev/null; then
                echo "[run] wlan0 has no address, re-running ensure_net" >>"$LOG"
                ensure_net >>"$LOG" 2>&1 &
                net_pid=$!
            fi
        fi
        trim_logs
    done
}
watchdog_loop >/dev/null 2>&1 &
KEEP_PID=$!

# Opening card0 proves nothing: both UIs can hold an fd, only one is master.
# The table on this kernel is: command pid dev master authenticated uid magic.
# Fail closed when debugfs is unavailable instead of claiming takeover.
drm_master() {
    [ -r "$2" ] || return 1
    awk -v p="$1" '$2 == p && $4 == "y" { found=1 } END { exit !found }' "$2"
}
i=0
while [ "$i" -lt 15 ]; do
    kill -0 "$QPID" 2>/dev/null || break
    drm_master "$QPID" /sys/kernel/debug/dri/0/clients && break
    sleep 1
    i=$((i + 1))
done
if kill -0 "$QPID" 2>/dev/null; then
    if drm_master "$QPID" /sys/kernel/debug/dri/0/clients; then
        echo "[run] DRM master confirmed pid=$QPID" >>"$LOG"
        UI_UP=1
    else
        echo "[run] no DRM master after ${i}s, stopping launcher" >>"$LOG"
        kill -TERM "$QPID" 2>/dev/null
        sleep 1
        kill -0 "$QPID" 2>/dev/null && kill -KILL "$QPID" 2>/dev/null
    fi
fi

wait "$QPID"
rc=$?
echo "[run] qmlscene pid=$QPID exit=$rc" >>"$LOG"
QPID=
exit $rc
