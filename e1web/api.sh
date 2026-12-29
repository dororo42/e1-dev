#!/bin/sh
set -eu
# inetd's environment comes from whichever boot path started it; keep the
# standard sbin/bin dirs explicit so ip(8)/ifconfig(1) always resolve.
PATH=/usr/sbin:/sbin:/usr/bin:/bin:${PATH:-}
export PATH

BASE=${1:-/mnt/sdcard/e1-linux/e1web}
TOKEN=$(cat "$BASE/token" 2>/dev/null || :)
# Read the retired drum value only to redirect old bookmarks, never for auth.
DTOKEN=$(cat "$BASE/token.drum" 2>/dev/null || :)
DRUM_CMD_FIFO=${E1_DRUM_CMD_FIFO:-/tmp/e1-drum.cmd}
DRUM_STATE_FILE=${E1_DRUM_STATE_FILE:-/tmp/e1-drum-state.json}
TONE_FILE=${E1_TONE_FILE:-/tmp/e1-tone.conf}
MAP_FILE=${E1_MAP_FILE:-/tmp/e1-map.conf}
STATE_FILE=${E1_STATE_FILE:-/tmp/e1-state.json}
CMD_FIFO=${E1_CMD_FIFO:-/tmp/e1-cmd.fifo}
PRESET_DIR=${E1_PRESET_DIR:-$BASE/presets}
# User pad-layout presets: one .conf file per preset on the SD card so they
# survive drumd/launcher restarts; active.conf points at the last loaded one.
LAYOUT_DIR=${E1_LAYOUT_DIR:-$BASE/layout-presets}
LAYOUT_ACTIVE=${E1_LAYOUT_ACTIVE:-$LAYOUT_DIR/active.conf}
BT_MAC=${E1_BT_MAC:-57:05:F9:DA:62:17}
BT_DEVICE_FILE=${E1_BT_DEVICE_FILE:-$BASE/bt-device.conf}
BT_SCAN_PID=${E1_BT_SCAN_PID:-$BASE/bt-scan.pid}
BT_SCAN_LOG=${E1_BT_SCAN_LOG:-$BASE/bt-scan.log}
# Marker written for exactly the lifetime of a scan.  A stale pid file alone
# is not enough: pids get reused by the bridge's own bluetoothctl, which used
# to make "scanning" stick forever and turn SCAN into a no-op.
BT_SCAN_ACTIVE=${E1_BT_SCAN_ACTIVE:-$BASE/bt-scan.active}
BT_SCAN_SECONDS=${E1_BT_SCAN_SECONDS:-10}
# Last LAN-side (non-loopback) request, shared with e1rs.  The launcher reads
# it through /api/ftp and /api/shuffle to keep the idle timer honest while a
# phone page is in use.  ACT_DIR holds the per-source stamps of the other
# listeners (padwolf 18091, vmpc 18097); see activity_now below.
ACTIVITY_FILE=${E1_ACTIVITY_FILE:-/tmp/e1-activity}
ACT_DIR=${E1_ACTIVITY_DIR:-/tmp}
NET_EVENTS=${E1_NET_EVENTS:-/mnt/sdcard/e1-linux/drum/net-events.log}
cr=$(printf '\r')

# ---- bounded logs ----------------------------------------------------------
# api.sh is a per-request CGI, so it cannot own a background trimmer: every
# append site caps its own file right after writing.  Same budget and the same
# truncate-in-place rule as launcher/run.sh, vmpcctl.sh and shufflectl.sh --
# renaming would leave a daemon that opened the file with O_APPEND writing to an
# orphan copy that nothing ever trims.
#
# Files created with `>` / `2>` are self-capping because every invocation
# truncates them, so they are not trimmed here: $BT_SCAN_LOG (bt_scan_start) and
# $BASE/launch.err (the start-drum/control calls).  State files are out of scope
# by rule: /tmp/e1-drum-state.json keeps the launcher idle timer honest through
# its mtime and must never be rewritten by a log job.
LOG_MAX=${E1_LOG_MAX:-262144}
LOG_KEEP=${E1_LOG_KEEP:-65536}
case "$LOG_MAX" in ''|*[!0-9]*) LOG_MAX=262144 ;; esac
case "$LOG_KEEP" in ''|*[!0-9]*) LOG_KEEP=65536 ;; esac
[ "$LOG_KEEP" -lt "$LOG_MAX" ] 2>/dev/null || LOG_KEEP=$((LOG_MAX / 4))

cap_log() { # cap_log FILE -- keep the newest LOG_KEEP bytes once past LOG_MAX
    [ -f "${1:-}" ] || return 0
    cz=$(wc -c <"$1" 2>/dev/null || echo 0)
    case "$cz" in ''|*[!0-9]*) return 0 ;; esac
    [ "$cz" -gt "$LOG_MAX" ] || return 0
    ct="/tmp/.e1cap.$$"
    if tail -c "$LOG_KEEP" "$1" >"$ct" 2>/dev/null; then
        cat "$ct" >"$1" 2>/dev/null || :
    fi
    rm -f "$ct" 2>/dev/null || :
}

default_map() {
    printf 'pad_base=52 pad_mode=0 track=0 cc_first=30\nknobcc1=30 knobcc2=31 knobcc3=32 knobcc4=33 knobcc5=34 knobcc6=35 knobcc7=36 knobcc8=37\nknob1=bpm knob2=cutoff knob3=resonance knob4=attack knob5=decay knob6=sustain knob7=fx_depth knob8=fx_speed\nbtn_cc_play=27 btn_cc_stop=28 btn_cc_mode=-1 btn_cc_track=-1 btn_cc_clear=-1\nbtn_play=-1 btn_stop=-1 btn_mode=-1 btn_track=-1 btn_clear=-1\npadtone1=-1 padtone2=-1 padtone3=-1 padtone4=-1 padtone5=-1 padtone6=-1 padtone7=-1 padtone8=-1\npadtone9=-1 padtone10=-1 padtone11=-1 padtone12=-1 padtone13=-1 padtone14=-1 padtone15=-1 padtone16=-1\n'
}

# Must match the engine defaults in patch_e1_midi.py (8-bit lead).
default_tone() {
    printf 'osc1=0 osc2=0 osc2_scale=12 attack=4 decay=30 sustain=110 release=24 cutoff=110 resonance=50 env_depth=96 lfo=0 trig_time=0 duration=96 vol=127 fx_depth=0 fx_speed=0\n'
}

safe_name() {
    case "$1" in
        ''|*[!A-Za-z0-9_-]*) return 1 ;;
        *) return 0 ;;
    esac
}

reply() {
    code=$1
    type=$2
    body=$3
    st=${4:-}
    if [ -z "$st" ]; then
        case "$code" in
            2*|3*) st=ok ;;
            400|401|403|404|405|413|416|422) st=denied ;;
            409|423|429|503) st=busy ;;
            504) st=timeout ;;
            *) st=error ;;
        esac
    fi
    size=$(printf '%s' "$body" | wc -c)
    printf 'HTTP/1.1 %s\r\nContent-Type: %s\r\nContent-Length: %s\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nX-E1-Status: %s\r\nX-E1-Contract: 1\r\nConnection: close\r\n\r\n%s' \
        "$code" "$type" "$size" "$st" "$body"
}

json_escape() {
    # Raw control bytes (newline/CR/tab in a BT name or an SD filename) would
    # produce invalid JSON; tr sees them across lines, sed alone would not.
    printf '%s' "$1" | tr '\000-\037' ' ' | sed 's/\\/\\\\/g; s/"/\\"/g'
}

# ---- LAN activity for the launcher's idle timer --------------------------
# inetd hands us the accepted socket on stdin.  Resolve its inode through
# /proc/self/fd/0 and look the peer address up in /proc/net/tcp{,6}; no
# header is trusted.  Loopback requests are the launcher's own status poll
# and must not keep the UI alive, everything else (phone/tablet) is use.
# drumd (BLE MIDI) and e1rs (ShuffleDrummer) write the same file.
note_activity() {
    na_link=$(readlink /proc/self/fd/0 2>/dev/null || :)
    case "$na_link" in
        socket:\[*\]) na_ino=${na_link#socket:[}; na_ino=${na_ino%]} ;;
        *)
            if [ -f /tmp/e1-act-debug ]; then
                printf '%s notsock link=%s\n' "$(date +%s)" "$na_link" >>/tmp/e1-act.log 2>/dev/null
                cap_log /tmp/e1-act.log
            fi
            return 0 ;;
    esac
    case "$na_ino" in ''|*[!0-9]*) return 0 ;; esac
    # The inode column is decimal; only local_address is hex.
    na_rem=$(awk -v ino="$na_ino" '
        $10 == ino { split($3, a, ":"); print a[1]; exit }
    ' /proc/net/tcp /proc/net/tcp6 2>/dev/null)
    # Opt-in diagnosis (touch /tmp/e1-act-debug); never on by default.
    if [ -f /tmp/e1-act-debug ]; then
        printf '%s link=%s ino=%s rem=%s\n' \
            "$(date +%s)" "$na_link" "$na_ino" "$na_rem" \
            >>/tmp/e1-act.log 2>/dev/null || :
        # A debug flag left enabled during a soak must not eat /tmp.
        cap_log /tmp/e1-act.log
    fi
    case "$na_rem" in
        ''|0100007F|00000000000000000000000001000000|00000000000000000000000000000000)
            return 0 ;;
    esac
    na_now=$(date +%s 2>/dev/null || :)
    case "$na_now" in ''|*[!0-9]*) return 0 ;; esac
    printf '%s\n' "$na_now" >"$ACTIVITY_FILE.$$" 2>/dev/null || return 0
    mv -f "$ACTIVITY_FILE.$$" "$ACTIVITY_FILE" 2>/dev/null \
        || rm -f "$ACTIVITY_FILE.$$" 2>/dev/null || :
}

# What counts as "the project is in use" for the launcher idle timer.  The
# newest stamp wins; every source is a *user operation*, never a poll:
#   $ACTIVITY_FILE            LAN (non-loopback) request served by api.sh.
#                             Historic rule, unchanged: a phone on the drum
#                             page / PicoLoop stage keeps the launcher alive.
#   $ACT_DIR/e1-act-padwolf   padwolfweb.sh (18091) - written on a POST action
#                             (hit / activate / params / export) and on opening
#                             or reloading the page.  Its 2 s status poll and
#                             static asset requests deliberately do NOT write,
#                             otherwise a forgotten browser tab would stop the
#                             idle timer for ever.
#   $ACT_DIR/e1-act-vmpc      vmpcweb.sh (18097) - same rule for /control POSTs
#                             and the page open; /status and /detail are not.
#   mtime of $DRUM_STATE_FILE  drumd rewrites it only when the engine state
#                             changes (pad hit, kit, volume), including hits
#                             that arrive over BLE MIDI and never touch HTTP.
#                             There is no periodic rewrite, so the mtime is an
#                             operation stamp rather than a heartbeat.
activity_now() {
    an=0
    aa_af=$ACTIVITY_FILE
    aa_pad="$ACT_DIR/e1-act-padwolf"
    aa_vmpc="$ACT_DIR/e1-act-vmpc"
    aa_ap="$ACT_DIR/e1-act-ap"
    for aa_f in "$aa_af" "$aa_pad" "$aa_vmpc" "$aa_ap"; do
        aa_v=$(cat "$aa_f" 2>/dev/null || :)
        case "$aa_v" in ''|*[!0-9]*) continue ;; esac
        [ "$aa_v" -gt "$an" ] 2>/dev/null && an=$aa_v
    done
    if [ -f "$DRUM_STATE_FILE" ]; then
        # busybox date has no %Y in stat(1) here, so ask date about the file.
        aa_d=$(date -r "$DRUM_STATE_FILE" +%s 2>/dev/null || :)
        case "$aa_d" in ''|*[!0-9]*) aa_d=0 ;; esac
        aa_n=$(date +%s 2>/dev/null || :)
        case "$aa_n" in ''|*[!0-9]*) aa_n=0 ;; esac
        # Never let a skewed/restored mtime freeze the timer in the future.
        if [ "$aa_d" -gt "$an" ] 2>/dev/null \
           && { [ "$aa_n" -eq 0 ] || [ "$aa_d" -le "$aa_n" ]; } 2>/dev/null; then
            an=$aa_d
        fi
    fi
    printf '%s' "$an"
}

# ---- WiFi / Bluetooth indicator for the launcher -------------------------
# GET returns a small read-only state snapshot; POST action=wifi_on|bt_on
# brings the stack up with the same commands the launcher/FTP path already
# uses.  The launcher polls this every 3 s on loopback, so keep it cheap:
# no scans and nothing written to wpa/BlueZ config.
radio_wifi_action() {
    (
        ip link set wlan0 up 2>/dev/null || :
        wpac=/data/cfg/wpa_supplicant.conf
        [ -f "$wpac" ] || exit 0
        if ! pidof wpa_supplicant >/dev/null 2>&1; then
            wpa_supplicant -B -i wlan0 -c "$wpac" 2>/dev/null || :
        fi
        if ! pidof dhcpcd >/dev/null 2>&1; then
            dhcpcd wlan0 -AL -t 0 2>/dev/null || :
        fi
    ) </dev/null >/dev/null 2>&1 &
}

radio_bt_action() {
    [ -x "$BASE/bt-up.sh" ] || return 0
    ( sh "$BASE/bt-up.sh" ) </dev/null >/dev/null 2>&1 &
}

# Test-only override, e.g. printf 'wifi=off\nbt=error\n' >/tmp/e1-radio-mock
# so the icon states can be photographed without cutting the management
# link.  The file is root-owned and never read for the POST path.
radio_mock() {
    [ -f /tmp/e1-radio-mock ] || return 0
    rm_=$(sed -n "s/^$1=//p" /tmp/e1-radio-mock 2>/dev/null | head -1 | tr -d '\r')
    case "$rm_" in
        connected|ready|starting|off|absent|error) printf '%s' "$rm_" ;;
    esac
}

radio_json() {
    rw=off
    rw_ip=
    rw_ssid=
    if [ -d /sys/class/net/wlan0 ]; then
        rw_ip=$(ip4_of wlan0)
        case "$rw_ip" in
            ''|127.*|169.254.*) rw_ip= ;;
            *) rw=connected ;;
        esac
        if [ "$rw" != connected ]; then
            case "$(cat /sys/class/net/wlan0/operstate 2>/dev/null || :)" in
                down) rw=off ;;
                *)    rw=ready ;;
            esac
        fi
        rw_ssid=$(iw dev wlan0 link 2>/dev/null \
                  | sed -n 's/^[[:space:]]*SSID: //p' | head -1 || :)
        if [ -z "$rw_ssid" ]; then
            rw_ssid=$(iwconfig wlan0 2>/dev/null \
                      | sed -n 's/.*ESSID:"\([^"]*\)".*/\1/p' | head -1 || :)
        fi
    else
        rw=absent
    fi

    rb=off
    rb_hci=0
    rb_daemon=0
    rb_mac=$(bt_current_mac)
    rb_conn=no
    rb_name=
    if [ -e /sys/class/bluetooth/hci0 ]; then
        rb_hci=1
    fi
    if pidof bluetoothd >/dev/null 2>&1; then
        rb_daemon=1
    fi
    if [ "$rb_hci" = 1 ]; then
        if [ "$rb_daemon" = 1 ] && \
           hciconfig hci0 2>/dev/null | grep -q 'UP RUNNING'; then
            rb=ready
            rbi=$(bt_get "$rb_mac")
            rb_conn=$(printf '%s\n' "$rbi" \
                | sed -n 's/^[[:space:]]*Connected:[[:space:]]*//p' | head -1)
            [ -n "$rb_conn" ] || rb_conn=no
            if [ "$rb_conn" = yes ]; then
                rb=connected
            fi
            rb_name=$(printf '%s\n' "$rbi" \
                | sed -n 's/^[[:space:]]*Name:[[:space:]]*//p' | head -1)
        else
            rb=starting
        fi
    fi

    rw_mock=$(radio_mock wifi)
    if [ -n "$rw_mock" ]; then rw=$rw_mock; fi
    rb_mock=$(radio_mock bt)
    if [ -n "$rb_mock" ]; then rb=$rb_mock; fi

    # uptime is a monotonic-ish clock the launcher can cross-check against
    # Date.now() so an RTC/NTP step cannot trigger a false idle timeout.
    ru=$(awk '{print int($1)}' /proc/uptime 2>/dev/null || :)
    case "$ru" in ''|*[!0-9]*) ru=0 ;; esac
    reply '200' 'application/json; charset=utf-8' \
        "$(printf '{"ok":true,"wifi":{"state":"%s","iface":"wlan0","ip":"%s","ssid":"%s"},"bt":{"state":"%s","hci":%s,"daemon":%s,"mac":"%s","connected":"%s","name":"%s"},"activity":%s,"uptime":%s}' \
            "$rw" "$(json_escape "$rw_ip")" "$(json_escape "$rw_ssid")" \
            "$rb" "$rb_hci" "$rb_daemon" "$rb_mac" "$(json_escape "$rb_conn")" \
            "$(json_escape "$rb_name")" "$(activity_now)" "$ru")"
}

is_mac() {
    case "$1" in
        [0-9A-Fa-f][0-9A-Fa-f]:[0-9A-Fa-f][0-9A-Fa-f]:[0-9A-Fa-f][0-9A-Fa-f]:[0-9A-Fa-f][0-9A-Fa-f]:[0-9A-Fa-f][0-9A-Fa-f]:[0-9A-Fa-f][0-9A-Fa-f]) return 0 ;;
    esac
    return 1
}

# ---- pad-layout presets ----------------------------------------------------
# File layout ($LAYOUT_DIR/<id>.conf, one key per line):
#   name=<urlencoded name>  layout=0,1,...,15  m0..m15=<urlencoded MIDI spec>
#   kit=<kit>  ts=<epoch>
# Names/MIDI specs are stored urlencoded exactly as the page sends them; the
# page decodes for display, so the shell never has to guess an encoding.
layout_id_ok() {
    case "$1" in p[0-9]*) lid_v=${1#p} ;; *) return 1 ;; esac
    case "$lid_v" in ''|*[!0-9]*) return 1 ;; esac
    return 0
}

layout_valid() {
    case "$1" in ''|*[!0-9,]*) return 1 ;; esac
    [ ${#1} -le 59 ] || return 1
    lv_seen=" "; lv_n=0; lv_rest=$1
    while [ -n "$lv_rest" ]; do
        lv_cur=${lv_rest%%,*}
        case "$lv_rest" in *,*) lv_rest=${lv_rest#*,} ;; *) lv_rest= ;; esac
        case "$lv_cur" in ''|*[!0-9]*) return 1 ;; esac
        [ "$lv_cur" -le 15 ] || return 1
        case "$lv_seen" in *" $lv_cur "*) return 1 ;; esac
        lv_seen="$lv_seen$lv_cur "
        lv_n=$((lv_n + 1))
    done
    [ "$lv_n" = 16 ]
}

# Only accept text the page produced with encodeURIComponent (percent triplets
# plus unreserved ASCII).  This keeps names out of the line-oriented file
# format's control characters.
layout_enc_ok() {
    case "$1" in ''|*[!A-Za-z0-9%._~+-]*) return 1 ;; esac
    [ ${#1} -le 240 ] || return 1
    lq_s=$1
    while [ -n "$lq_s" ]; do
        case "$lq_s" in
            %*)
                lq_h=${lq_s#%}
                case "$lq_h" in
                    [0-9A-Fa-f][0-9A-Fa-f]*) lq_s=${lq_h#??} ;;
                    *) return 1 ;;
                esac
                ;;
            *) lq_s=${lq_s#?} ;;
        esac
    done
    return 0
}

layout_field() {
    sed -n "s/^$2=//p" "$1" 2>/dev/null | head -1 | tr -d '\r'
}

# The page joins its 16 per-pad MIDI specs (each encodeURIComponent'd) with
# '|'.  An empty part is a pad without a manual mapping, which is legal.
layout_map_ok() {
    case "$1" in *[!A-Za-z0-9%._~+|]*) return 1 ;; esac
    [ ${#1} -le 4000 ] || return 1
    lm_bars=$(printf '%s' "$1" | tr -cd '|' | wc -c)
    [ "$lm_bars" -eq 15 ] || return 1
    printf '%s' "$1" | tr '|' '\n' | while IFS= read -r lm_p || [ -n "$lm_p" ]; do
        [ -z "$lm_p" ] || layout_enc_ok "$lm_p" || exit 1
    done
}

# Write one preset file.  Arguments: file, id, name(enc), layout csv,
# kit(enc), ts, map(enc parts joined by '|').  tmp+mv keeps a crash from
# leaving half a preset behind.
layout_write_conf() {
    lw_f=$1; lw_tmp=$1.$$
    {
        printf 'id=%s\nname=%s\nlayout=%s\nkit=%s\nts=%s\n' "$2" "$3" "$4" "$5" "$6"
        lw_i=0
        printf '%s\n' "$7" | tr '|' '\n' | while IFS= read -r lw_v; do
            [ "$lw_i" -lt 16 ] || break
            printf 'm%s=%s\n' "$lw_i" "$lw_v"
            lw_i=$((lw_i + 1))
        done
    } > "$lw_tmp" 2>/dev/null && mv "$lw_tmp" "$lw_f"
}

layout_preset_json() {
    lp_f=$1
    lp_id=$(layout_field "$lp_f" id)
    case "$lp_id" in p[0-9]*) ;; *) lp_id=$(basename "$lp_f" .conf) ;; esac
    lp_name=$(layout_field "$lp_f" name)
    lp_layout=$(layout_field "$lp_f" layout)
    lp_kit=$(layout_field "$lp_f" kit)
    lp_ts=$(layout_field "$lp_f" ts)
    case "$lp_ts" in ''|*[!0-9]*) lp_ts=0 ;; esac
    lp_arr=$(printf '%s\n' "$lp_layout" | tr ',' '\n' \
             | while read -r lp_v; do printf '"%s",' "$lp_v"; done)
    lp_arr=${lp_arr%,}
    lp_map=
    lp_i=0
    while [ "$lp_i" -lt 16 ]; do
        lp_v=$(layout_field "$lp_f" "m$lp_i")
        lp_map="$lp_map$(printf '"%s",' "$(json_escape "$lp_v")")"
        lp_i=$((lp_i + 1))
    done
    lp_map=${lp_map%,}
    printf '{"id":"%s","name":"%s","layout":[%s],"map":[%s],"kit":"%s","ts":%s}' \
        "$lp_id" "$(json_escape "$lp_name")" "$lp_arr" "$lp_map" \
        "$(json_escape "$lp_kit")" "$lp_ts"
}

# Selected device is persisted by /api/bt connect, so the BLE MIDI bridge and
# the status page agree on the target after a reboot. Fall back to the old
# SMC-PAD default when nothing was chosen yet.
bt_current_mac() {
    bm=
    if [ -f "$BT_DEVICE_FILE" ]; then
        bm=$(sed -n 's/^mac=//p' "$BT_DEVICE_FILE" 2>/dev/null | head -1 | tr -d '\r')
    fi
    is_mac "$bm" || bm=$BT_MAC
    printf '%s' "$bm"
}

bt_save_device() {
    bs_mac=$1
    bt_tmp="$BT_DEVICE_FILE.$$"
    printf 'mac=%s\n' "$bs_mac" >"$bt_tmp"
    mv "$bt_tmp" "$BT_DEVICE_FILE"
}

bt_get() {
    bg_mac=$1
    [ -n "$bg_mac" ] || bg_mac=$(bt_current_mac)
    bluetoothctl --timeout 3 info "$bg_mac" 2>/dev/null | tr -d '\r'
}

# Serialize writes and await a bounded BlueZ action, then check real state.
# Non-interactive --timeout keeps the asynchronous method alive until done.
bt_lock() {
    if ! mkdir "$BASE/.bt-operation.lock" 2>/dev/null; then
        blp=$(cat "$BASE/.bt-operation.lock/pid" 2>/dev/null || :)
        case "$blp" in ''|*[!0-9]*) return 1 ;; esac
        kill -0 "$blp" 2>/dev/null && return 1
        rm -f "$BASE/.bt-operation.lock/pid"
        rmdir "$BASE/.bt-operation.lock" 2>/dev/null || return 1
        mkdir "$BASE/.bt-operation.lock" 2>/dev/null || return 1
    fi
    printf '%s\n' "$$" > "$BASE/.bt-operation.lock/pid"
}
bt_unlock() {
    rm -f "$BASE/.bt-operation.lock/pid"
    rmdir "$BASE/.bt-operation.lock" 2>/dev/null || :
}
bt_services_resolved() {
    # This BlueZ build's `bluetoothctl info` prints Connected/Paired/Trusted
    # but no ServicesResolved line, so grepping the text for it can never
    # succeed: every connect ended in 503 bt_action_failed even with the link
    # up.  Ask D-Bus for the real property instead.  Without gdbus, fall back
    # to the Connected-only check the working baseline used.
    command -v gdbus >/dev/null 2>&1 || return 0
    bsr_dev=$(printf '%s' "$1" | tr 'a-f' 'A-F' | tr ':' '_')
    bsr_hci=$(ls /sys/class/bluetooth 2>/dev/null | head -1)
    [ -n "$bsr_hci" ] || bsr_hci=hci0
    bsr_v=$(gdbus call --system --dest org.bluez \
        --object-path "/org/bluez/$bsr_hci/dev_$bsr_dev" \
        --method org.freedesktop.DBus.Properties.Get --timeout 3 \
        org.bluez.Device1 ServicesResolved 2>/dev/null) || return 1
    [ "$bsr_v" = '(<true>,)' ]
}

bt_midi_notifying() {
    # True only when a bridge published the characteristic for THIS mac and
    # D-Bus reports notifications on.  "Connected: yes" alone never meant the
    # pad could play: the bridge must also have reached `notify on`.
    command -v gdbus >/dev/null 2>&1 || return 1
    bmn_dev=$(printf '%s' "$1" | tr 'a-f' 'A-F' | tr ':' '_')
    bmn_char=
    for bmn_f in /tmp/e1-drum-bridge/ble-midi-char /tmp/e1-bridge/ble-midi-char; do
        [ -f "$bmn_f" ] || continue
        bmn_cand=$(head -1 "$bmn_f" 2>/dev/null | tr -d '\r')
        case "$bmn_cand" in
            */dev_"$bmn_dev"/*) bmn_char=$bmn_cand; break ;;
        esac
    done
    [ -n "$bmn_char" ] || return 1
    bmn_v=$(gdbus call --system --dest org.bluez --object-path "$bmn_char" \
        --method org.freedesktop.DBus.Properties.Get --timeout 3 \
        org.bluez.GattCharacteristic1 Notifying 2>/dev/null) || return 1
    [ "$bmn_v" = '(<true>,)' ]
}

bt_ctl() {
    bc_action=$1; bc_mac=$2
    bc_deadline=$(( $(date +%s) + 20 ))
    if [ "$bc_action" = connect ]; then
        bluetoothctl --timeout 3 trust "$bc_mac" >>"$BASE/bt.log" 2>&1 || :
    fi
    bluetoothctl --timeout 15 "$bc_action" "$bc_mac" >>"$BASE/bt.log" 2>&1 || :
    cap_log "$BASE/bt.log"
    bc_n=0
    while [ "$bc_n" -lt 4 ] && [ "$(date +%s)" -le "$bc_deadline" ]; do
        bc_info=$(bt_get "$bc_mac")
        case "$bc_action" in
            connect) printf '%s\n' "$bc_info" | grep -q 'Connected: yes' &&
                     bt_services_resolved "$bc_mac" && return 0 ;;
            disconnect) printf '%s\n' "$bc_info" | grep -q 'Connected: no' && return 0 ;;
            trust) printf '%s\n' "$bc_info" | grep -q 'Trusted: yes' && return 0 ;;
            untrust) printf '%s\n' "$bc_info" | grep -q 'Trusted: no' && return 0 ;;
        esac
        sleep 0.5; bc_n=$((bc_n+1))
    done
    return 1
}

bt_scanning() {
    # A scan is "running" only while all three hold: the marker exists, its
    # pid is alive, and that pid is a bluetoothctl actually doing "scan on".
    # The last check defeats pid reuse (e.g. the bridge's connect session).
    [ -f "$BT_SCAN_ACTIVE" ] || return 1
    [ -f "$BT_SCAN_PID" ] || return 1
    sp=$(cat "$BT_SCAN_PID" 2>/dev/null || :)
    [ -n "$sp" ] || return 1
    kill -0 "$sp" 2>/dev/null || return 1
    sc=$(tr '\0' ' ' < "/proc/$sp/cmdline" 2>/dev/null || :)
    case "$sc" in *bluetoothctl*) ;; *) return 1 ;; esac
    case "$sc" in *"scan on"*) return 0 ;; esac
    return 1
}

bt_scan_start() {
    ss_secs=$1
    bt_scanning && return 0
    # Stale marker/pid from a crashed or killed scan.
    rm -f "$BT_SCAN_ACTIVE"
    bluetoothctl --timeout "$ss_secs" scan on >"$BT_SCAN_LOG" 2>&1 </dev/null &
    ss_pid=$!
    printf '%s\n' "$ss_pid" >"$BT_SCAN_PID"
    : > "$BT_SCAN_ACTIVE"
    # Clear the marker as soon as the scan exits, but only if the pid file
    # still belongs to this scan (never delete a newer scan's marker).
    (
        while kill -0 "$ss_pid" 2>/dev/null; do sleep 1; done
        if [ "$(cat "$BT_SCAN_PID" 2>/dev/null || :)" = "$ss_pid" ]; then
            rm -f "$BT_SCAN_ACTIVE" "$BT_SCAN_PID"
        fi
    ) </dev/null >/dev/null 2>&1 &
    # Hard stop for a scan that ignores --timeout.
    ( sleep $((ss_secs + 10))
      if [ "$(cat "$BT_SCAN_PID" 2>/dev/null || :)" = "$ss_pid" ] && bt_scanning; then
          kill -TERM "$ss_pid" 2>/dev/null || :
      fi
    ) </dev/null >/dev/null 2>&1 &
}

# One bluetoothctl session for "devices" + "info <mac>" per device: startup is
# ~200ms per invocation on the E1, a per-device loop costs 5s+ for ~20 devices.
bt_devices_dump() {
    {
        printf 'devices\n'
        bluetoothctl devices 2>/dev/null | awk '$1 == "Device" && length($2) == 17 { print "info " $2 }'
        printf 'quit\n'
    } | bluetoothctl 2>/dev/null | tr -d '\r'
}

bt_devices_json() {
    bj_cur=$(bt_current_mac)
    if bt_scanning; then bj_scanning=true; else bj_scanning=false; fi
    bj_rows=$(bt_devices_dump | awk '
        /^Device [0-9A-Fa-f]+:/ {
            if (!($2 in seen)) { seen[$2] = 1; order[++n] = $2 }
            cur = $2
            if (NF >= 3 && $3 !~ /^\((public|random)\)$/ && names[$2] == "")
                names[$2] = substr($0, index($0, $3))
            next
        }
        /^[ \t]*Name:/ { if (cur != "" && names[cur] == "") { s = $0; sub(/^[ \t]*Name:[ \t]*/, "", s); names[cur] = s } next }
        /^[ \t]*Paired:/ { if (cur != "") paired[cur] = $2; next }
        /^[ \t]*Trusted:/ { if (cur != "") trusted[cur] = $2; next }
        /^[ \t]*Connected:/ { if (cur != "") connected[cur] = $2; next }
        END {
            for (i = 1; i <= n; i++) {
                m = order[i]
                printf "%s|%s|%s|%s|%s\n", m, names[m], paired[m], trusted[m], connected[m]
            }
        }')
    bj_body='{"scanning":'
    bj_body="$bj_body$bj_scanning"
    bj_body="$bj_body,\"selected\":\"$bj_cur\",\"devices\":["
    bj_first=1
    # Feed the loop from a file instead of `done <<BTLIST` carrying $bj_rows.  The
    # here-doc body is one variable expansion and the shell never re-scans an
    # expanded value, so a pad named "x`reboot`" is NOT command substitution here
    # (tests/test_e1web.py pins that round-trip).  What the unquoted form does leave
    # is peer-chosen data sitting in a shell-parsed position, where the next edit can
    # turn it into code; a file makes that impossible by construction and gives an
    # explicit failure path instead of a silently short list.  json_escape keeps doing
    # the JSON escaping, which is the part that actually needs it.
    bj_list="/tmp/.e1btlist.$$"
    if ! printf '%s\n' "$bj_rows" >"$bj_list" 2>/dev/null; then
        rm -f "$bj_list" 2>/dev/null || :
        printf '{"scanning":%s,"selected":"%s","devices":[]}' "$bj_scanning" "$bj_cur"
        return 0
    fi
    while IFS='|' read -r bj_mac bj_name bj_paired bj_trusted bj_connected; do
        is_mac "$bj_mac" || continue
        [ -n "$bj_paired" ] || bj_paired=no
        [ -n "$bj_trusted" ] || bj_trusted=no
        [ -n "$bj_connected" ] || bj_connected=no
        [ "$bj_first" -eq 1 ] || bj_body="$bj_body,"
        bj_sel=false
        [ "$bj_mac" = "$bj_cur" ] && bj_sel=true
        bj_body="$bj_body$(printf '{"mac":"%s","name":"%s","paired":"%s","trusted":"%s","connected":"%s","selected":%s}' \
            "$bj_mac" "$(json_escape "$bj_name")" "$bj_paired" "$bj_trusted" "$bj_connected" "$bj_sel")"
        bj_first=0
    done <"$bj_list"
    rm -f "$bj_list" 2>/dev/null || :
    bj_body="$bj_body]}"
    printf '%s' "$bj_body"
}

bt_status_json() {
    bt_mac_now=$(bt_current_mac)
    bt_info=$(bt_get "$bt_mac_now")
    bt_connected=$(printf '%s\n' "$bt_info" | sed -n 's/^[[:space:]]*Connected:[[:space:]]*//p' | head -1 || :)
    bt_paired=$(printf '%s\n' "$bt_info" | sed -n 's/^[[:space:]]*Paired:[[:space:]]*//p' | head -1 || :)
    bt_trusted=$(printf '%s\n' "$bt_info" | sed -n 's/^[[:space:]]*Trusted:[[:space:]]*//p' | head -1 || :)
    bt_name=$(printf '%s\n' "$bt_info" | sed -n 's/^[[:space:]]*Name:[[:space:]]*//p' | head -1 || :)
    bt_rssi=$(printf '%s\n' "$bt_info" | sed -n 's/^[[:space:]]*RSSI:[[:space:]]*//p' | head -1 || :)
    [ -n "$bt_connected" ] || bt_connected=no
    [ -n "$bt_paired" ] || bt_paired=no
    [ -n "$bt_trusted" ] || bt_trusted=no
    [ -n "$bt_name" ] || bt_name=unknown
    [ -n "$bt_rssi" ] || bt_rssi=unknown
    if bt_scanning; then bt_scanning_json=true; else bt_scanning_json=false; fi
    # Report the whole MIDI chain, not just the radio link.  A pad can be
    # Connected while the bridge is dead, no engine holds the FIFO, or the
    # characteristic was never subscribed; none of those is "usable".
    if launch_pid_valid "$BASE/drum-bridge.pid" 'e1-ble-midi-bridge.sh' ||
       launch_pid_valid "$BASE/bridge.pid" 'e1-ble-midi-bridge.sh'; then
        bt_bridge_json=yes
    else
        bt_bridge_json=no
    fi
    bt_engine_json=$(launch_mode)
    if [ "$bt_connected" = yes ] && [ "$bt_bridge_json" = yes ] &&
       bt_midi_notifying "$bt_mac_now"; then
        bt_midi_json=yes
    else
        bt_midi_json=no
    fi
    # Historical bt.log failures must not masquerade as the current result.
    bt_last_error=$(cat "$BASE/bt-last-error" 2>/dev/null || :)
    [ "$bt_connected" != yes ] || bt_last_error=
    printf '{"mac":"%s","connected":"%s","paired":"%s","trusted":"%s","name":"%s","rssi":"%s","scanning":%s,"bridge":"%s","engine":"%s","midi":"%s","last_error":"%s"}' \
        "$bt_mac_now" "$(json_escape "$bt_connected")" "$(json_escape "$bt_paired")" \
        "$(json_escape "$bt_trusted")" "$(json_escape "$bt_name")" "$(json_escape "$bt_rssi")" "$bt_scanning_json" \
        "$bt_bridge_json" "$bt_engine_json" "$bt_midi_json" \
        "$(json_escape "$bt_last_error")"
}

# Only the unrelated management endpoints still require the persistent token.
case "$TOKEN" in *[!0-9a-fA-F]*) TOKEN= ;; esac

has_query_token() {
    [ -n "$TOKEN" ] || return 1
    case "$1" in
        token=$TOKEN|token=$TOKEN\&*|*\&token=$TOKEN|*\&token=$TOKEN\&*) return 0 ;;
    esac
    return 1
}

has_csrf() {
    [ -n "$TOKEN" ] || return 1
    case "$1" in
        csrf=$TOKEN|csrf=$TOKEN\&*|*\&csrf=$TOKEN|*\&csrf=$TOKEN\&*) return 0 ;;
    esac
    return 1
}

has_cookie() {
    [ -n "$TOKEN" ] || return 1
    case " $(printf '%s' "$cookie_hdr" | tr ';' ' ') " in
        *" e1tok=$TOKEN "*) return 0 ;;
    esac
    return 1
}

is_authed() {
    [ -n "$TOKEN" ] || return 1
    has_query_token "$1" && return 0
    has_cookie && return 0
    [ "$token_hdr" = "$TOKEN" ]
}

# LAN controls have no access credential. Reject cross-site browser writes:
# a custom header requires a CORS preflight (which this server never grants),
# and Host must be this device, not a DNS-rebinding domain. CLI/QML omit Origin.
lan_write_ok() {
    [ "$request_hdr" = 1 ] || return 1
    case "$fetch_site" in cross-site) return 1 ;; esac
    case "$host_hdr" in *:18080) lh=${host_hdr%:18080} ;; *) return 1 ;; esac
    case "$lh" in
        127.0.0.1|localhost) ;;
        *)
            case "$lh" in ''|*[!0-9.]*) return 1 ;; esac
            ip -4 addr show 2>/dev/null | awk -v h="$lh" '
                $1=="inet" {split($2,a,"/"); if(a[1]==h) found=1}
                END {exit !found}' || return 1
            ;;
    esac
    [ -z "$origin_hdr" ] || [ "$origin_hdr" = "http://$host_hdr" ]
}

# ---- engine launcher -----------------------------------------------------
# Two mutually exclusive engines share the codec: drumd and picoloop.  The
# launcher drives the existing start/stop scripts and hands the phone the
# LAN root address; no access token or expiry is used for these two engines.
DRUM_DIR=${E1_DRUM_DIR:-/mnt/sdcard/e1-linux/drum}
LAUNCH_PORT=18080

# Pick an address the phone can reach.  wlan0 is the normal LAN uplink, p2p0
# is E1's own hotspot, usb0 the USB network.  The old code fell back to a
# hardcoded 192.168.2.194, which is wrong as soon as DHCP hands out another
# address or wlan0 is down (the QR then encodes an unreachable host).
# IPv4 of one interface using ip(8) or ifconfig(1), whichever exists.
ip4_of() {
    a=$(ip -4 addr show "$1" 2>/dev/null \
         | sed -n 's/.*inet \([0-9.]*\).*/\1/p' | head -1 || :)
    [ -n "$a" ] || a=$(ifconfig "$1" 2>/dev/null \
         | sed -n 's/.*inet addr:\([0-9.]*\).*/\1/p' | head -1 || :)
    [ -n "$a" ] || a=$(ifconfig "$1" 2>/dev/null \
         | sed -n 's/.*inet \([0-9.]*\).*/\1/p' | head -1 || :)
    printf '%s' "$a"
}

launch_ip() {
    # Never fall back to a hardcoded address: a stale guess produces a QR that
    # scans cleanly but cannot be opened, which is worse than an explicit
    # "no LAN address" error.  Probe with every tool that may exist in the
    # minimal environment of inetd / the launcher hook.
    for dev in wlan0 p2p0 usb0; do
        ip=$(ip4_of "$dev")
        case "$ip" in
            ''|127.*|169.254.*) ip= ;;
        esac
        [ -n "$ip" ] && { printf '%s' "$ip"; return 0; }
    done
    dev=$(awk '$2=="00000000" && $4=="0003" {print $1; exit}' /proc/net/route 2>/dev/null || :)
    if [ -n "$dev" ]; then
        ip=$(ip4_of "$dev")
        case "$ip" in ''|127.*|169.254.*) ;; *) printf '%s' "$ip"; return 0 ;; esac
    fi
    for dev in $(ls /sys/class/net 2>/dev/null); do
        [ "$dev" = lo ] && continue
        ip=$(ip4_of "$dev")
        case "$ip" in ''|127.*|169.254.*) ;; *) printf '%s' "$ip"; return 0 ;; esac
    done
    for ip in $(awk '/\|-- /{a=$2} /host LOCAL/{print a}' /proc/net/fib_trie 2>/dev/null); do
        case "$ip" in ''|127.*|169.254.*) ;; *) printf '%s' "$ip"; return 0 ;; esac
    done
    printf ''
}

# A tap can land before any address exists: at boot the launcher is on screen
# while the native app (which owns wpa_supplicant/dhcpcd) has not started, so
# there may be no station link at all.  Wait briefly in the actions that need
# a URL; status reads and stop keep using launch_ip() and stay instant.
LAN_IP_WAIT=${E1_LAN_IP_WAIT:-8}
case "$LAN_IP_WAIT" in ''|*[!0-9]*) LAN_IP_WAIT=8 ;; esac
# Bounded in both directions for the same reason as cmd_deadline below: this
# loop runs inside the /api/launch request, so an unbounded value is an
# unbounded request slot.  12 s of address wait plus a few seconds of engine
# start stays under the launcher's 20 s client timeout (main.qml), which means
# a tap either gets its URL or gets an honest busy line -- never a reply the
# caller has already stopped reading.
[ "$LAN_IP_WAIT" -ge 1 ] 2>/dev/null || LAN_IP_WAIT=1
[ "$LAN_IP_WAIT" -le 12 ] 2>/dev/null || LAN_IP_WAIT=12
wait_launch_ip() {
    wip=$(launch_ip)
    [ -n "$wip" ] && { printf '%s' "$wip"; return 0; }
    wn=0
    while [ "$wn" -lt "$LAN_IP_WAIT" ]; do
        sleep 1
        wn=$((wn + 1))
        wip=$(launch_ip)
        [ -n "$wip" ] && { printf '%s' "$wip"; return 0; }
    done
    printf ''
}

# Machine-readable reason when there is no launchable address:
#   no_iface      /sys/class/net/wlan0 does not exist
#   iface_down    wlan0 exists but has no carrier (nothing brought it up)
#   no_link       carrier up but not associated
#   no_lease      associated, no DHCP address yet
net_detail() {
    [ -n "$1" ] && { printf 'ok'; return; }
    [ -d /sys/class/net/wlan0 ] || { printf 'no_iface'; return; }
    if iw dev wlan0 link 2>/dev/null | grep -q '^Connected'; then
        printf 'no_lease'; return
    fi
    case "$(cat /sys/class/net/wlan0/carrier 2>/dev/null || :)" in
        1) printf 'no_link' ;;
        *) printf 'iface_down' ;;
    esac
}

# One line per no-address event, kept on the SD card so a later session can
# tell "associated but no lease" from "not associated" without guessing.
net_note() {
    {
        printf '%s action=%s ip=%s ssid=%s reason=%s wpa=%s dhcpcd=%s\n' \
            "$(date '+%F %T')" "$1" "$(launch_ip)" \
            "$(iw dev wlan0 link 2>/dev/null | sed -n 's/.*SSID: //p' | head -1)" \
            "$(net_detail '')" \
            "$(pidof wpa_supplicant >/dev/null 2>&1 && echo up || echo down)" \
            "$(pidof dhcpcd >/dev/null 2>&1 && echo up || echo down)"
    } >>"$NET_EVENTS" 2>/dev/null || :
    # One line per no-address event, and the WiFi retry loop can produce many
    # per minute; the SD card is the smallest filesystem on this board.
    cap_log "$NET_EVENTS"
}

launch_live_pid() {
    p=$1
    needle=$2
    case "$p" in ''|*[!0-9]*) return 1 ;; esac
    [ -r "/proc/$p/stat" ] || return 1
    st=$(cut -d' ' -f3 < "/proc/$p/stat" 2>/dev/null || :)
    case "$st" in Z|z|X|x) return 1 ;; esac
    tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -q "$needle"
}

launch_drum_pid() {
    for p in $(pidof drumd 2>/dev/null || :); do
        if launch_live_pid "$p" drumd; then
            printf '%s' "$p"
            return 0
        fi
    done
    return 1
}

launch_pid_valid() {
    f=$1
    needle=$2
    [ -f "$f" ] || return 1
    p=$(cat "$f" 2>/dev/null || :)
    launch_live_pid "$p" "$needle"
}

launch_mode() {
    if launch_drum_pid >/dev/null; then
        printf 'drum'
    elif launch_pid_valid "$BASE/picoloop.pid" 'picoloop_e1_headless'; then
        printf 'synth'
    else
        printf 'idle'
    fi
}

launch_url() {
    ip=$(wait_launch_ip)
    [ -n "$ip" ] || { printf ''; return 0; }
    printf 'http://%s:%s/' "$ip" "$LAUNCH_PORT"
}

launch_save_kit() {
    [ -f /tmp/e1-drum-state.json ] || return 0
    # Take the FIRST "kit" field: that is the running kit.  The old greedy
    # `sed 's/.*"kit":"\([a-z0-9_]*\)".*/\1/'` matched the LAST one, which lives
    # in the presets array (every kit is listed there), so stop/start silently
    # restored the alphabetically last kit instead of the user's choice.
    k=$(grep -o '"kit":"[a-z0-9_]*"' /tmp/e1-drum-state.json 2>/dev/null | head -1 \
        | sed 's/^"kit":"//; s/"$//' || :)
    case "$k" in ''|*[!a-z0-9_]*) return 0 ;; esac
    printf '%s\n' "$k" > "$BASE/drum-kit.last" 2>/dev/null || :
}

launch_lock() {
    n=0
    while [ "$n" -lt 12 ]; do
        if mkdir "$BASE/.launch.lock" 2>/dev/null; then
            printf '%s\n' "$$" > "$BASE/.launch.lock/pid"
            return 0
        fi
        p=$(cat "$BASE/.launch.lock/pid" 2>/dev/null || :)
        if [ -n "$p" ] && ! kill -0 "$p" 2>/dev/null; then
            rm -rf "$BASE/.launch.lock"
            continue
        fi
        sleep 1
        n=$((n + 1))
    done
    return 1
}

launch_unlock() {
    rm -rf "$BASE/.launch.lock"
}

# A successful return means the bytes reached a FIFO reader, not that the
# engine applied them. The UI verifies learn/map against its next snapshot.
fifo_send() {
    [ -p "$1" ] || return 1
    ( printf '%s\n' "$2" > "$1" ) </dev/null >/dev/null 2>&1 &
    fw=$!; fn=0
    while kill -0 "$fw" 2>/dev/null; do
        if [ "$fn" -ge 40 ]; then
            kill -TERM "$fw" 2>/dev/null || :
            wait "$fw" 2>/dev/null || :
            return 1
        fi
        sleep 0.05
        fn=$((fn+1))
    done
    wait "$fw"
}

cookie_hdr=
token_hdr=
host_hdr=
origin_hdr=
request_hdr=
fetch_site=

IFS= read -r -t 3 -n 1024 line || exit 0
line=${line%"$cr"}
method=${line%% *}
tail=${line#* }
path=${tail%% *}
query=
case "$path" in *\?*) query=${path#*\?}; path=${path%%\?*} ;; esac

content_length=0
body_len_seen=0
count=0
while [ "$count" -lt 24 ]; do
    IFS= read -r -t 1 -n 2048 header || break
    header=${header%"$cr"}
    [ -n "$header" ] || break
    lname=$(printf '%s' "$header" | tr 'A-Z' 'a-z')
    case "$lname" in
        content-length:*)
            [ "$body_len_seen" -eq 0 ] || { reply '400' 'text/plain' 'duplicate content length'; exit 0; }
            body_len_seen=1
            value=$(printf '%s' "$header" | cut -d: -f2 | tr -d ' \r')
            case "$value" in ''|*[!0-9]*) reply '400' 'text/plain' 'bad content length'; exit 0 ;; *) content_length=$value ;; esac
            ;;
        cookie:*)
            cookie_hdr=$(printf '%s' "$header" | cut -d: -f2-)
            ;;
        x-e1-token:*)
            token_hdr=$(printf '%s' "$header" | cut -d: -f2- | tr -d ' \r')
            ;;
        host:*) host_hdr=$(printf '%s' "$lname" | cut -d: -f2- | tr -d ' \r') ;;
        origin:*) origin_hdr=$(printf '%s' "$header" | cut -d: -f2- | tr -d ' \r') ;;
        x-e1-request:*) request_hdr=$(printf '%s' "$header" | cut -d: -f2- | tr -d ' \r') ;;
        sec-fetch-site:*) fetch_site=$(printf '%s' "$lname" | cut -d: -f2- | tr -d ' \r') ;;
    esac
    count=$((count + 1))
done

[ "$content_length" -le 8192 ] || { reply '413' 'text/plain' 'body too large'; exit 0; }
body_in=
if [ "$content_length" -gt 0 ]; then
    bf=$(mktemp /tmp/e1-api-body.XXXXXX 2>/dev/null) || { reply '500' 'text/plain' 'temp unavailable'; exit 0; }
    # A client that declares a body and then stalls must not pin this inetd
    # child forever.  Use timeout where available (busybox provides it); the
    # fallback keeps the old behaviour on hosts without the applet.
    brc=0
    if command -v timeout >/dev/null 2>&1; then
        timeout 5 dd bs=1 count="$content_length" >"$bf" 2>/dev/null || brc=$?
    else
        dd bs=1 count="$content_length" >"$bf" 2>/dev/null || brc=$?
    fi
    got=$(wc -c <"$bf" 2>/dev/null || echo 0)
    if [ "$brc" -ne 0 ] || [ "$got" -ne "$content_length" ]; then
        rm -f "$bf"
        reply '400' 'text/plain' 'short or failed body'
        exit 0
    fi
    body_in=$(cat "$bf"; printf _)
    body_in=${body_in%_}
    rm -f "$bf"
fi

# Every request that reaches the API is a candidate activity stamp; the
# helper itself drops loopback (launcher poll) callers.
note_activity

# ---- LAN USB/ADB recovery (token + CSRF + same-origin gated) --------------
# Exists so a cold-boot USB gadget failure can be diagnosed and recovered
# without a physical replug.  No arbitrary shell: only fixed gadget actions.
usb_gadget_snap() {
    ud_cfg=/sys/kernel/config/usb_gadget/rockchip
    ud_udc=$(cat "$ud_cfg/UDC" 2>/dev/null || :)
    ud_state=$(cat /sys/class/udc/ff400000.usb/state 2>/dev/null || :)
    ud_otg=$(cat /sys/devices/platform/ff008000.syscon/ff008000.syscon:usb2-phy@100/otg_mode 2>/dev/null || :)
    ud_pid=$(cat "$ud_cfg/idProduct" 2>/dev/null || :)
    ud_oem=$(grep '^usb_' /oem/.usb_config 2>/dev/null | tr '\n' ' ')
    ud_fn=$(for f in "$ud_cfg"/configs/b.1/f[0-9]; do
        [ -e "$f" ] || continue
        basename "$(readlink "$f")"
    done | tr '\n' ' ')
    ud_adbd=$(pidof adbd 2>/dev/null || echo none)
    ud_log=$(grep -E '\[hook\]|adb|write error|Device or resource busy' \
        /tmp/e1launcher.log 2>/dev/null | tail -12 | tr '\000-\037' ' ' | tr '\n' ';')
}

usbdiag_reply() {
    usb_gadget_snap
    reply '200' 'application/json; charset=utf-8' \
        "$(printf '{"ok":true,"usb_config":"%s","udc":"%s","udc_state":"%s","otg_mode":"%s","idProduct":"%s","functions":"%s","adbd":"%s","log":"%s"}' \
            "$(json_escape "$ud_oem")" "$(json_escape "$ud_udc")" \
            "$(json_escape "$ud_state")" "$(json_escape "$ud_otg")" \
            "$(json_escape "$ud_pid")" "$(json_escape "$ud_fn")" \
            "$(json_escape "$ud_adbd")" "$(json_escape "$ud_log")")"
}

usb_adb_reply() {
    ud_action=$(printf '%s' "$body_in&$query" | tr '&' '\n' | \
        sed -n 's/^action=//p' | head -1 | tr -d '\r')
    case "$ud_action" in
        rebind)
            ud_out=$(/etc/init.d/S50usbdevice start adb 2>&1 || :)
            usb_gadget_snap
            ud_ok=true
            case "$ud_out" in
                *"write error"*|*"Device or resource busy"*) ud_ok=false ;;
            esac
            reply '200' 'application/json; charset=utf-8' \
                "$(printf '{"ok":%s,"action":"rebind","udc_state":"%s","output":"%s"}' \
                    "$ud_ok" "$(json_escape "$ud_state")" \
                    "$(json_escape "$(printf '%s' "$ud_out" | tr '\000-\037' ' ')")")"
            ;;
        soft_connect)
            ud_sc=/sys/class/udc/ff400000.usb/soft_connect
            [ -w "$ud_sc" ] || {
                reply '400' 'application/json; charset=utf-8' '{"ok":false,"error":"no_soft_connect"}'
                return 0
            }
            printf 'N' > "$ud_sc" 2>/dev/null || :
            sleep 1
            printf 'Y' > "$ud_sc" 2>/dev/null || :
            usb_gadget_snap
            reply '200' 'application/json; charset=utf-8' \
                "$(printf '{"ok":true,"action":"soft_connect","udc_state":"%s"}' \
                    "$(json_escape "$ud_state")")"
            ;;
        *)
            reply '400' 'application/json; charset=utf-8' '{"ok":false,"error":"bad_action"}'
            ;;
    esac
}

# Token-in-path entry: /<TOKEN> or /<TOKEN>/rest...  -> set session cookie,
# 302 to the clean path.  Bookmark once; no ?token= anywhere afterwards.
if [ -n "$TOKEN" ] && { [ "$path" = "/$TOKEN" ] || [ "${path#/$TOKEN/}" != "$path" ]; }; then
    subpath=${path#/$TOKEN}
    [ -n "$subpath" ] || subpath=/
    case "$subpath" in
        //*|*'\'*|*/../*|*/..|*' '*|*'"'*|*'<'*|*'>'*)
            reply '400' 'text/plain' 'bad token path'
            exit 0
            ;;
    esac
    printf 'HTTP/1.1 302 Found\r\nSet-Cookie: e1tok=%s; Path=/; Max-Age=2592000; SameSite=Lax\r\nX-E1-Status: ok\r\nX-E1-Contract: 1\r\nLocation: %s\r\nConnection: close\r\n\r\n' "$TOKEN" "$subpath"
    exit 0
fi

# legacy ?token= entry on HTML pages: promote to a cookie session and drop
# the query.  /api/* keeps working with ?token= directly (curl-friendly).
if [ -n "$TOKEN" ] && ! has_cookie && has_query_token "$query"; then
    case "$path" in
        /|/launch|/tone|/map)
            printf 'HTTP/1.1 302 Found\r\nSet-Cookie: e1tok=%s; Path=/; Max-Age=2592000; SameSite=Lax\r\nX-E1-Status: ok\r\nX-E1-Contract: 1\r\nLocation: %s\r\nConnection: close\r\n\r\n' "$TOKEN" "$path"
            exit 0
            ;;
    esac
fi

# Old drum bookmarks remain navigable, but never set an access cookie.
if [ -n "$DTOKEN" ] && { [ "$path" = "/$DTOKEN" ] || [ "$path" = "/$DTOKEN/" ] || [ "$path" = "/$DTOKEN/drum" ]; }; then
    printf 'HTTP/1.1 302 Found\r\nLocation: /\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n'
    exit 0
fi

case "$path" in
    /style.css)
        [ "$method" = GET ] || { reply '405' 'text/plain' 'method not allowed'; exit 0; }
        ;;
    /|/synth|/drum|/launch|/tone|/map|/api/status|/api/state|/api/bt/devices|/api/drum/state|/api/drum/files|/api/launch/qr)
        [ "$method" = GET ] || { reply '405' 'text/plain' 'use GET'; exit 0; }
        ;;
    /api/tone|/api/map|/api/bt|/api/layout|/api/presets)
        case "$method" in
            GET) ;;
            POST) lan_write_ok || { reply '403' 'application/json' '{"ok":false,"error":"bad_origin_or_request"}'; exit 0; } ;;
            *) reply '405' 'text/plain' 'method not allowed'; exit 0 ;;
        esac
        ;;
    /api/control|/api/cmd|/api/drum|/api/launch)
        [ "$method" = POST ] || { reply '405' 'text/plain' 'use POST'; exit 0; }
        lan_write_ok || { reply '403' 'application/json' '{"ok":false,"error":"bad_origin_or_request"}'; exit 0; }
        ;;
    /api/radio)
        if [ "$method" = GET ]; then
            is_authed "$query" || { reply '401' 'application/json; charset=utf-8' '{"ok":false,"status":"denied","error":"bad_token"}'; exit 0; }
        elif [ "$method" = POST ]; then
            has_csrf "$query" || has_csrf "$body_in" || { reply '403' 'application/json; charset=utf-8' '{"ok":false,"status":"denied","error":"bad_csrf"}'; exit 0; }
            raction=$(printf '%s' "$body_in&$query" | tr '&' '\n' | sed -n 's/^action=//p' | head -1 | tr -d '\r')
            case "$raction" in
                wifi_on) radio_wifi_action ;;
                bt_on)   radio_bt_action ;;
                *)       reply '400' 'application/json; charset=utf-8' '{"ok":false,"status":"denied","error":"bad_action"}'; exit 0 ;;
            esac
        else
            reply '405' 'text/plain' 'method not allowed'; exit 0
        fi
        ;;
    /api/ftp|/api/ap)
        if [ "$method" = GET ]; then
            is_authed "$query" || { reply '401' 'application/json; charset=utf-8' '{"ok":false,"status":"denied","error":"bad_token"}'; exit 0; }
        elif [ "$method" = POST ]; then
            has_csrf "$query" || has_csrf "$body_in" || { reply '403' 'application/json; charset=utf-8' '{"ok":false,"status":"denied","error":"bad_csrf"}'; exit 0; }
        else
            reply '405' 'text/plain' 'method not allowed'; exit 0
        fi
        ;;
    /api/reader)
        # Same gate as FTP: GET status needs the token, POST start/stop needs
        # csrf.  The book web server itself (e1rs on 18095) is LAN-open read-only.
        if [ "$method" = GET ]; then
            is_authed "$query" || { reply '401' 'application/json; charset=utf-8' '{"ok":false,"status":"denied","error":"bad_token"}'; exit 0; }
        elif [ "$method" = POST ]; then
            has_csrf "$query" || has_csrf "$body_in" || { reply '403' 'application/json; charset=utf-8' '{"ok":false,"status":"denied","error":"bad_csrf"}'; exit 0; }
        else
            reply '405' 'text/plain' 'method not allowed'; exit 0
        fi
        ;;
    /api/webdav)
        # Same gate as FTP/Reader: GET status needs the token, POST start/stop
        # needs csrf.  The WebDAV server itself (e1webd on 18096) is LAN-open
        # anonymous read-write; only this control route is token-gated.
        if [ "$method" = GET ]; then
            is_authed "$query" || { reply '401' 'application/json; charset=utf-8' '{"ok":false,"status":"denied","error":"bad_token"}'; exit 0; }
        elif [ "$method" = POST ]; then
            has_csrf "$query" || has_csrf "$body_in" || { reply '403' 'application/json; charset=utf-8' '{"ok":false,"status":"denied","error":"bad_csrf"}'; exit 0; }
        else
            reply '405' 'text/plain' 'method not allowed'; exit 0
        fi
        ;;
    /api/vmpc)
        # Same gate as FTP/Reader/WebDAV: GET status needs the token, POST
        # start/stop needs csrf.  VMPC is a local audio engine (no LAN port).
        if [ "$method" = GET ]; then
            is_authed "$query" || { reply '401' 'application/json; charset=utf-8' '{"ok":false,"status":"denied","error":"bad_token"}'; exit 0; }
        elif [ "$method" = POST ]; then
            has_csrf "$query" || has_csrf "$body_in" || { reply '403' 'application/json; charset=utf-8' '{"ok":false,"status":"denied","error":"bad_csrf"}'; exit 0; }
        else
            reply '405' 'text/plain' 'method not allowed'; exit 0
        fi
        ;;
    /api/padwolf)
        # Same gate as VMPC: GET status needs the token, POST start/stop needs
        # csrf.  padwolf is the drum-machine page + control CGI on its own
        # port 18091 (private inetd), driven here only through e1-padwolfctl.sh.
        if [ "$method" = GET ]; then
            is_authed "$query" || { reply '401' 'application/json; charset=utf-8' '{"ok":false,"status":"denied","error":"bad_token"}'; exit 0; }
        elif [ "$method" = POST ]; then
            has_csrf "$query" || has_csrf "$body_in" || { reply '403' 'application/json; charset=utf-8' '{"ok":false,"status":"denied","error":"bad_csrf"}'; exit 0; }
        else
            reply '405' 'text/plain' 'method not allowed'; exit 0
        fi
        ;;
    /api/shuffle)
        if [ "$method" = GET ]; then
            is_authed "$query" || { reply '401' 'application/json; charset=utf-8' '{"ok":false,"status":"denied","error":"bad_token"}'; exit 0; }
        elif [ "$method" = POST ]; then
            has_csrf "$query" || has_csrf "$body_in" || { reply '403' 'application/json; charset=utf-8' '{"ok":false,"status":"denied","error":"bad_csrf"}'; exit 0; }
        else
            reply '405' 'text/plain' 'method not allowed'; exit 0
        fi
        ;;
    /api/shuffle/qr)
        [ "$method" = GET ] || { reply '405' 'text/plain' 'method not allowed'; exit 0; }
        is_authed "$query" || { reply '401' 'application/json; charset=utf-8' '{"ok":false,"status":"denied","error":"bad_token"}'; exit 0; }
        ;;
    /api/shuffle/ticket)
        [ "$method" = POST ] || { reply '405' 'text/plain' 'use POST'; exit 0; }
        has_csrf "$query" || has_csrf "$body_in" || { reply '403' 'application/json; charset=utf-8' '{"ok":false,"status":"denied","error":"bad_csrf"}'; exit 0; }
        ;;
    /api/usbdiag)
        [ "$method" = GET ] || { reply '405' 'text/plain' 'use GET'; exit 0; }
        is_authed "$query" || { reply '401' 'application/json; charset=utf-8' '{"ok":false,"status":"denied","error":"bad_token"}'; exit 0; }
        ;;
    /api/adb)
        [ "$method" = POST ] || { reply '405' 'text/plain' 'use POST'; exit 0; }
        lan_write_ok || { reply '403' 'application/json; charset=utf-8' '{"ok":false,"status":"denied","error":"bad_origin_or_request"}'; exit 0; }
        has_csrf "$query" || has_csrf "$body_in" || { reply '403' 'application/json; charset=utf-8' '{"ok":false,"status":"denied","error":"bad_csrf"}'; exit 0; }
        ;;
    /api/drift)
        if [ "$method" = GET ]; then
            is_authed "$query" || { reply '401' 'application/json; charset=utf-8' '{"ok":false,"status":"denied","error":"bad_token"}'; exit 0; }
        elif [ "$method" = POST ]; then
            lan_write_ok || { reply '403' 'application/json; charset=utf-8' '{"ok":false,"status":"denied","error":"bad_origin_or_request"}'; exit 0; }
            has_csrf "$query" || has_csrf "$body_in" || { reply '403' 'application/json; charset=utf-8' '{"ok":false,"status":"denied","error":"bad_csrf"}'; exit 0; }
        else
            reply '405' 'text/plain' 'method not allowed'; exit 0
        fi
        ;;
    /api/remotefm)
        if [ "$method" = GET ]; then
            is_authed "$query" || { reply '401' 'application/json; charset=utf-8' '{"ok":false,"status":"denied","error":"bad_token"}'; exit 0; }
        elif [ "$method" = POST ]; then
            lan_write_ok || { reply '403' 'application/json; charset=utf-8' '{"ok":false,"status":"denied","error":"bad_origin_or_request"}'; exit 0; }
            has_csrf "$query" || has_csrf "$body_in" || { reply '403' 'application/json; charset=utf-8' '{"ok":false,"status":"denied","error":"bad_csrf"}'; exit 0; }
        else
            reply '405' 'text/plain' 'method not allowed'; exit 0
        fi
        ;;
    /api/poweroff)
        # Destructive: stop the web services and power the device off.  Local
        # writes are already gated by CSRF; the launcher sends the same token.
        [ "$method" = POST ] || { reply '405' 'text/plain' 'use POST'; exit 0; }
        has_csrf "$query" || has_csrf "$body_in" || { reply '403' 'application/json; charset=utf-8' '{"ok":false,"status":"denied","error":"bad_csrf"}'; exit 0; }
        ;;
    *)
        reply '404' 'text/plain' 'not found'
        exit 0
        ;;
esac

# The bare IP:port follows the active engine; /synth and /drum stay explicit.
if [ "$path" = / ] && [ "$(launch_mode)" = drum ]; then
    path=/drum
fi
[ "$path" != /synth ] || path=/

case "$path" in
    /style.css)
        body=$(cat <<'CSSEOF'
:root,[data-theme=dark]{
 --bg:#0a0e12;--panel:#12181f;--deep:#0d1319;--line:#2a3b4c;--line2:#1d2a36;
 --txt:#e6f0f6;--dim:#5c7484;--acc:#35e07a;--acc2:#fbbf24;--ink:#0a0e12;
 --glow:none;--scan:none}
[data-theme=light]{
 --bg:#eef1f5;--panel:#ffffff;--deep:#e6ebf1;--line:#b9c6d3;--line2:#d5dee7;
 --txt:#17222e;--dim:#75869a;--acc:#0d9150;--acc2:#b26a00;--ink:#ffffff;
 --glow:none;--scan:none}
[data-theme=cyber]{
 --bg:#090016;--panel:#170a2f;--deep:#120726;--line:#4321a8;--line2:#2a1568;
 --txt:#eadeff;--dim:#9d86c9;--acc:#00e5ff;--acc2:#ff2ec4;--ink:#090016;
 --glow:0 0 8px var(--acc);--scan:linear-gradient(rgba(255,46,196,.05) 50%,rgba(0,229,255,.05) 50%)}
html{color-scheme:dark}
[data-theme=light]{color-scheme:light}
body{font-family:ui-monospace,'Cascadia Mono',Consolas,monospace;background:var(--bg);
 background-image:var(--scan);background-size:100% 4px;color:var(--txt);margin:0;padding:14px}
main{width:min(600px,100%)}
h1{font-size:15px;letter-spacing:4px;margin:0 0 12px;font-weight:700;display:flex;align-items:center;gap:8px}
h1 b{color:var(--acc)}
h2{font-size:10px;letter-spacing:3px;color:var(--dim);margin:16px 0 6px;border-bottom:1px solid var(--line2);padding-bottom:3px}
.st{font-size:11px;letter-spacing:2px;color:var(--dim)}
.st.on{color:var(--acc)}
button{font-family:inherit;background:var(--panel);color:var(--txt);border:2px solid var(--line);
 padding:7px 13px;font-size:12px;letter-spacing:1px;cursor:pointer}
button:hover{border-color:var(--acc)}
button:active{transform:translate(1px,1px)}
.row{display:flex;gap:10px;align-items:center;flex-wrap:wrap;margin:8px 0}
.sec{font-size:10px;letter-spacing:3px;color:var(--dim);margin:16px 0 6px;border-bottom:1px solid var(--line2);padding-bottom:3px}
.theme-last{display:flex;justify-content:flex-end;margin:12px 0 0}
#thm{font-size:10px;padding:4px 8px}
.bpm b{color:var(--acc2);font-size:15px}
input[type=range]{accent-color:var(--acc);width:140px}
.grid{display:grid;grid-template-columns:34px repeat(16,1fr);gap:4px;width:100%}
.lbl{color:var(--dim);font-size:10px;align-self:center;letter-spacing:1px}
.cell{aspect-ratio:1;background:var(--deep);border:2px solid var(--line2);padding:0}
.cell.on{background:var(--acc);border-color:var(--acc);box-shadow:var(--glow)}
.cell.play{border-color:var(--acc2)}
.pads{display:grid;grid-template-columns:repeat(4,1fr);gap:6px;width:100%}
.pad{height:56px;background:var(--panel);border:2px solid var(--line);display:flex;align-items:center;
 justify-content:center;font-size:12px;color:var(--dim);user-select:none;-webkit-user-select:none;-webkit-touch-callout:none;touch-action:none;cursor:pointer}
.pad.hit{background:var(--acc2);color:var(--ink);border-color:var(--acc2);box-shadow:var(--glow)}
.fxs{display:grid;grid-template-columns:repeat(2,1fr);gap:8px 30px;width:100%}
.fx{display:flex;align-items:center;gap:8px;font-size:12px}
.fx span{width:34px;color:var(--dim);letter-spacing:1px}
.fx b{width:28px;text-align:right;color:var(--acc2);font-weight:400}
.fx input{flex:1;min-width:80px;width:auto}
pre{background:var(--deep);border:2px solid var(--line2);padding:8px;overflow:auto;max-height:130px;
 font-size:11px;line-height:1.5;color:var(--acc);margin:0}
a{color:var(--acc);text-decoration:none;border-bottom:1px dotted var(--line);font-size:12px;letter-spacing:1px}
p{font-size:12px;color:var(--dim);line-height:1.7}
textarea{width:100%;max-width:600px;background:var(--deep);color:var(--acc);border:2px solid var(--line2);
 font-family:inherit;font-size:13px;padding:8px;box-sizing:border-box}
#msg{color:var(--acc2)}
.padgrid{display:grid;grid-template-columns:repeat(4,1fr);gap:6px;width:100%}
.padcell{display:flex;gap:4px;align-items:center;background:var(--deep);border:2px solid var(--line2);padding:4px 6px}
.padcell span{color:var(--dim);font-size:11px;min-width:24px;letter-spacing:1px}
.padcell input{width:54px;background:var(--panel);color:var(--txt);border:2px solid var(--line);padding:4px;font-family:inherit}
.padcell button{padding:2px 7px;font-size:12px}
.padcell select{width:74px;background:var(--panel);color:var(--txt);border:2px solid var(--line);padding:3px;font-family:inherit;font-size:11px}
.bpmnum{display:inline-flex;align-items:center;gap:4px}
.bpmnum input{width:64px;background:var(--panel);color:var(--txt);border:2px solid var(--line);
 padding:5px 6px;font-family:inherit;font-size:13px;text-align:center;appearance:textfield;-moz-appearance:textfield}
.bpmnum input::-webkit-outer-spin-button,.bpmnum input::-webkit-inner-spin-button{-webkit-appearance:none;margin:0}
.spinbtn{padding:5px 8px;font-size:10px;line-height:1}
.btpick{flex-wrap:nowrap}
.btpick select{flex:1;min-width:0;max-width:100%;font-size:12px;padding:6px}
.btpick button{padding:4px 9px;font-size:11px}
.btinfo{font-size:11px;color:var(--dim);line-height:1.5;margin-top:2px}
.btinfo em{font-style:normal;font-size:9px;letter-spacing:1px;color:var(--dim);border:1px solid var(--line);padding:1px 4px;margin-left:4px}
.btinfo em.p{color:var(--acc2);border-color:var(--acc2)}
.btinfo em.s{color:var(--acc);border-color:var(--acc)}
.mapgrid{display:grid;grid-template-columns:34px 74px 74px 74px 1fr;gap:6px;width:100%;align-items:center}
.mapgrid>*{font-size:11px}
.learnbox{border:2px solid var(--acc2);padding:8px;background:var(--deep)}
.learnbox.on{border-color:var(--acc)}
select{background:var(--panel);color:var(--txt);border:2px solid var(--line);padding:5px;font-family:inherit}
CSSEOF
)
        reply '200' 'text/css; charset=utf-8' "$body"
        ;;
    /)
        # Quoted delimiter on purpose (P1-1): this page is static HTML+JS with no
        # interpolation, so an unquoted here-doc buys nothing and costs two failure
        # modes if the markup ever gains a literal $ or backquote -- the text is shell
        # source, so it would be expanded or executed inside the CGI, and under
        # set -eu an unset name makes the whole request die instead of rendering.
        body=$(cat <<'EOF'
<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>E1 Stage</title>
<link rel=stylesheet href=/style.css>
<script>(function(){var t=localStorage.e1theme||'dark';document.documentElement.dataset.theme=t})()</script>
<h1>E1<b>▮</b>STAGE <span id="hb" class="st">…</span></h1>
<main>
<div class="row">
<button id="play">▶</button>
<button id="stop">■</button>
<button id="panic" style="background:#7a1f1f;color:#fff" aria-label="Panic mute">PANIC</button>
<span class="bpm">BPM <b id="bpmt">–</b></span>
<span class="bpmnum">
<button type="button" id="bpmdn" class="spinbtn" aria-label="BPM down">▼</button>
<input id="bpmn" type="number" min="20" max="500" step="1" inputmode="numeric">
<button type="button" id="bpmup" class="spinbtn" aria-label="BPM up">▲</button>
</span>
<button id="mode">LIVE</button>
<button id="trk">T1</button>
</div>
<div class="sec">SEQUENCER</div>
<div class="grid" id="grid"></div>
<div class="sec">PADS · hold = sustain</div>
<div class="pads" id="pads"></div>
<div class="sec">EFFECTS</div>
<div class="fxs" id="sliders"></div>
<div class="row">
<button id="clr">CLR</button>
<button id="reton">RETONIZE</button>
<a href="/tone">TONE</a><a href="/map">PADMAP</a><a href="/launch">LAUNCH</a><a href="/api/status">JSON</a>
</div>
<div class="sec">MIDI LEARN <span id="midisrc" class="st"></span></div>
<pre id="midi">–</pre>
<div class="sec">BLUETOOTH</div>
<div class="row btpick">
<select id="btsel" aria-label="Bluetooth devices"></select>
<button id="btconn">CONNECT</button>
<button id="bttrust">TRUST</button>
</div>
<div class="row">
<span id="bts" class="st">…</span>
<button id="btscan">SCAN</button>
<button id="btd">DISCONNECT</button>
<span id="btmsg" class="st"></span>
</div>
<div id="btinfo" class="btinfo"></div>
<div class="sec">ENGINE</div>
<div class="row">
<div id="enginectl" style="display:inline">
<button type="button" data-action="start">START</button>
<button type="button" data-action="stop">STOP</button>
<button type="button" data-action="restart">RESTART</button>
<span id="engine-msg" role="status"></span>
</div>
</div>
<div class="theme-last"><button id="thm">DARK</button></div>
</main>
<script>
var S=null,tone={},slidersBox=document.getElementById('sliders');
document.getElementById('enginectl').onclick=function(e){
  var a=e.target.getAttribute('data-action');if(!a)return;
  e.target.disabled=true;
  fetch('/api/control',{method:'POST',headers:{'X-E1-Request':'1'},body:'action='+a})
    .then(function(r){if(!r.ok)throw new Error('HTTP '+r.status);return r.text()})
    .then(function(){document.getElementById('engine-msg').textContent='完成'})
    .catch(function(x){document.getElementById('engine-msg').textContent=x.message})
    .then(function(){e.target.disabled=false});
};
function cmd(c){fetch('/api/cmd',{method:'POST',headers:{'X-E1-Request':'1'},body:c,keepalive:true})}
var g=document.getElementById('grid'),cells=[];
for(var t=0;t<4;t++){
  var lab=document.createElement('div');lab.className='lbl';lab.textContent='T'+(t+1);g.appendChild(lab);
  cells[t]=[];
  for(var i=0;i<16;i++){
    var b=document.createElement('button');b.className='cell';
    b.dataset.t=t;b.dataset.i=i;
    g.appendChild(b);cells[t].push(b);
  }
}
g.addEventListener('click',function(e){
  var b=e.target;if(!b.classList.contains('cell'))return;
  var t=b.dataset.t,i=b.dataset.i,on=!b.classList.contains('on');
  b.classList.toggle('on',on);cmd('step '+t+' '+i+' '+(on?1:0));
});
var pads=document.getElementById('pads');
for(var i=0;i<16;i++){
  var d=document.createElement('div');d.className='pad';d.textContent=52+i;
  d.dataset.n=52+i;pads.appendChild(d);
}
var padHold={};
function padRelease(pid,quiet){
  var h=padHold[pid];if(!h)return;
  delete padHold[pid];clearTimeout(h.timer);
  if(h.d&&h.d.classList)h.d.classList.remove('hit');
  if(!quiet)cmd('trig 0 '+h.note+' off');
}
function padFlush(){for(var k in padHold)padRelease(k)}
pads.addEventListener('pointerdown',function(e){
  var d=e.target.closest('.pad');if(!d)return;e.preventDefault();
  padRelease(e.pointerId);
  var n=d.dataset.n;
  d.classList.add('hit');
  if(d.setPointerCapture){try{d.setPointerCapture(e.pointerId)}catch(_){}}
  padHold[e.pointerId]={d:d,note:n,timer:setTimeout((function(pid){return function(){padRelease(pid)}})(e.pointerId),6000)};
  cmd('trig 0 '+n+' on');
});
pads.addEventListener('pointerup',function(e){padRelease(e.pointerId)});
pads.addEventListener('pointercancel',function(e){padRelease(e.pointerId)});
pads.addEventListener('lostpointercapture',function(e){padRelease(e.pointerId)});
pads.addEventListener('pointerleave',function(e){
  var d=e.target.closest('.pad');if(!d)return;
  if(d.hasPointerCapture&&d.hasPointerCapture(e.pointerId))return;
  padRelease(e.pointerId);
});
window.addEventListener('blur',padFlush);
window.addEventListener('pagehide',padFlush);
document.addEventListener('visibilitychange',function(){if(document.hidden)padFlush()});
[['CTO','cutoff'],['RES','resonance'],['ATT','attack'],['DEC','decay'],
 ['SUS','sustain'],['REL','release'],['FDP','fx_depth'],['FSP','fx_speed'],['VOL','vol']].forEach(function(p){
  var d=document.createElement('div');d.className='fx';
  d.innerHTML='<span>'+p[0]+'</span><input type="range" min="0" max="127" data-k="'+p[1]+'" title="'+p[1]+'"><b>–</b>';
  slidersBox.appendChild(d);
});
var toneTimer=null;
slidersBox.addEventListener('input',function(e){
  var k=e.target.dataset.k;if(!k)return;
  tone[k]=e.target.value;
  e.target.parentNode.querySelector('b').textContent=e.target.value;
  clearTimeout(toneTimer);toneTimer=setTimeout(pushTone,500);
});
function pushTone(){
  var base=S&&S.tone?JSON.parse(JSON.stringify(S.tone)):{};
  for(var k in tone)base[k]=tone[k];
  var s=[];for(var k in base)s.push(k+'='+base[k]);
  fetch('/api/tone',{method:'POST',headers:{'X-E1-Request':'1'},body:s.join('\n')})
  .then(function(){cmd('retonize')});
}
document.getElementById('play').onclick=function(){cmd('play 1')};
document.getElementById('stop').onclick=function(){cmd('play 0')};
document.getElementById('panic').onclick=function(){padFlush();cmd('panic')};
document.getElementById('mode').onclick=function(){cmd('mode '+((S&&S.mode)?0:1))};
document.getElementById('trk').onclick=function(){cmd('track '+(((S?S.track:0)+1)%4))};
document.getElementById('clr').onclick=function(){cmd('clr '+(S?S.track:0))};
document.getElementById('reton').onclick=function(){cmd('retonize')};
var bpmn=document.getElementById('bpmn'),bpmLast=null;
function bpmCommit(v){
  var n=parseInt(v,10);
  if(isNaN(n)){if(bpmLast!=null)bpmn.value=bpmLast;return}
  if(n<20)n=20;if(n>500)n=500;
  bpmn.value=n;bpmLast=n;
  cmd('bpm '+n);
}
function bpmStep(d){
  var cur=parseInt(bpmn.value,10);
  if(isNaN(cur))cur=(S&&S.bpm)||bpmLast||120;
  bpmCommit(cur+d);
}
bpmn.addEventListener('change',function(){bpmCommit(this.value)});
bpmn.addEventListener('keydown',function(e){
  if(e.key==='Enter'){e.preventDefault();bpmCommit(this.value);this.blur()}
});
document.getElementById('bpmup').onclick=function(){bpmStep(1)};
document.getElementById('bpmdn').onclick=function(){bpmStep(-1)};
function render(s){
  var hb=document.getElementById('hb');
  hb.textContent=s.playing?'● PLAYING':'○ STOPPED';
  hb.className='st'+(s.playing?' on':'');
  document.getElementById('bpmt').textContent=s.bpm;
  if(s.tone){
    var inps=slidersBox.querySelectorAll('input');
    for(var q=0;q<inps.length;q++){
      var k=inps[q].dataset.k;
      if(s.tone[k]!=null&&document.activeElement!==inps[q]){
        inps[q].value=s.tone[k];
        inps[q].parentNode.querySelector('b').textContent=s.tone[k];
      }
    }
  }
  if(document.activeElement!==bpmn){bpmn.value=s.bpm;bpmLast=s.bpm}
  document.getElementById('mode').textContent=s.mode?'GRID':'LIVE';
  document.getElementById('trk').textContent='T'+(s.track+1);
  for(var t=0;t<Math.min(4,s.tracks.length);t++){
    var tr=s.tracks[t];
    for(var i=0;i<16;i++){
      cells[t][i].classList.toggle('on',(tr.cells||'')[i]==='1');
      cells[t][i].classList.toggle('play',i===tr.step);
    }
  }
  document.getElementById('midi').textContent=(s.midi||[]).join('\n')||'–';
}
function poll(){
  fetch('/api/state').then(function(r){return r.json()}).then(function(s){
    if(s.error){document.getElementById('hb').textContent='engine offline';return}
    S=s;render(s);
  }).catch(function(){document.getElementById('hb').textContent='engine offline'});
}
setInterval(poll,400);poll();
var btTimer=null,btDevs=[];
function btState(){
  fetch('/api/bt').then(function(r){return r.json()}).then(function(b){
    var el=document.getElementById('bts');
    el.textContent=(b.name||'unknown')+' '+b.mac+' · '+(b.connected==='yes'?'CONNECTED':'offline')+(b.scanning?' · SCANNING':'');
    el.className='st'+(b.connected==='yes'?' on':'');
  }).catch(function(){});
}
function btFlags(x){
  var f=[];
  if(x.selected)f.push('TARGET');
  if(x.connected==='yes')f.push('CONNECTED');
  if(x.paired==='yes')f.push('PAIRED');
  if(x.trusted==='yes')f.push('TRUSTED');
  return f;
}
function btShowSel(){
  var sel=document.getElementById('btsel'),el=document.getElementById('btinfo'),x=null;
  for(var i=0;i<btDevs.length;i++)if(btDevs[i].mac===sel.value){x=btDevs[i];break}
  el.innerHTML='';
  if(!x)return;
  var a=document.createElement('span');a.textContent=(x.name||'(unnamed)')+' · '+x.mac;el.appendChild(a);
  btFlags(x).forEach(function(t){
    var e=document.createElement('em');e.textContent=t;
    e.className=t==='TARGET'?'s':(t==='PAIRED'?'p':'');
    el.appendChild(e);
  });
}
function btRender(d){
  var sel=document.getElementById('btsel'),cur=d.selected||'',keep=sel.value;
  btDevs=(d.devices||[]).slice().sort(function(a,b){
    function sc(x){return (x.selected?8:0)+(x.connected==='yes'?4:0)+(x.paired==='yes'?2:0)}
    var r=sc(b)-sc(a);
    return r!==0?r:String(a.name||a.mac).localeCompare(String(b.name||b.mac));
  });
  sel.innerHTML='';
  if(!btDevs.length){var o=document.createElement('option');o.value='';o.textContent='no devices — press SCAN';sel.appendChild(o);sel.disabled=true}
  else{
    sel.disabled=false;
    btDevs.forEach(function(x){
      var o=document.createElement('option');o.value=x.mac;
      var f=btFlags(x);
      o.textContent=(x.name||'(unnamed)')+'  '+x.mac+(f.length?'  ['+f.join(' ')+']':'');
      if(x.mac===keep||(!keep&&x.mac===cur))o.selected=true;
      sel.appendChild(o);
    });
    // Keep the saved target visible even when it is not advertising now.
    var found=false;
    for(var i=0;i<btDevs.length;i++)if(btDevs[i].mac===cur){found=true;break}
    if(cur&&!found){
      var t=document.createElement('option');t.value=cur;
      t.textContent='(saved target)  '+cur;t.selected=true;sel.appendChild(t);
    }
  }
  btShowSel();
  clearTimeout(btTimer);
  if(d.scanning)btTimer=setTimeout(btDevices,2000);
}
function btDevices(){fetch('/api/bt/devices').then(function(r){return r.json()}).then(btRender).catch(function(){})}
function btSelected(){
  var v=document.getElementById('btsel').value;
  for(var i=0;i<btDevs.length;i++)if(btDevs[i].mac===v)return btDevs[i];
  return null;
}
function btAction(a,m){
  fetch('/api/bt',{method:'POST',headers:{'X-E1-Request':'1'},body:'action='+a+(m?'&mac='+encodeURIComponent(m):'')})
  .then(function(r){return r.json()}).then(function(j){
    document.getElementById('btmsg').textContent=j.error?j.error:(a+(j.mac?' '+j.mac:''));
    if(j.error)return;
    setTimeout(btState,800);setTimeout(btDevices,1500);
    if(a==='connect'){setTimeout(btState,5000);setTimeout(btDevices,6000)}
  }).catch(function(){});
}
document.getElementById('btsel').onchange=btShowSel;
document.getElementById('btconn').onclick=function(){
  var x=btSelected();
  if(x)btAction('connect',x.mac);else btAction('connect');
};
document.getElementById('bttrust').onclick=function(){
  var x=btSelected();
  if(x)btAction('trust',x.mac);
};
document.getElementById('btscan').onclick=function(){btAction('scan');clearTimeout(btTimer);btTimer=setTimeout(btDevices,1500)};
document.getElementById('btd').onclick=function(){btAction('disconnect')};
function btSource(){
  fetch('/api/bt').then(function(r){return r.json()}).then(function(b){
    var el=document.getElementById('midisrc');
    el.textContent='SRC '+(b.name||'?')+' · '+(b.connected==='yes'?'connected':'offline');
    el.className='st'+(b.connected==='yes'?' on':'');
  }).catch(function(){});
}
setInterval(btState,3000);btState();btDevices();
setInterval(btSource,5000);btSource();
var th=document.getElementById('thm'),themes=['dark','light','cyber'];
th.textContent=(localStorage.e1theme||'dark').toUpperCase();
th.onclick=function(){var i=themes.indexOf(document.documentElement.dataset.theme||'dark');
 var t=themes[(i+1)%themes.length];document.documentElement.dataset.theme=t;
 localStorage.e1theme=t;th.textContent=t.toUpperCase()};
</script>
EOF
)
        reply '200' 'text/html; charset=utf-8' "$body"
        ;;
    /launch)
        lmode_page=$(launch_mode)
        lexp_num=0
        # P1-1: quoted here-docs with the two dynamic values emitted by printf.
        # An unquoted here-doc expands the whole 160-line template, so a literal
        # $ in future markup -- a jQuery-style alias, a CSS escape -- would be
        # substituted or dropped here without any error.
        lhead=$(cat <<'EOLH'
<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>E1 LAUNCH</title>
<link rel=icon href="data:,">
<link rel=stylesheet href=/style.css>
<script>(function(){var t=localStorage.e1theme||'dark';document.documentElement.dataset.theme=t})()</script>
<style>
.cards{display:grid;grid-template-columns:1fr 1fr;gap:12px;margin:10px 0}
@media(max-width:520px){.cards{grid-template-columns:1fr}}
.card{display:flex;flex-direction:column;gap:6px;align-items:flex-start;padding:16px;
 border:2px solid var(--line);background:var(--panel);color:var(--txt);font:inherit;
 letter-spacing:2px;cursor:pointer;text-align:left}
.card:hover{border-color:var(--acc)}
.card b{font-size:16px;color:var(--acc)}
.card small{font-size:10px;color:var(--dim);letter-spacing:2px}
.card[disabled]{opacity:.45;cursor:default}
#msg{min-height:1.6em;font-size:12px;color:var(--acc2);margin:8px 0}
.mode{font-size:12px;color:var(--dim)}
.mode em{font-style:normal;color:var(--acc)}
#modal{position:fixed;inset:0;background:rgba(0,0,0,.72);display:none;align-items:center;justify-content:center;padding:16px;z-index:20}
#modal.on{display:flex}
.sheet{background:var(--panel);border:2px solid var(--line);padding:16px;max-width:360px;width:100%}
.sheet h2{margin:0 0 10px;font-size:12px;letter-spacing:3px;color:var(--acc)}
#qr{display:none;width:100%;max-width:260px;margin:0 auto 10px;background:#fff;padding:8px;image-rendering:pixelated;border:2px solid var(--line2)}
#u{width:100%;box-sizing:border-box;background:var(--deep);color:var(--acc);border:2px solid var(--line2);padding:7px;font-family:inherit;font-size:12px}
.exp{font-size:12px;color:var(--dim);margin:8px 0}
.tip{font-size:11px;color:var(--dim);line-height:1.7}
/* ---- 320px / small handheld: single column, 40px targets, QR on screen */
@media(max-width:360px){
 body{padding:10px}
 h1{font-size:13px;letter-spacing:2px}
 button{min-height:40px}
 .cards{gap:10px}
 .card{width:100%;min-height:64px;padding:12px}
 .row{gap:8px}
 .row>button,.row>a{min-height:40px;display:inline-flex;align-items:center;justify-content:center;padding:8px 12px}
 #msg{font-size:11px}
 #modal{padding:8px;overflow:auto;align-items:flex-start}
 .sheet{max-width:100%;max-height:100%;overflow:auto;padding:12px;margin:auto}
 #qr{max-width:min(200px,calc(100vw - 56px))}
 #u{min-height:40px;font-size:11px}
 .exp{font-size:11px;margin:6px 0}
 .tip{font-size:10px}
}
@media(max-height:420px){
 #modal{padding:6px}
 #qr{max-width:130px}
 .sheet{padding:8px}
 .sheet h2{margin-bottom:4px}
 #u{font-size:10px}
 .exp{margin:4px 0;font-size:10px}
 .sheet .row{gap:6px}
}
</style>
<h1>E1<b>▮</b>LAUNCH <span id="hb" class="st">…</span></h1>
<main>
<div class="sec">ENGINE</div>
<div class="cards">
<button class="card" id="bd" type="button"><b>▶ 启动鼓机</b><small>DRUM · 独占声卡</small></button>
<button class="card" id="bs" type="button"><b>▶ 启动 PicoLoop</b><small>SYNTH · 独占声卡</small></button>
</div>
<div class="mode" id="mode">当前引擎：<em>…</em></div>
<div id="msg"></div>
<div class="sec">ACCESS</div>
<div class="row">
<button id="rf" type="button">重新生成访问链接</button>
<a href="/">STAGE</a>
</div>
<div class="tip" id="tokinfo"></div>
<p class="tip">两个引擎互斥：启动一方会先停止另一方。启动成功后弹出二维码，手机扫码直达操作页；同一局域网直接以 IP:18080 打开，无需 token；地址随网络变化，可刷新二维码。</p>
</main>
<div id="modal"><div class="sheet">
<h2>手机扫码打开</h2>
<canvas id="qr" width="37" height="37"></canvas>
<input id="u" readonly>
<div class="exp" id="exp"></div>
<div class="row"><button id="cp" type="button">复制链接</button><button id="rf2" type="button">重新生成</button><button id="cl" type="button">关闭</button></div>
</div></div>
<script>
EOLH
)
        # launch_mode() returns one of these three; keep the JS string literal
        # honest by pinning the set instead of trusting the caller.
        case "$lmode_page" in
            drum|synth|idle) ;;
            *) lmode_page=idle ;;
        esac
        case "$lexp_num" in ''|*[!0-9]*) lexp_num=0 ;; esac
        lscript=$(printf "var MODE='%s', EXP=%s;" "$lmode_page" "$lexp_num")
        lrest=$(cat <<'EOLR'
function el(id){return document.getElementById(id)}
function setMsg(t){el('msg').textContent=t||''}
function hbText(on){
  var t=on?'working…':(MODE==='drum'?'DRUM running':(MODE==='synth'?'SYNTH running':'idle'));
  el('hb').textContent=t;
  el('hb').className='st'+((on||MODE!=='idle')?' on':'');
  el('mode').innerHTML='当前引擎：<em>'+MODE+'</em>';
}
function busy(on){
  el('bd').disabled=on;el('bs').disabled=on;el('rf').disabled=on;el('rf2').disabled=on;
  hbText(on);
}
function fmtExp(e){
  if(!e)return '局域网直达 · 无需 token';
  var left=Math.round((e*1000-Date.now())/60000);
  if(left<0)left=0;
  return '到期：'+new Date(e*1000).toLocaleString()+'（剩余约 '+left+' 分钟）';
}
function drawQr(txt){
  var a=txt.split(/\s+/).filter(function(x){return x.length>0});
  if(a[0]!=='P1')throw new Error('bad_qr');
  var w=parseInt(a[1],10),h=parseInt(a[2],10);
  if(!(w>0&&h>0))throw new Error('bad_qr');
  var c=el('qr');c.width=w;c.height=h;
  var x=c.getContext('2d');
  x.fillStyle='#ffffff';x.fillRect(0,0,w,h);x.fillStyle='#000000';
  for(var i=0;i<w*h;i++)if(a[3+i]==='1')x.fillRect(i%w,Math.floor(i/w),1,1);
  c.style.display='block';
}
function loadQr(mode){
  return fetch('/api/launch/qr?mode='+mode+'&t='+Date.now(),{cache:'no-store'})
    .then(function(r){if(!r.ok)throw new Error('qr'+r.status);return r.text()})
    .then(drawQr);
}
function errText(c){
  var m={busy:'另一个启动操作正在进行，请稍后重试',
    drum_start_failed:'鼓机启动失败，请查看设备日志',
    synth_start_failed:'合成器启动失败，请查看设备日志',
    bad_mode:'参数错误',bad_action:'参数错误',
    no_engine:'当前没有运行中的引擎，请先启动',
    bad_origin_or_request:'控制请求被拒绝，请从设备直达地址重开页面'};
  return m[c]||('操作失败：'+c);
}
function postq(action,mode){
  var body='action='+action+(mode?'&mode='+mode:'');
  return fetch('/api/launch',{method:'POST',headers:{'X-E1-Request':'1'},body:body,cache:'no-store'})
    .then(function(r){return r.json().then(function(j){j._status=r.status;return j})});
}
function openModal(j){
  el('u').value=j.url||'';
  el('exp').textContent=fmtExp(j.exp);
  el('modal').className='on';
  el('qr').style.display='none';
  loadQr(j.mode).catch(function(){setMsg('二维码生成失败，可直接复制链接')});
}
function go(mode){
  busy(true);setMsg('启动中…（切换引擎约需 3–5 秒）');
  postq('start',mode).then(function(j){
    if(!j.ok)throw new Error(j.error||('HTTP '+j._status));
    MODE=j.mode;EXP=j.exp;busy(false);setMsg('');openModal(j);
  }).catch(function(e){busy(false);setMsg(errText(e.message))});
}
function refresh(){
  if(MODE==='idle'){setMsg('请先启动一个引擎');return}
  busy(true);setMsg('正在重新生成链接…');
  postq('refresh',MODE).then(function(j){
    if(!j.ok)throw new Error(j.error||('HTTP '+j._status));
    MODE=j.mode;EXP=j.exp;busy(false);setMsg('');openModal(j);
  }).catch(function(e){busy(false);setMsg(errText(e.message))});
}
el('bd').onclick=function(){go('drum')};
el('bs').onclick=function(){go('synth')};
el('rf').onclick=refresh;
el('rf2').onclick=refresh;
el('cl').onclick=function(){el('modal').className=''};
el('cp').onclick=function(){
  var u=el('u');u.focus();u.select();
  try{document.execCommand('copy');setMsg('链接已复制')}catch(e){setMsg('请长按链接手动复制')}
};
el('tokinfo').textContent='局域网直达 · IP:18080 · 无需 token';
busy(false);
if(MODE!=='idle')setMsg('当前运行：'+MODE+'。启动另一引擎会自动停止当前引擎。');
</script>
EOLR
)
        # Joined with plain newlines: command substitution strips the trailing one
        # from each part, so the byte layout matches the single here-doc that was
        # here before (tests.test_e1web pins the MODE/EXP line).
        body="$lhead
$lscript
$lrest"
        reply '200' 'text/html; charset=utf-8' "$body"
        ;;
    /api/launch)
        lq="$body_in&$query"
        laction=$(printf '%s' "$lq" | tr '&' '\n' | sed -n 's/^action=//p' | head -1 | tr -d '\r')
        lmode=$(printf '%s' "$lq" | tr '&' '\n' | sed -n 's/^mode=//p' | head -1 | tr -d '\r')
        [ -n "$laction" ] || laction=start
        case "$lmode" in drum|synth) ;; *) lmode= ;; esac
        launch_lock || { reply '409' 'application/json; charset=utf-8' '{"ok":false,"error":"busy"}'; exit 0; }
        trap launch_unlock EXIT HUP INT TERM
        changed=false
        # Fail before the engine starts when there is no address to hand out:
        # drumd takes the sound card, and a 503 after the start would leave it
        # running with no QR to connect to.  Stop does not need an address.
        case "$laction" in
            start|refresh)
                lpre=$(wait_launch_ip)
                if [ -z "$lpre" ]; then
                    net_note launch
                    reply '503' 'application/json; charset=utf-8' \
                        "$(printf '{"ok":false,"error":"no_lan_ip","detail":"%s"}' "$(net_detail '')")"
                    exit 0
                fi
                ;;
        esac
        case "$laction" in
            start)
                # RemoteFM1 owns the BLE-MIDI FIFO; free it before starting an engine.
                [ -x "$BASE/remotefmctl.sh" ] && sh "$BASE/remotefmctl.sh" stop >/dev/null 2>&1 || :
                case "$lmode" in
                    drum)
                        if launch_drum_pid >/dev/null; then
                            : # LAN entry needs no token
                        else
                            launch_save_kit
                            if [ -f "$BASE/drum-kit.last" ]; then
                                k=$(cat "$BASE/drum-kit.last" 2>/dev/null || :)
                                if [ -n "$k" ] && [ -d "$DRUM_DIR/samples/$k" ]; then
                                    E1_DRUM_KIT=$k
                                    export E1_DRUM_KIT
                                fi
                            fi
                            if ! sh "$BASE/start-drum.sh" >/dev/null 2>"$BASE/launch.err"; then
                                reply '500' 'application/json; charset=utf-8' '{"ok":false,"error":"drum_start_failed"}'
                                exit 0
                            fi
                            if ! launch_drum_pid >/dev/null; then
                                reply '500' 'application/json; charset=utf-8' '{"ok":false,"error":"drum_start_failed"}'
                                exit 0
                            fi
                            changed=true
                        fi
                        rmode=drum
                        ;;
                    synth)
                        if launch_pid_valid "$BASE/picoloop.pid" 'picoloop_e1_headless' \
                            && ! launch_drum_pid >/dev/null; then
                            : # LAN entry needs no token
                        else
                            if launch_drum_pid >/dev/null; then
                                launch_save_kit
                                sh "$BASE/stop-drum.sh" >/dev/null 2>&1 || :
                            fi
                            if ! sh "$BASE/control.sh" start >/dev/null 2>"$BASE/launch.err"; then
                                reply '500' 'application/json; charset=utf-8' '{"ok":false,"error":"synth_start_failed"}'
                                exit 0
                            fi
                            if ! launch_pid_valid "$BASE/picoloop.pid" 'picoloop_e1_headless'; then
                                reply '500' 'application/json; charset=utf-8' '{"ok":false,"error":"synth_start_failed"}'
                                exit 0
                            fi
                            : # LAN entry needs no token
                            changed=true
                        fi
                        rmode=synth
                        ;;
                    *)
                        reply '400' 'application/json; charset=utf-8' '{"ok":false,"error":"bad_mode"}'
                        exit 0
                        ;;
                esac
                ;;
            refresh)
                rmode=$lmode
                [ -n "$rmode" ] || rmode=$(launch_mode)
                if [ "$rmode" = idle ]; then
                    reply '409' 'application/json; charset=utf-8' '{"ok":false,"error":"no_engine"}'
                    exit 0
                fi
                rmode=$(launch_mode)
                [ "$rmode" != idle ] || { reply '409' 'application/json' '{"ok":false,"error":"no_engine"}'; exit 0; }
                ;;
            stop)
                stop_rc=0
                case "$lmode" in
                    drum)
                        if launch_drum_pid >/dev/null; then
                            launch_save_kit
                            sh "$BASE/stop-drum.sh" >/dev/null 2>&1 || stop_rc=$?
                            changed=true
                        fi
                        ;;
                    synth)
                        if launch_pid_valid "$BASE/picoloop.pid" 'picoloop_e1_headless'; then
                            sh "$BASE/control.sh" stop >/dev/null 2>&1 || stop_rc=$?
                            changed=true
                        fi
                        ;;
                    *)
                        reply '400' 'application/json; charset=utf-8' '{"ok":false,"error":"bad_mode"}'
                        exit 0
                        ;;
                esac
                li=0
                while [ "$stop_rc" -eq 0 ] && [ "$(launch_mode)" != idle ] && [ "$li" -lt 5 ]; do
                    sleep 1
                    li=$((li+1))
                done
                lrmode=$(launch_mode)
                lnow=$(date +%s)
                if [ "$stop_rc" -ne 0 ] || [ "$lrmode" != idle ]; then
                    reply '500' 'application/json; charset=utf-8' \
                        "$(printf '{"ok":false,"error":"stop_failed","mode":"%s","changed":%s,"now":%s}' \
                            "$lrmode" "$changed" "$lnow")"
                    exit 0
                fi
                reply '200' 'application/json; charset=utf-8' \
                    "$(printf '{"ok":true,"action":"stop","mode":"%s","changed":%s,"now":%s}' \
                        "$lrmode" "$changed" "$lnow")"
                exit 0
                ;;
            *)
                reply '400' 'application/json; charset=utf-8' '{"ok":false,"error":"bad_action"}'
                exit 0
                ;;
        esac
        le=0
        lurl=$(launch_url)
        [ -n "$lurl" ] || { net_note launch
            reply '503' 'application/json; charset=utf-8' \
                "$(printf '{"ok":false,"error":"no_lan_ip","detail":"%s"}' "$(net_detail '')")"
            exit 0; }
        lnow=$(date +%s)
        reply '200' 'application/json; charset=utf-8' \
            "$(printf '{"ok":true,"mode":"%s","changed":%s,"url":"%s","exp":%s,"now":%s}' \
                "$rmode" "$changed" "$(json_escape "$lurl")" "$le" "$lnow")"
        ;;
    /api/launch/qr)
        qmode=$(printf '%s' "$query" | tr '&' '\n' | sed -n 's/^mode=//p' | head -1 | tr -d '\r')
        case "$qmode" in drum|synth) ;; *) reply '400' 'application/json; charset=utf-8' '{"error":"bad_mode"}'; exit 0 ;; esac
        [ "$(launch_mode)" = "$qmode" ] || { reply '409' 'application/json' '{"error":"no_engine"}'; exit 0; }
        qurl=$(launch_url)
        [ -n "$qurl" ] || { net_note qr
            reply '503' 'application/json; charset=utf-8' \
                "$(printf '{"error":"no_lan_ip","detail":"%s"}' "$(net_detail '')")"
            exit 0; }
        qtmp="/tmp/e1qr.$$.pbm"
        if "$DRUM_DIR/e1qr" -b 1 -o "$qtmp" "$qurl" >/dev/null 2>&1 && [ -s "$qtmp" ]; then
            qbody=$(cat "$qtmp")
            rm -f "$qtmp"
            reply '200' 'image/x-portable-bitmap' "$qbody"
        else
            rm -f "$qtmp"
            reply '500' 'application/json; charset=utf-8' '{"error":"qr_failed"}'
        fi
        ;;
    /api/radio)
        # GET = snapshot, POST = wifi_on|bt_on (already validated above).
        # radio_json prints the HTTP reply itself.
        radio_json
        ;;
    /api/ftp)
        # GET = status, POST action=start|stop.  ftpctl.sh owns the process
        # (busybox tcpsvd + ftpd, LAN address only, anonymous read-write) and
        # prints key=value lines; this maps them to JSON for the launcher.
        faction=$(printf '%s' "$body_in&$query" | tr '&' '\n' | sed -n 's/^action=//p' | head -1 | tr -d '\r')
        case "$faction" in start|stop) ;; *) faction=status ;; esac
        # Start needs a bindable LAN address; give DHCP the same short grace
        # period as launch.  Status/stop never wait.
        case "$faction" in
            start) fip=$(wait_launch_ip) ;;
            *)     fip=$(launch_ip) ;;
        esac
        fstat=0
        fout=$(sh "$BASE/ftpctl.sh" "$faction" "$fip" 2>&1) || fstat=$?
        fget() { printf '%s\n' "$fout" | sed -n "s/^$1=//p" | head -1 | tr -d '\r'; }
        frun=false
        [ "$(fget running)" = 1 ] && frun=true
        fport=$(fget port)
        case "$fport" in ''|*[!0-9]*) fport=0 ;; esac
        fpid=$(fget pid)
        case "$fpid" in ''|*[!0-9]*) fpid=0 ;; esac
        fhost=$(fget host)
        froot=$(fget root)
        [ -n "$froot" ] || froot=$DRUM_DIR/samples
        furl=$(fget url)
        [ "$frun" = true ] || furl=
        frw=1
        [ "$(fget readwrite)" = 0 ] && frw=0
        freleased=$(fget released)
        case "$freleased" in 0|1) ;; *) freleased=0 ;; esac
        ferr=$(fget error)
        fdet=
        case "$ferr" in
            no_lan_ip) net_note ftp; fdet=$(net_detail '') ;;
            bad_host) net_note ftp ;;
        esac
        fok=true
        if [ "$fstat" -ne 0 ]; then
            fok=false
            [ -n "$ferr" ] || ferr=ftp_failed
        fi
        reply '200' 'application/json; charset=utf-8' \
            "$(printf '{"ok":%s,"running":%s,"host":"%s","port":%s,"pid":%s,"url":"%s","root":"%s","readwrite":%s,"released":%s,"error":"%s","detail":"%s","activity":%s}' \
                "$fok" "$frun" "$(json_escape "$fhost")" "$fport" "$fpid" \
                "$(json_escape "$furl")" "$(json_escape "$froot")" "$frw" "$freleased" \
                "$(json_escape "$ferr")" "$fdet" "$(activity_now)")"
        ;;
    /api/ap)
        # GET = status, POST action=start|stop.  apctl.sh drives p2p0 AP via
        # tools/ap-start.sh / ap-stop.sh; passphrase never enters this JSON.
        aaction=$(printf '%s' "$body_in&$query" | tr '&' '\n' | sed -n 's/^action=//p' | head -1 | tr -d '\r')
        case "$aaction" in start|stop) ;; *) aaction=status ;; esac
        astat=0
        aout=$(sh "$BASE/apctl.sh" "$aaction" 2>&1) || astat=$?
        aget() { printf '%s\n' "$aout" | sed -n "s/^$1=//p" | head -1 | tr -d '\r'; }
        arun=false
        [ "$(aget running)" = 1 ] && arun=true
        aerr=$(aget error)
        aport=$(aget port)
        case "$aport" in ''|*[!0-9]*) aport=18080 ;; esac
        acli=$(aget clients)
        case "$acli" in ''|*[!0-9]*) acli=0 ;; esac
        aok=true
        if [ "$astat" -ne 0 ]; then
            aok=false
            [ -n "$aerr" ] || aerr=ap_failed
        fi
        reply '200' 'application/json; charset=utf-8' \
            "$(printf '{"ok":%s,"running":%s,"ssid":"%s","ip":"%s","port":%s,"url":"%s","clients":%s,"error":"%s","activity":%s}' \
                "$aok" "$arun" "$(json_escape "$(aget ssid)")" "$(json_escape "$(aget ip)")" \
                "$aport" "$(json_escape "$(aget url)")" "$acli" "$(json_escape "$aerr")" "$(activity_now)")"
        ;;
    /api/reader)
        # GET = status, POST action=start|stop.  readerctl.sh owns a separate
        # e1rs instance (static epub+md reader, port 18095, LAN-open read-only)
        # and prints key=value lines; this maps them to JSON for the launcher.
        raction=$(printf '%s' "$body_in&$query" | tr '&' '\n' | sed -n 's/^action=//p' | head -1 | tr -d '\r')
        case "$raction" in start|stop) ;; *) raction=status ;; esac
        case "$raction" in
            start) rip=$(wait_launch_ip) ;;
            *)     rip=$(launch_ip) ;;
        esac
        rstat=0
        rout=$(sh "$BASE/readerctl.sh" "$raction" "$rip" 2>&1) || rstat=$?
        rget() { printf '%s\n' "$rout" | sed -n "s/^$1=//p" | head -1 | tr -d '\r'; }
        rrun=false
        [ "$(rget running)" = 1 ] && rrun=true
        rport=$(rget port)
        case "$rport" in ''|*[!0-9]*) rport=0 ;; esac
        rpid=$(rget pid)
        case "$rpid" in ''|*[!0-9]*) rpid=0 ;; esac
        rhost=$(rget host)
        rroot=$(rget root)
        rurl=$(rget url)
        [ "$rrun" = true ] || rurl=
        rreleased=$(rget released)
        case "$rreleased" in 0|1) ;; *) rreleased=0 ;; esac
        rerr=$(rget error)
        rdet=
        case "$rerr" in
            no_lan_ip) net_note reader; rdet=$(net_detail '') ;;
            bad_host) net_note reader ;;
        esac
        rok=true
        if [ "$rstat" -ne 0 ]; then
            rok=false
            [ -n "$rerr" ] || rerr=reader_failed
        fi
        reply '200' 'application/json; charset=utf-8' \
            "$(printf '{"ok":%s,"running":%s,"host":"%s","port":%s,"pid":%s,"url":"%s","root":"%s","released":%s,"error":"%s","detail":"%s","activity":%s}' \
                "$rok" "$rrun" "$(json_escape "$rhost")" "$rport" "$rpid" \
                "$(json_escape "$rurl")" "$(json_escape "$rroot")" "$rreleased" \
                "$(json_escape "$rerr")" "$rdet" "$(activity_now)")"
        ;;
    /api/webdav)
        # GET = status, POST action=start|stop.  webdavctl.sh owns e1webd
        # (fixed port 18096, LAN address only, anonymous read-write WebDAV)
        # and prints key=value lines; this maps them to JSON for the launcher.
        waction=$(printf '%s' "$body_in&$query" | tr '&' '\n' | sed -n 's/^action=//p' | head -1 | tr -d '\r')
        case "$waction" in start|stop) ;; *) waction=status ;; esac
        case "$waction" in
            start) wip=$(wait_launch_ip) ;;
            *)     wip=$(launch_ip) ;;
        esac
        wstat=0
        wout=$(sh "$BASE/webdavctl.sh" "$waction" "$wip" 2>&1) || wstat=$?
        wdav_get() { printf '%s\n' "$wout" | sed -n "s/^$1=//p" | head -1 | tr -d '\r'; }
        wrun=false
        [ "$(wdav_get running)" = 1 ] && wrun=true
        wport=$(wdav_get port)
        case "$wport" in ''|*[!0-9]*) wport=0 ;; esac
        wpid=$(wdav_get pid)
        case "$wpid" in ''|*[!0-9]*) wpid=0 ;; esac
        whost=$(wdav_get host)
        wroot=$(wdav_get root)
        wurl=$(wdav_get url)
        [ "$wrun" = true ] || wurl=
        wrw=1
        [ "$(wdav_get readwrite)" = 0 ] && wrw=0
        wreleased=$(wdav_get released)
        case "$wreleased" in 0|1) ;; *) wreleased=0 ;; esac
        werr=$(wdav_get error)
        wdet=
        case "$werr" in
            no_lan_ip) net_note webdav; wdet=$(net_detail '') ;;
            bad_host) net_note webdav ;;
        esac
        wok=true
        if [ "$wstat" -ne 0 ]; then
            wok=false
            [ -n "$werr" ] || werr=webdav_failed
        fi
        reply '200' 'application/json; charset=utf-8' \
            "$(printf '{"ok":%s,"running":%s,"host":"%s","port":%s,"pid":%s,"url":"%s","root":"%s","readwrite":%s,"released":%s,"error":"%s","detail":"%s","activity":%s}' \
                "$wok" "$wrun" "$(json_escape "$whost")" "$wport" "$wpid" \
                "$(json_escape "$wurl")" "$(json_escape "$wroot")" "$wrw" "$wreleased" \
                "$(json_escape "$werr")" "$wdet" "$(activity_now)")"
        ;;
    /api/vmpc)
        # GET = status, POST action=start|stop|volup|voldown|volume[&value=N].
        # vmpcctl.sh owns vmpc-headless (a local ALSA audio engine, no LAN port)
        # and prints key=value lines; this maps them to JSON for the launcher.
        # volup/voldown/volume adjust the engine's OWN output gain (isolated from
        # the system mixer) and only act while VMPC is running.  No LAN-IP grace:
        # audio does not depend on the network.
        vaction=$(printf '%s' "$body_in&$query" | tr '&' '\n' | sed -n 's/^action=//p' | head -1 | tr -d '\r')
        vvalue=$(printf '%s' "$body_in&$query" | tr '&' '\n' | sed -n 's/^value=//p' | head -1 | tr -d '\r')
        case "$vaction" in start|stop|volup|voldown|volume) ;; *) vaction=status ;; esac
        vstat=0
        if [ "$vaction" = volume ]; then
            case "$vvalue" in ''|*[!0-9]*) vvalue=100 ;; esac
            vout=$(sh "$BASE/vmpcctl.sh" volume "$vvalue" 2>&1) || vstat=$?
        else
            vout=$(sh "$BASE/vmpcctl.sh" "$vaction" 2>&1) || vstat=$?
        fi
        vmget() { printf '%s\n' "$vout" | sed -n "s/^$1=//p" | head -1 | tr -d '\r'; }
        vrun=false
        [ "$(vmget running)" = 1 ] && vrun=true
        vpid=$(vmget pid)
        case "$vpid" in ''|*[!0-9]*) vpid=0 ;; esac
        valsa=$(vmget alsa)
        vroot=$(vmget root)
        vreleased=$(vmget released)
        case "$vreleased" in 0|1) ;; *) vreleased=0 ;; esac
        vgain=$(vmget gain)
        case "$vgain" in ''|*[!0-9]*) vgain=100 ;; esac
        verr=$(vmget error)
        vok=true
        if [ "$vstat" -ne 0 ]; then
            vok=false
            [ -n "$verr" ] || verr=vmpc_failed
        fi
        reply '200' 'application/json; charset=utf-8' \
            "$(printf '{"ok":%s,"running":%s,"pid":%s,"alsa":"%s","root":"%s","released":%s,"gain":%s,"error":"%s","activity":%s}' \
                "$vok" "$vrun" "$vpid" "$(json_escape "$valsa")" "$(json_escape "$vroot")" \
                "$vreleased" "$vgain" "$(json_escape "$verr")" "$(activity_now)")"
        ;;
    /api/padwolf)
        # GET = status, POST action=start|stop.  e1-padwolfctl.sh owns the
        # private inetd listener on 18091 (own conf + pidfile, never the system
        # /mnt/sdcard/e1-linux/e1web/inetd.conf) and prints key=value lines.
        # The action output is free text, so the parse always runs against a
        # fresh `status` call: that is what tells the launcher the truth.
        pact=$(printf '%s' "$body_in&$query" | tr '&' '\n' | sed -n 's/^action=//p' | head -1 | tr -d '\r')
        case "$pact" in start|stop) ;; *) pact=status ;; esac
        PCTL=${E1_PADWOLF_ROOT:-/mnt/sdcard/padwolf}/e1-padwolfctl.sh
        pact_stat=0
        pdet=
        if [ ! -f "$PCTL" ]; then
            pact_stat=127
            pdet=no_padwolfctl
        elif [ "$pact" != status ]; then
            pdet=$(sh "$PCTL" "$pact" </dev/null 2>&1) || pact_stat=$?
        fi
        # </dev/null: stdin here is the accepted socket, a child that reads it
        # would swallow the rest of the request.
        pout=$(sh "$PCTL" status </dev/null 2>&1 || :)
        # status prints every key on ONE space-separated line
        # (running=1 pid=N port=… user=… root=… state=…), so a line-anchored
        # "^key=" would only ever see `running`; split on spaces first so the
        # rest of the fields reach the launcher.  tr also normalises newlines.
        pget() { printf '%s\n' "$pout" | tr ' \n' '\n\n' | sed -n "s/^$1=//p" | head -1 | tr -d '\r'; }
        prun=false
        [ "$(pget running)" = 1 ] && prun=true
        ppid=$(pget pid)
        case "$ppid" in ''|*[!0-9]*) ppid=0 ;; esac
        pport=$(pget port)
        case "$pport" in ''|*[!0-9]*) pport=0 ;; esac
        puser=$(pget user)
        proot=$(pget root)
        pstate=$(pget state)
        perr=
        [ "$pact_stat" -eq 0 ] || perr=$(printf '%s' "$pdet" | head -1 | tr -d '\r')
        [ -n "$perr" ] || { [ "$pact_stat" -eq 0 ] || perr=padwolf_failed; }
        [ -n "$perr" ] || perr=$(pget error)
        pok=true
        [ "$pact_stat" -eq 0 ] || pok=false
        reply '200' 'application/json; charset=utf-8' \
            "$(printf '{"ok":%s,"running":%s,"pid":%s,"port":%s,"user":"%s","root":"%s","state":"%s","action":"%s","error":"%s","detail":"%s","activity":%s}' \
                "$pok" "$prun" "$ppid" "$pport" "$(json_escape "$puser")" \
                "$(json_escape "$proot")" "$(json_escape "$pstate")" "$pact" \
                "$(json_escape "$perr")" "$(json_escape "$(printf '%s' "$pdet" | head -1)")" \
                "$(activity_now)")"
        ;;
    /api/shuffle)
        # GET = status, POST action=start|stop.  shufflectl.sh owns e1rs
        # (fixed port 18090, LAN address only, replaceable webroot) and prints
        # key=value lines; this maps them to JSON for the launcher.  The e1web
        # token is passed by file, so it never shows up in a process list.
        saction=$(printf '%s' "$body_in&$query" | tr '&' '\n' | sed -n 's/^action=//p' | head -1 | tr -d '\r')
        case "$saction" in start|stop) ;; *) saction=status ;; esac
        # Start may precede DHCP just like launch/FTP; give it the same grace.
        case "$saction" in
            start) sip=$(wait_launch_ip) ;;
            *)     sip=$(launch_ip) ;;
        esac
        sstat=0
        sout=$(E1_SHUFFLE_TOKEN_FILE="$BASE/token" \
               sh "$BASE/shufflectl.sh" "$saction" "$sip" 2>&1) || sstat=$?
        sget() { printf '%s\n' "$sout" | sed -n "s/^$1=//p" | head -1 | tr -d '\r'; }
        srun=false
        [ "$(sget running)" = 1 ] && srun=true
        sport=$(sget port)
        case "$sport" in ''|*[!0-9]*) sport=0 ;; esac
        spid=$(sget pid)
        case "$spid" in ''|*[!0-9]*) spid=0 ;; esac
        shost=$(sget host)
        sroot=$(sget root)
        surl=$(sget url)
        [ "$srun" = true ] || surl=
        serr=$(sget error)
        sdet=
        case "$serr" in
            no_lan_ip) net_note shuffle; sdet=$(net_detail '') ;;
            bad_host) net_note shuffle ;;
        esac
        sok=true
        if [ "$sstat" -ne 0 ]; then
            sok=false
            [ -n "$serr" ] || serr=shuffle_failed
        fi
        reply '200' 'application/json; charset=utf-8' \
            "$(printf '{"ok":%s,"running":%s,"host":"%s","port":%s,"pid":%s,"url":"%s","root":"%s","error":"%s","detail":"%s","activity":%s}' \
                "$sok" "$srun" "$(json_escape "$shost")" "$sport" "$spid" \
                "$(json_escape "$surl")" "$(json_escape "$sroot")" \
                "$(json_escape "$serr")" "$sdet" "$(activity_now)")"
        ;;
    /api/shuffle/qr)
        # e1qr takes any URL, so it renders the ShuffleDrummer entry as well.
        # The token only appears inside the bitmap; it is never logged here.
        sqhost=$(launch_ip)
        [ -n "$sqhost" ] || { net_note shuffle_qr
            reply '503' 'application/json; charset=utf-8' \
                "$(printf '{"error":"no_lan_ip","detail":"%s"}' "$(net_detail '')")"
            exit 0; }
        sport=$(E1_SHUFFLE_TOKEN_FILE="$BASE/token" sh "$BASE/shufflectl.sh" status 2>/dev/null \
            | sed -n 's/^port=//p' | head -1 | tr -d '\r')
        case "$sport" in ''|*[!0-9]*) sport=18090 ;; esac
        # Mint a one-time ticket for this QR.  The old persistent-token URL is
        # deliberately gone: a copied QR must not stay valid forever.
        tst=0
        tout=$(E1_SHUFFLE_TOKEN_FILE="$BASE/token" sh "$BASE/shufflectl.sh" ticket --reuse 2>&1) || tst=$?
        ticket=$(printf '%s\n' "$tout" | sed -n 's/^ticket=//p' | head -1 | tr -d '\r')
        case "$ticket" in
            ''|*[!0-9a-fA-F]*) reply '500' 'application/json; charset=utf-8' '{"ok":false,"status":"error","error":"ticket_failed"}'; exit 0 ;;
        esac
        squrl="http://$sqhost:$sport/t/$ticket/"
        sqtmp="/tmp/e1qr.$$.pbm"
        if "$DRUM_DIR/e1qr" -b 1 -o "$sqtmp" "$squrl" >/dev/null 2>&1 && [ -s "$sqtmp" ]; then
            sqbody=$(cat "$sqtmp")
            rm -f "$sqtmp"
            reply '200' 'image/x-portable-bitmap' "$sqbody"
        else
            rm -f "$sqtmp"
            reply '500' 'application/json; charset=utf-8' '{"error":"qr_failed"}'
        fi
        ;;
    /api/shuffle/ticket)
        # Control-port minting (POST + csrf).  Same short TTL and single-use
        # consumption as the QR path; the ticket is returned to the caller but
        # never logged.
        thost=$(launch_ip)
        [ -n "$thost" ] || { net_note shuffle_ticket
            reply '503' 'application/json; charset=utf-8' \
                "$(printf '{"ok":false,"error":"no_lan_ip","detail":"%s"}' "$(net_detail '')")"
            exit 0; }
        tport=$(E1_SHUFFLE_TOKEN_FILE="$BASE/token" sh "$BASE/shufflectl.sh" status 2>/dev/null \
            | sed -n 's/^port=//p' | head -1 | tr -d '\r')
        case "$tport" in ''|*[!0-9]*) tport=18090 ;; esac
        ttst=0
        ttout=$(E1_SHUFFLE_TOKEN_FILE="$BASE/token" sh "$BASE/shufflectl.sh" ticket --reuse 2>&1) || ttst=$?
        tticket=$(printf '%s\n' "$ttout" | sed -n 's/^ticket=//p' | head -1 | tr -d '\r')
        texp=$(printf '%s\n' "$ttout" | sed -n 's/^exp=//p' | head -1 | tr -d '\r')
        tttl=$(printf '%s\n' "$ttout" | sed -n 's/^ttl=//p' | head -1 | tr -d '\r')
        case "$tticket" in
            ''|*[!0-9a-fA-F]*) reply '500' 'application/json; charset=utf-8' '{"ok":false,"status":"error","error":"ticket_failed"}'; exit 0 ;;
        esac
        case "$texp" in ''|*[!0-9]*) texp=0 ;; esac
        case "$tttl" in ''|*[!0-9]*) tttl=300 ;; esac
        turl="http://$thost:$tport/t/$tticket/"
        reply '200' 'application/json; charset=utf-8' \
            "$(printf '{"ok":true,"ticket":"%s","exp":%s,"ttl":%s,"url":"%s"}' \
                "$tticket" "$texp" "$tttl" "$(json_escape "$turl")")"
        ;;
    /api/bt/devices)
        [ "$method" = GET ] || { reply '405' 'text/plain' 'method not allowed'; exit 0; }
        reply '200' 'application/json; charset=utf-8' "$(bt_devices_json)"
        ;;
    /api/bt)
        bt_action=
        if [ "$method" = POST ]; then
            bt_action=$(printf '%s' "$body_in" | tr '&' '\n' | sed -n 's/^action=//p' | head -1)
            case "$bt_action" in scan|connect|disconnect|trust|untrust) ;;
                *) reply '400' 'application/json' '{"ok":false,"error":"bad_action"}'; exit 0 ;;
            esac
            bt_lock || { reply '409' 'application/json' '{"ok":false,"error":"bt_busy"}'; exit 0; }
            trap bt_unlock EXIT HUP INT TERM
        fi
        # drum.html sends encodeURIComponent(mac); without decoding the
        # colons stay %3A and every connect failed with {"error":"bad_mac"}
        # (the page showed it as "连接失败（HTTP 400）").
        bt_mac_req=$(printf '%s' "$body_in" | tr '&' '\n' | sed -n 's/^mac=//p' | head -1 \
                     | tr -d '\r' | sed 's/%3[aA]/:/g; s/%2[dD]/-/g')
        # Native SogouE1 owns the BT stack in normal boots; in launcher mode
        # hci0 and bluetoothd are missing, which made every scan a silent
        # no-op.  Bring the same stack up on demand (idempotent, no config
        # writes) before acting on scan/connect/trust.
        if [ -n "$bt_action" ] && { [ ! -e /sys/class/bluetooth/hci0 ] || ! pidof bluetoothd >/dev/null 2>&1; }; then
            [ -x "$BASE/bt-up.sh" ] && sh "$BASE/bt-up.sh" </dev/null >/dev/null 2>&1 || :
        fi
        if [ -n "$bt_mac_req" ]; then
            is_mac "$bt_mac_req" || { reply '400' 'application/json; charset=utf-8' '{"error":"bad_mac"}'; exit 0; }
        else
            bt_mac_req=$(bt_current_mac)
        fi
        case "$bt_action" in
            scan)
                bt_secs=$(printf '%s' "$body_in" | tr '&' '\n' | sed -n 's/^seconds=//p' | head -1 | tr -d '\r')
                case "$bt_secs" in ''|*[!0-9]*) bt_secs=$BT_SCAN_SECONDS ;; esac
                [ "$bt_secs" -ge 3 ] 2>/dev/null || bt_secs=3
                [ "$bt_secs" -le 30 ] 2>/dev/null || bt_secs=30
                if [ ! -e /sys/class/bluetooth/hci0 ]; then
                    reply '503' 'application/json; charset=utf-8' \
                        '{"ok":false,"error":"bt_off","detail":"no_hci0_after_bt_up"}'
                    exit 0
                fi
                bt_scan_start "$bt_secs"
                sleep 1
                if bt_scanning; then
                    reply '200' 'application/json; charset=utf-8' \
                        "$(printf '{"ok":true,"action":"scan","seconds":%s}' "$bt_secs")"
                else
                    # JSON strings must not contain raw control bytes; strip
                    # them as well as quotes/backslashes before embedding.
                    bd=$(sed -n '1p' "$BT_SCAN_LOG" 2>/dev/null \
                         | sed -e "s/[[:cntrl:]]/ /g" -e 's/["\\]/ /g' -e "s/'/ /g" \
                         | cut -c1-120)
                    [ -n "$bd" ] || bd=scan_exited_immediately
                    reply '503' 'application/json; charset=utf-8' \
                        "$(printf '{"ok":false,"error":"bt_scan_failed","detail":"%s"}' "$bd")"
                fi
                ;;
            connect|disconnect|trust|untrust)
                bt_scanning && { reply '409' 'application/json' '{"ok":false,"error":"scan_active"}'; exit 0; }
                case "$bt_action" in connect|disconnect) : > "$BASE/bt-paused" ;; esac
                if bt_ctl "$bt_action" "$bt_mac_req"; then
                    rm -f "$BASE/bt-last-error"
                    if [ "$bt_action" = connect ]; then
                        bt_save_device "$bt_mac_req"
                        rm -f "$BASE/bt-paused"
                    fi
                    reply '200' 'application/json; charset=utf-8' \
                        "$(printf '{"ok":true,"action":"%s","mac":"%s","verified":true}' "$bt_action" "$bt_mac_req")"
                else
                    printf '%s failed for %s\n' "$bt_action" "$bt_mac_req" > "$BASE/bt-last-error"
                    # A failed connect must not leave the bridge paused forever.
                    # bt-paused only exists to keep the bridge quiet while the
                    # operation runs; leaving it set after a 503 disabled MIDI
                    # input until some later successful connect removed it.
                    # disconnect keeps the marker: the user asked to stay off.
                    if [ "$bt_action" = connect ]; then
                        rm -f "$BASE/bt-paused"
                    fi
                    reply '503' 'application/json; charset=utf-8' \
                        "$(printf '{"ok":false,"error":"bt_action_failed","action":"%s","mac":"%s"}' "$bt_action" "$bt_mac_req")"
                fi
                ;;
            *)
                reply '200' 'application/json; charset=utf-8' "$(bt_status_json)"
                ;;
        esac
        ;;
    /api/presets)
        if [ "$method" = GET ]; then
            slot=$(printf '%s' "$query" | tr '&' '\n' | sed -n 's/^slot=//p' | head -1 || :)
            if [ -n "$slot" ]; then
                case "$slot" in
                    [0-7])
                        f="$BASE/presets/preset$slot.conf"
                        if [ -f "$f" ]; then
                            reply '200' 'text/plain; charset=utf-8' "$(cat "$f")"
                        else
                            reply '404' 'text/plain' 'no preset'
                        fi
                        ;;
                    *) reply '400' 'text/plain' 'bad slot' ;;
                esac
            else
                body='['
                first=1
                for f in "$PRESET_DIR"/*.conf; do
                    [ -f "$f" ] || continue
                    base=${f##*/}
                    case "$base" in preset[0-7].conf) ;; *) continue ;; esac
                    slot=${base#preset}
                    slot=${slot%.conf}
                    pname=$(sed -n 's/^#[[:space:]]*name=//p' "$f" | head -1 || :)
                    [ -n "$pname" ] || pname=$base
                    [ "$first" -eq 1 ] || body="$body,"
                    body="$body$(printf '{"slot":%s,"name":"%s"}' "$slot" "$(json_escape "$pname")")"
                    first=0
                done
                body="$body]"
                reply '200' 'application/json; charset=utf-8' "$body"
            fi
        else
            slot=$(printf '%s' "$query" | tr '&' '\n' | sed -n 's/^slot=//p' | head -1 || :)
            pname=$(printf '%s' "$query" | tr '&' '\n' | sed -n 's/^name=//p' | head -1 || :)
            case "$slot" in [0-7]) ;; *) reply '400' 'application/json' '{"error":"bad_slot"}'; exit 0 ;; esac
            safe_name "$pname" || { reply '400' 'application/json' '{"error":"bad_name"}'; exit 0; }
            src="$PRESET_DIR/$pname.conf"
            [ -f "$src" ] || { reply '404' 'application/json' '{"error":"no_preset"}'; exit 0; }
            mkdir -p "$BASE/presets"
            tmp="$BASE/presets/preset$slot.conf.$$"
            cp "$src" "$tmp"
            mv "$tmp" "$BASE/presets/preset$slot.conf"
            cp "$BASE/presets/preset$slot.conf" "/tmp/e1-preset$slot.conf"
            reply '200' 'application/json; charset=utf-8' \
                "$(printf '{"ok":true,"slot":%s,"name":"%s"}' "$slot" "$(json_escape "$pname")")"
        fi
        ;;
    /drum)
        if [ -f "$BASE/drum.html" ]; then
            body=$(cat "$BASE/drum.html")
        else
            body='<!doctype html><meta charset="utf-8"><h1>drum.html missing</h1>'
        fi
        reply '200' 'text/html; charset=utf-8' "$body"
        ;;
    /api/drum/state)
        # Ask drumd for a fresh snapshot before reading.  peak means "max
        # since the previous write", so reading the file alone can miss a
        # hit that landed after the last state write.
        if ! launch_drum_pid >/dev/null; then
            reply '200' 'application/json' '{"running":0,"events":[]}'
            exit 0
        fi
        fifo_send "$DRUM_CMD_FIFO" state || { reply '503' 'application/json' '{"ok":false,"error":"drum_command_unavailable"}'; exit 0; }
        sleep 0.05
        if [ -f "$DRUM_STATE_FILE" ]; then
            reply '200' 'application/json; charset=utf-8' "$(cat "$DRUM_STATE_FILE")"
        else
            reply '200' 'application/json; charset=utf-8' '{"running":0,"events":[]}'
        fi
        ;;
    /api/drum/files)
        # Directory browser for the per-pad sound editor.  Read-only; the
        # e1web directory (it holds the control token) is never listed.
        upath=$(printf '%s' "$query" | tr '&' '\n' | sed -n 's/^path=//p' | head -1 || :)
        upath=$(printf '%b' "$(printf '%s' "$upath" | sed 's/+/ /g; s/%/\\x/g')")
        case "$upath" in
            '') upath=/mnt/sdcard ;;
            /*) ;;
            *) reply '400' 'application/json; charset=utf-8' '{"error":"bad_path"}'; exit 0 ;;
        esac
        case "$upath" in
            *..*)
                reply '400' 'application/json; charset=utf-8' '{"error":"bad_path"}'; exit 0 ;;
        esac
        # Normalize before the deny check: "//" and a trailing "/" resolve to
        # the same directory but do not match the literal prefix patterns.
        upath=$(printf '%s' "$upath" | sed 's://*:/:g; s:/$::')
        [ -n "$upath" ] || upath=/
        case "$upath" in
            /mnt/sdcard/e1-linux/e1web|/mnt/sdcard/e1-linux/e1web/*)
                reply '403' 'application/json; charset=utf-8' '{"error":"forbidden"}'; exit 0 ;;
        esac
        [ -d "$upath" ] || { reply '404' 'application/json; charset=utf-8' '{"error":"no_dir"}'; exit 0; }
        parent=
        [ "$upath" = / ] || parent=$(dirname "$upath")
        dirs=
        files=
        n=0
        for f in "$upath"/* "$upath"/.[!.]*; do
            [ -e "$f" ] || continue
            n=$((n + 1))
            [ "$n" -le 240 ] || break
            bn=${f##*/}
            je=$(json_escape "$f")
            if [ -d "$f" ]; then
                dirs="$dirs${dirs:+,}\"$je\""
            else
                case "$bn" in
                    *.wav|*.WAV|*.mp3|*.MP3|*.ogg|*.OGG|*.flac|*.FLAC|*.aif|*.AIF|*.aiff|*.AIFF)
                        files="$files${files:+,}\"$je\"" ;;
                esac
            fi
        done
        reply '200' 'application/json; charset=utf-8' \
            "{\"path\":\"$(json_escape "$upath")\",\"parent\":\"$(json_escape "$parent")\",\"dirs\":[$dirs],\"files\":[$files]}"
        ;;
    /api/layout)
        # User pad-layout presets (drum page "Pad Layout" area).  Stored on
        # the SD card so a drumd/launcher restart does not lose them.  The
        # page restores the active VISUAL layout only on open; it never
        # auto-applies a preset's map/kit (that defect wiped user mappings).
        # Applying a preset is an explicit, backed-up, read-back operation.
        # All errors are explicit.
        mkdir -p "$LAYOUT_DIR" 2>/dev/null || :
        if [ "$method" = GET ]; then
            lget_id=$(printf '%s' "$query" | tr '&' '\n' | sed -n 's/^id=//p' | head -1 | tr -d '\r')
            if [ -n "$lget_id" ]; then
                layout_id_ok "$lget_id" || { reply '400' 'application/json; charset=utf-8' '{"ok":false,"error":"bad_id"}'; exit 0; }
                lf="$LAYOUT_DIR/$lget_id.conf"
                [ -f "$lf" ] || { reply '404' 'application/json; charset=utf-8' '{"ok":false,"error":"no_preset"}'; exit 0; }
                reply '200' 'application/json; charset=utf-8' "$(layout_preset_json "$lf")"
                exit 0
            fi
            llist=
            for lf in "$LAYOUT_DIR"/p*.conf; do
                [ -f "$lf" ] || continue
                lb=$(basename "$lf" .conf)
                layout_id_ok "$lb" || continue
                llist="$llist${llist:+,}$(layout_preset_json "$lf")"
            done
            lact=null
            [ -f "$LAYOUT_ACTIVE" ] && lact=$(layout_preset_json "$LAYOUT_ACTIVE")
            reply '200' 'application/json; charset=utf-8' \
                "{\"ok\":true,\"active\":$lact,\"presets\":[$llist]}"
            exit 0
        fi

        lfld() { printf '%s' "$body_in" | tr '&' '\n' | sed -n "s/^$1=//p" | head -1 | tr -d '\r'; }
        lact=$(lfld action)
        lid=$(lfld id)
        case "$lact" in
            save)
                lname=$(lfld name)
                llayout=$(lfld layout)
                lkit=$(lfld kit)
                lmap=$(lfld map)
                [ -n "$lname" ] && layout_enc_ok "$lname" \
                    || { reply '400' 'application/json; charset=utf-8' '{"ok":false,"error":"bad_name"}'; exit 0; }
                layout_valid "$llayout" \
                    || { reply '400' 'application/json; charset=utf-8' '{"ok":false,"error":"bad_layout"}'; exit 0; }
                [ -n "$lmap" ] || { reply '422' 'application/json' '{"ok":false,"error":"missing_map_snapshot"}'; exit 0; }
                layout_map_ok "$lmap" \
                    || { reply '400' 'application/json; charset=utf-8' '{"ok":false,"error":"bad_map"}'; exit 0; }
                # Reject an all-empty snapshot: saving a blank map is the
                # defect that wiped user mappings. Require >=1 bound pad.
                lm_nonempty=$(printf '%s' "$lmap" | tr '|' '\n' | sed '/^$/d; /^-$/d' | head -1)
                [ -n "$lm_nonempty" ] \
                    || { reply '422' 'application/json' '{"ok":false,"error":"empty_map"}'; exit 0; }
                [ -z "$lkit" ] || layout_enc_ok "$lkit" \
                    || { reply '400' 'application/json; charset=utf-8' '{"ok":false,"error":"bad_kit"}'; exit 0; }
                # Overwrite in place when an id or the same name already
                # exists, so presets keep a stable id across saves.
                lsid=
                if [ -n "$lid" ]; then
                    layout_id_ok "$lid" || { reply '400' 'application/json; charset=utf-8' '{"ok":false,"error":"bad_id"}'; exit 0; }
                    lsid=$lid
                else
                    for lf in "$LAYOUT_DIR"/p*.conf; do
                        [ -f "$lf" ] || continue
                        [ "$(layout_field "$lf" name)" = "$lname" ] || continue
                        lsid=$(basename "$lf" .conf)
                        break
                    done
                fi
                if [ -z "$lsid" ]; then
                    lts=$(date +%s 2>/dev/null || echo 0)
                    lsid="p$lts"
                    ln=1
                    while [ -f "$LAYOUT_DIR/$lsid.conf" ]; do
                        lsid="p$((lts + ln))"
                        ln=$((ln + 1))
                    done
                fi
                layout_id_ok "$lsid" || lsid="p$(date +%s 2>/dev/null || echo 0)"
                [ -n "${lts:-}" ] || lts=$(date +%s 2>/dev/null || echo 0)
                layout_write_conf "$LAYOUT_DIR/$lsid.conf" "$lsid" "$lname" "$llayout" "$lkit" "$lts" "$lmap" \
                    || { reply '500' 'application/json; charset=utf-8' '{"ok":false,"error":"write_failed"}'; exit 0; }
                # Keep the active copy in sync when the active preset is edited.
                if [ -f "$LAYOUT_ACTIVE" ] && [ "$(layout_field "$LAYOUT_ACTIVE" id)" = "$lsid" ]; then
                    cp "$LAYOUT_DIR/$lsid.conf" "$LAYOUT_ACTIVE.$$" 2>/dev/null \
                        && mv "$LAYOUT_ACTIVE.$$" "$LAYOUT_ACTIVE" 2>/dev/null || :
                fi
                reply '200' 'application/json; charset=utf-8' \
                    "$(printf '{"ok":true,"action":"save",%s' "$(layout_preset_json "$LAYOUT_DIR/$lsid.conf" | sed 's/^{//')")"
                ;;
            load)
                layout_id_ok "$lid" || { reply '400' 'application/json; charset=utf-8' '{"ok":false,"error":"bad_id"}'; exit 0; }
                lf="$LAYOUT_DIR/$lid.conf"
                [ -f "$lf" ] || { reply '404' 'application/json; charset=utf-8' '{"ok":false,"error":"no_preset"}'; exit 0; }
                cp "$lf" "$LAYOUT_ACTIVE.$$" 2>/dev/null \
                    && mv "$LAYOUT_ACTIVE.$$" "$LAYOUT_ACTIVE" 2>/dev/null \
                    || { reply '500' 'application/json; charset=utf-8' '{"ok":false,"error":"write_failed"}'; exit 0; }
                reply '200' 'application/json; charset=utf-8' \
                    "$(printf '{"ok":true,"action":"load",%s' "$(layout_preset_json "$LAYOUT_ACTIVE" | sed 's/^{//')")"
                ;;
            delete)
                layout_id_ok "$lid" || { reply '400' 'application/json; charset=utf-8' '{"ok":false,"error":"bad_id"}'; exit 0; }
                lf="$LAYOUT_DIR/$lid.conf"
                [ -f "$lf" ] || { reply '404' 'application/json; charset=utf-8' '{"ok":false,"error":"no_preset"}'; exit 0; }
                rm -f "$lf"
                lwas=0
                if [ -f "$LAYOUT_ACTIVE" ] && [ "$(layout_field "$LAYOUT_ACTIVE" id)" = "$lid" ]; then
                    rm -f "$LAYOUT_ACTIVE"; lwas=1
                fi
                reply '200' 'application/json; charset=utf-8' \
                    "$(printf '{"ok":true,"action":"delete","id":"%s","was_active":%s}' "$lid" "$lwas")"
                ;;
            *)
                reply '400' 'application/json; charset=utf-8' '{"ok":false,"error":"bad_action"}'
                ;;
        esac
        ;;
    /api/drum)
        dq=$(printf '%s' "$query" | tr '&' '\n')
        d_hit=$(printf '%s\n' "$dq" | sed -n 's/^hit=//p' | head -1)
        d_vel=$(printf '%s\n' "$dq" | sed -n 's/^vel=//p' | head -1)
        d_kit=$(printf '%s\n' "$dq" | sed -n 's/^kit=//p' | head -1)
        d_vol=$(printf '%s\n' "$dq" | sed -n 's/^vol=//p' | head -1)
        d_learn=$(printf '%s\n' "$dq" | sed -n 's/^learn=//p' | head -1)
        d_ctrl=$(printf '%s\n' "$dq" | sed -n 's/^ctrl=//p' | head -1)
        d_map=$(printf '%s\n' "$dq" | sed -n 's/^map=//p' | head -1)
        d_keys=$(printf '%s' "$dq" | sed -n 's/^keys=//p' | head -1)
        d_snd=$(printf '%s' "$dq" | sed -n 's/^snd=//p' | head -1)
        d_src_enc=$(printf '%s' "$dq" | sed -n 's/^src=//p' | head -1)
        d_src=$d_src_enc
        # keys arrives URL-encoded (set/clear buttons use encodeURIComponent).
        d_keys=$(printf '%s' "$d_keys" | sed 's/%3[aA]/:/g; s/%2[cC]/,/g')
        # src is a whole spec (file:/path, kit:N, preset:KIT/N); decode it
        # here so the case below and drumd both see a plain string.
        if [ -n "$d_src" ]; then
            d_src=$(printf '%b' "$(printf '%s' "$d_src" | sed 's/+/ /g; s/%/\\x/g')")
        fi
        d_line=
        if [ -n "$d_hit" ]; then
            case "$d_hit" in ''|*[!0-9]*) reply '400' 'application/json; charset=utf-8' '{"error":"bad_hit"}'; exit 0 ;; esac
            [ "$d_hit" -le 15 ] || { reply '400' 'application/json; charset=utf-8' '{"error":"bad_hit"}'; exit 0; }
            case "$d_vel" in ''|*[!0-9]*) d_vel=110 ;; esac
            # Bound the digit count first: an overflowing literal makes test
            # error out (rc 2), which reads as false and skips both clamps.
            [ ${#d_vel} -le 3 ] || d_vel=127
            if [ "$d_vel" -lt 1 ]; then d_vel=110; fi
            if [ "$d_vel" -gt 127 ]; then d_vel=127; fi
            d_line="hit $d_hit $d_vel"
        elif [ -n "$d_kit" ]; then
            safe_name "$d_kit" || { reply '400' 'application/json; charset=utf-8' '{"error":"bad_kit"}'; exit 0; }
            d_line="kit $d_kit"
        elif [ -n "$d_vol" ]; then
            case "$d_vol" in ''|*[!0-9]*) reply '400' 'application/json; charset=utf-8' '{"error":"bad_vol"}'; exit 0 ;; esac
            [ ${#d_vol} -le 3 ] || d_vol=127
            if [ "$d_vol" -gt 127 ]; then d_vol=127; fi
            d_line="vol $d_vol"
        elif [ -n "$d_learn" ]; then
            case "$d_learn" in
                0|1|2|3|4|5|6|7|8|9|10|11|12|13|14|15|off|prev|next) ;;
                *) reply '400' 'application/json; charset=utf-8' '{"error":"bad_learn"}'; exit 0 ;;
            esac
            d_line="learn $d_learn"
        elif [ -n "$d_ctrl" ]; then
            # Transport binding: ctrl=prev|next with keys=<one note:/cc: key>|-
            case "$d_ctrl" in
                prev|next) ;;
                *) reply '400' 'application/json; charset=utf-8' '{"error":"bad_ctrl"}'; exit 0 ;;
            esac
            d_ck=$(printf '%s' "$d_keys" | sed 's/^note://; s/^cc://')
            case "$d_keys" in
                -) d_ck= ;;
                note:*|cc:*)
                    case "$d_ck" in ''|*[!0-9]*) reply '400' 'application/json; charset=utf-8' '{"error":"bad_ctrl_keys"}'; exit 0 ;; esac
                    ;;
                *) reply '400' 'application/json; charset=utf-8' '{"error":"bad_ctrl_keys"}'; exit 0 ;;
            esac
            d_line="ctrl $d_ctrl $d_keys"
        elif [ -n "$d_src" ]; then
            case "$d_snd" in ''|*[!0-9]*) reply '400' 'application/json; charset=utf-8' '{"error":"bad_snd_pad"}'; exit 0 ;; esac
            [ "$d_snd" -le 15 ] || { reply '400' 'application/json; charset=utf-8' '{"error":"bad_snd_pad"}'; exit 0; }
            case "$d_src" in
                kit:*|preset:*|file:*) ;;
                *) reply '400' 'application/json; charset=utf-8' '{"error":"bad_src"}'; exit 0 ;;
            esac
            [ ${#d_src} -le 500 ] || { reply '400' 'application/json; charset=utf-8' '{"error":"src_too_long"}'; exit 0; }
            case "$d_src" in
                *'
'*) reply '400' 'application/json; charset=utf-8' '{"error":"bad_src"}'; exit 0 ;;
            esac
            d_line="snd $d_snd $d_src_enc"
        elif [ -n "$d_map" ]; then
            case "$d_map" in ''|*[!0-9]*) reply '400' 'application/json; charset=utf-8' '{"error":"bad_map_pad"}'; exit 0 ;; esac
            [ "$d_map" -le 15 ] || { reply '400' 'application/json; charset=utf-8' '{"error":"bad_map_pad"}'; exit 0; }
            [ -n "$d_keys" ] || { reply '400' 'application/json; charset=utf-8' '{"error":"bad_keys"}'; exit 0; }
            if [ "$d_keys" != "-" ]; then
                printf '%s' "$d_keys" | grep -Eq '^(note|cc):[0-9]+(,(note|cc):[0-9]+)*$' \
                    || { reply '400' 'application/json; charset=utf-8' '{"error":"bad_keys"}'; exit 0; }
                [ ${#d_keys} -le 39 ] || { reply '400' 'application/json; charset=utf-8' '{"error":"keys_too_long"}'; exit 0; }
                printf '%s\n' "$d_keys" | tr ',' '\n' | awk -F: '$2+0>127 {bad=1} END{exit bad}' \
                    || { reply '422' 'application/json' '{"ok":false,"error":"key_out_of_range"}'; exit 0; }
            fi
            d_line="map $d_map $d_keys"
        else
            reply '400' 'application/json; charset=utf-8' '{"error":"bad_request"}'
            exit 0
        fi
        launch_drum_pid >/dev/null || { reply '503' 'application/json' '{"ok":false,"error":"drum_not_running"}'; exit 0; }
        fifo_send "$DRUM_CMD_FIFO" "$d_line" || { reply '503' 'application/json' '{"ok":false,"error":"drum_command_unavailable"}'; exit 0; }
        reply '200' 'application/json; charset=utf-8' '{"ok":true}'
        ;;
    /api/state)
        if [ -f "$STATE_FILE" ]; then
            reply '200' 'application/json; charset=utf-8' "$(cat "$STATE_FILE")"
        else
            reply '200' 'application/json; charset=utf-8' '{"error":"no_state"}'
        fi
        ;;
    /api/cmd)
        cmd_line=$(printf '%s' "$body_in" | tr -d '\r' | head -c 200)
        # The node must already be a FIFO before anything is written to it, the
        # way fifo_send() checks for the drum path.  With no engine running the
        # command path is simply absent, and a plain '>' would then create a
        # regular file that nobody reads: the request answered 200 ok to a command
        # that no process could ever see, which is the one reply worse than busy.
        # Checked ahead of the deadline loop so an idle engine costs no wait.
        # control.sh and start-drum.sh both rebuild the path with rm -f + mkfifo,
        # so a stale regular file here cannot outlive the next engine start.
        if [ ! -p "$CMD_FIFO" ]; then
            reply '503' 'application/json; charset=utf-8' \
                '{"ok":false,"status":"busy","error":"engine_not_running","detail":"cmd_fifo_missing"}' busy
            exit 0
        fi
        # A FIFO open blocks when the engine has no reader.  Keep the writer in
        # the background and poll it, so the inetd request has a hard deadline
        # instead of hanging forever.
        #
        # That deadline is short on purpose.  The old default was 70 s, and the
        # only thing a caller can do with a command that was never taken is try
        # again later, so all those seconds bought a request slot held by a dead
        # engine and a /synth console that looked frozen.  10 s covers a drumd
        # that is busy mid-buffer and still fails fast when there is no reader.
        # An operator can raise it to 15 for a slow card; nothing may make it
        # unbounded.
        cmd_deadline=${E1_CMD_DEADLINE:-10}
        case "$cmd_deadline" in ''|*[!0-9]*) cmd_deadline=10 ;; esac
        [ "$cmd_deadline" -ge 1 ] 2>/dev/null || cmd_deadline=10
        [ "$cmd_deadline" -le 15 ] 2>/dev/null || cmd_deadline=15
        ( printf '%s\n' "$cmd_line" > "$CMD_FIFO" ) </dev/null >/dev/null 2>&1 &
        cmd_writer=$!
        cmd_wait=0
        while kill -0 "$cmd_writer" 2>/dev/null; do
            if [ "$cmd_wait" -ge "$cmd_deadline" ]; then
                kill -KILL "$cmd_writer" 2>/dev/null || :
                wait "$cmd_writer" 2>/dev/null || :
                # Reported as busy, not as a distinct timeout: an engine that is
                # not reading its command FIFO is busy by the only definition a
                # client can act on, and every client already has a busy state.
                # "detail" keeps the cause distinguishable in the log.
                reply '503' 'application/json; charset=utf-8' \
                    '{"ok":false,"status":"busy","error":"engine_busy","detail":"cmd_write_timeout"}' busy
                exit 0
            fi
            sleep 1
            cmd_wait=$((cmd_wait + 1))
        done
        if wait "$cmd_writer" 2>/dev/null; then
            reply '200' 'application/json; charset=utf-8' '{"ok":true,"status":"ok"}' ok
        else
            reply '503' 'application/json; charset=utf-8' \
                '{"ok":false,"status":"busy","error":"engine_not_running"}' busy
        fi
        ;;
    /api/status)
        TMP="$BASE/status.tmp.$$"
        sh "$BASE/status.sh" > "$TMP"
        body=$(awk '
            BEGIN { printf "{" }
            {
                eq = index($0, "=")
                k = substr($0, 1, eq - 1)
                v = substr($0, eq + 1)
                gsub(/[\\"]/, "", v)
                if (NR > 1) printf ","
                printf "\"%s\":\"%s\"", k, v
            }
            END { printf "}" }
        ' "$TMP")
        rm -f "$TMP"
        reply '200' 'application/json; charset=utf-8' "$body"
        ;;
    /api/usbdiag)
        usbdiag_reply
        ;;
    /api/adb)
        usb_adb_reply
        ;;
    /api/remotefm)
        raction=$(printf '%s' "$body_in&$query" | tr '&' '\n' | sed -n 's/^action=//p' | head -1 | tr -d '\r')
        case "$raction" in start|stop) ;; *) raction=status ;; esac
        [ "$raction" = start ] && wait_launch_ip >/dev/null
        rout=$(sh "$BASE/remotefmctl.sh" "$raction" 2>&1) || rstat=$?
        rget() { printf '%s\n' "$rout" | sed -n "s/^$1=//p" | head -1 | tr -d '\r'; }
        rrun=false
        [ "$(rget running)" = 1 ] && rrun=true
        rpid=$(rget pid)
        case "$rpid" in ''|*[!0-9]*) rpid=0 ;; esac
        rport=$(rget port)
        case "$rport" in ''|*[!0-9]*) rport=18098 ;; esac
        rurl=$(rget url)
        [ "$rrun" = true ] || rurl=
        rerr=$(rget error)
        rok=true
        if [ "${rstat:-0}" -ne 0 ]; then
            rok=false
            [ -n "$rerr" ] || rerr=remotefm_failed
        fi
        reply '200' 'application/json; charset=utf-8' \
            "$(printf '{"ok":%s,"running":%s,"pid":%s,"port":%s,"url":"%s","error":"%s","activity":%s}' \
                "$rok" "$rrun" "$rpid" "$rport" "$(json_escape "$rurl")" \
                "$(json_escape "$rerr")" "$(activity_now)")"
        ;;
    /api/drift)
        daction=$(printf '%s' "$body_in&$query" | tr '&' '\n' | sed -n 's/^action=//p' | head -1 | tr -d '\r')
        case "$daction" in start|stop) ;; *) daction=status ;; esac
        [ "$daction" = start ] && wait_launch_ip >/dev/null
        dout=$(sh "$BASE/driftctl.sh" "$daction" 2>&1) || dstat=$?
        dget() { printf '%s\n' "$dout" | tr ' ' '\n' | sed -n "s/^$1=//p" | head -1 | tr -d '\r'; }
        drun=false
        [ "$(dget running)" = 1 ] && drun=true
        dpid=$(dget pid)
        case "$dpid" in ''|*[!0-9]*) dpid=0 ;; esac
        dport=$(dget port)
        case "$dport" in ''|*[!0-9]*) dport=18099 ;; esac
        durl=$(dget url)
        [ "$drun" = true ] || durl=
        derr=$(dget error)
        dok=true
        if [ "${dstat:-0}" -ne 0 ]; then
            dok=false
            [ -n "$derr" ] || derr=drift_failed
        fi
        reply '200' 'application/json; charset=utf-8' \
            "$(printf '{"ok":%s,"running":%s,"pid":%s,"port":%s,"url":"%s","error":"%s","activity":%s}' \
                "$dok" "$drun" "$dpid" "$dport" "$(json_escape "$durl")" \
                "$(json_escape "$derr")" "$(activity_now)")"
        ;;
    /api/poweroff)
        # Answer before anything goes down.  The stop+sync+poweroff helper runs
        # in its own session so an inetd hangup or the service stops cannot
        # abort it.  It keeps its own log; this request returns immediately.
        # The device may never boot this path again, so cap the log here rather
        # than relying on a watchdog that is already gone.
        cap_log "$BASE/poweroff.log"
        if command -v setsid >/dev/null 2>&1; then
            setsid sh -c 'sleep 2; exec sh "$0"' "$BASE/poweroff.sh" \
                </dev/null >>"$BASE/poweroff.log" 2>&1 &
        else
            ( sleep 2; exec sh "$BASE/poweroff.sh" ) \
                </dev/null >>"$BASE/poweroff.log" 2>&1 &
        fi
        reply '200' 'application/json; charset=utf-8' '{"ok":true,"action":"poweroff"}'
        ;;
    /api/control)
        # Parse the form field, not a substring: "faction=startup" must not
        # select the start action.
        action=$(printf '%s' "$body_in" | tr '&' '\n' | sed -n 's/^action=//p' | head -1)
        case "$action" in
            start|stop|restart)
                # Keep control.sh's exit status: piping into tr would always
                # report success and hide a failed start/stop.
                ctl_rc=0
                result=$(sh "$BASE/control.sh" "$action" 2>&1) || ctl_rc=$?
                result=$(printf '%s' "$result" | tr '\n' ' ')
                ctl_ok=true
                [ "$ctl_rc" -eq 0 ] || ctl_ok=false
                body=$(printf '{"action":"%s","ok":%s,"result":"%s"}' \
                    "$action" "$ctl_ok" "$(json_escape "$result")")
                reply '200' 'application/json; charset=utf-8' "$body"
                ;;
            *)
                reply '400' 'application/json; charset=utf-8' '{"error":"bad_action"}'
                ;;
        esac
        ;;
    /tone)
        if [ -f "$TONE_FILE" ]; then
            tone=$(cat "$TONE_FILE")
        else
            tone=$(default_tone)
        fi
        tone=$(printf '%s' "$tone" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/')
        # P1-1: quoted template, value injected by printf.  The escaped config is
        # data, so it must never be re-read as shell text; as an argument to %s it
        # cannot expand, and a '%' inside it stays literal too.
        tonehead=$(cat <<'EOTH'
<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>E1 TONE</title>
<link rel=stylesheet href=/style.css>
<script>(function(){var t=localStorage.e1theme||'dark';document.documentElement.dataset.theme=t})()</script>
<h1>E1<b>▮</b>TONE</h1>
<main>
<div class="row">
<select id="pl"><option value="">LOAD E1 PRESET…</option></select>
<button id="lb">LOAD</button>
</div>
<form id="f">
EOTH
)
        toneta=$(printf '<textarea id="t" rows="8" cols="60">%s</textarea>' "$tone")
        tonetail=$(cat <<'TOTL'
<p><button type="submit">APPLY</button> <span id="msg"></span></p>
</form>
<p>keys (0-127): osc1 osc2 osc2_scale attack decay sustain release cutoff resonance env_depth lfo trig_time duration vol fx_depth fx_speed<br>
osc: 0=square 1=triangle 2=saw &middot; trig_time=0 sustains while the pad key is held</p>
<p><a href="/">◂ STAGE</a></p>
<div class="theme-last"><button id="thm">DARK</button></div>
</main>
<script>
fetch('/api/presets').then(function(r){return r.json()}).then(function(a){
  var s=document.getElementById('pl');
  a.forEach(function(p){var o=document.createElement('option');o.value=p.slot;o.textContent=p.name;s.appendChild(o)});
});
document.getElementById('lb').onclick=function(){
  var slot=document.getElementById('pl').value;if(slot==='')return;
  fetch('/api/presets?slot='+slot).then(function(r){return r.text()}).then(function(t){
    document.getElementById('t').value=t;document.getElementById('msg').textContent='loaded slot '+slot;
  });
};
var th=document.getElementById('thm'),themes=['dark','light','cyber'];
th.textContent=(localStorage.e1theme||'dark').toUpperCase();
th.onclick=function(){var i=themes.indexOf(document.documentElement.dataset.theme||'dark');
 var t=themes[(i+1)%themes.length];document.documentElement.dataset.theme=t;
 localStorage.e1theme=t;th.textContent=t.toUpperCase()};
document.getElementById('f').onsubmit=function(e){
  e.preventDefault();
  fetch('/api/tone',{method:'POST',headers:{'X-E1-Request':'1','Content-Type':'text/plain'},
    body:document.getElementById('t').value})
  .then(function(r){return r.json()})
  .then(function(j){document.getElementById('msg').textContent=j.ok?'saved':'error: '+(j.error||'?')})
  .catch(function(){document.getElementById('msg').textContent='fetch failed'});
};
</script>
TOTL
)
        body="$tonehead
$toneta
$tonetail"
        reply '200' 'text/html; charset=utf-8' "$body"
        ;;
    /api/tone)
        if [ "$method" = GET ]; then
            if [ -f "$TONE_FILE" ]; then
                reply '200' 'text/plain; charset=utf-8' "$(cat "$TONE_FILE")"
            else
                reply '200' 'text/plain; charset=utf-8' "$(default_tone)"
            fi
        else
            tmp="$TONE_FILE.$$"
            printf '%s\n' "$body_in" > "$tmp"
            mv "$tmp" "$TONE_FILE"
            cp "$TONE_FILE" "$BASE/tone.conf" 2>/dev/null || :
            reply '200' 'application/json; charset=utf-8' '{"ok":true}'
        fi
        ;;
    /map)
        if [ -f "$MAP_FILE" ]; then
            map=$(cat "$MAP_FILE")
        else
            map=$(default_map)
        fi
        map=$(printf '%s' "$map" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/')
        # P1-1: same quoted-template + printf-injection rule as /tone.
        maphead=$(cat <<'MPHD'
<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>E1 PADMAP</title>
<link rel=stylesheet href=/style.css>
<script>(function(){var t=localStorage.e1theme||'dark';document.documentElement.dataset.theme=t})()</script>
<h1>E1<b>▮</b>PADMAP <span style="font-size:10px;color:var(--dim)">/tmp/e1-map.conf</span></h1>
<main>
<h2>MIDI LEARN <span id="src" class="st"></span></h2>
<div id="learn" class="learnbox">IDLE</div>
<div class="btinfo">CC 旋钮不是单独的蓝牙设备；转动后会在下方 MIDI 事件里显示为 <b>cc 编号 值</b>（例如 <b>cc 35 64</b>）。</div>
<div class="row">
<button id="lend">END LEARN</button><button id="lall">CLEAR MAP</button>
</div>
<h2>Pad notes / tone</h2>
<div id="pads" class="padgrid"></div>
<h2>Knob → parameter map</h2>
<div id="knobs" class="mapgrid"></div>
<h2>Function buttons</h2>
<div id="btns" class="mapgrid"></div>
<h2>Full config</h2>
<form id="f">
MPHD
)
        mapta=$(printf '<textarea id="t" rows="12">%s</textarea>' "$map")
        maptail=$(cat <<'MPTL'
<p><button type="submit">Apply</button> <span id="msg"></span></p>
</form>
<pre id="midi">loading…</pre>
<p><a href="/">◂ STAGE</a></p>
<div class="theme-last"><button id="thm">DARK</button></div>
</main>
<script>
var S=null,learn=null,learnSeq=0,presets=[];
var th=document.getElementById('thm'),themes=['dark','light','cyber'];
th.textContent=(localStorage.e1theme||'dark').toUpperCase();
th.onclick=function(){var i=themes.indexOf(document.documentElement.dataset.theme||'dark');
 var t=themes[(i+1)%themes.length];document.documentElement.dataset.theme=t;
 localStorage.e1theme=t;th.textContent=t.toUpperCase()};
var ta=document.getElementById('t'),msg=document.getElementById('msg'),learnBox=document.getElementById('learn');
function parse(){var o={};ta.value.split(/\s+/).forEach(function(kv){
  if(kv.charAt(0)==='#')return;var i=kv.indexOf('=');if(i>0)o[kv.slice(0,i)]=kv.slice(i+1)});return o}
function serialize(o){
  var l1=[],l2=[],l3=[],l4=[],l5=[];
  ['pad_base','pad_mode','track','cc_first'].forEach(function(k){if(o[k]!=null)l1.push(k+'='+o[k])});
  for(var i=1;i<=8;i++)if(o['knobcc'+i]!=null)l2.push('knobcc'+i+'='+o['knobcc'+i]);
  for(i=1;i<=8;i++)if(o['knob'+i]!=null)l2.push('knob'+i+'='+o['knob'+i]);
  ['btn_cc_play','btn_cc_stop','btn_cc_mode','btn_cc_track','btn_cc_clear','btn_play','btn_stop','btn_mode','btn_track','btn_clear'].forEach(function(k){if(o[k]!=null)l3.push(k+'='+o[k])});
  for(i=1;i<=16;i++)if(o['pad'+i]!=null)l4.push('pad'+i+'='+o['pad'+i]);
  for(i=1;i<=16;i++)if(o['padtone'+i]!=null)l5.push('padtone'+i+'='+o['padtone'+i]);
  return [l1.join(' '),l2.join(' '),l3.join(' '),l4.join(' '),l5.join(' ')].filter(function(x){return x}).join('\n');
}
function setKey(k,v){var o=parse();o[k]=String(v);ta.value=serialize(o);return saveMap()}
function saveMap(){return fetch('/api/map',{method:'POST',headers:{'X-E1-Request':'1','Content-Type':'text/plain'},body:ta.value})
  .then(function(r){return r.json()}).then(function(j){msg.textContent=j.ok?'saved':'error'})}
function startLearn(target){learn=target;
  // null means "baseline on the next poll": avoids capturing an old ring
  // event when the page has not fetched /api/state yet.
  learnSeq=S&&S.midi_seq!=null?S.midi_seq:null;
  learnBox.className='learnbox on';learnBox.textContent='LEARN '+target+' — press the pad / button / knob now'}
function endLearn(){learn=null;learnBox.className='learnbox';learnBox.textContent='IDLE'}
function capture(ev){
  if(!learn||!ev)return;
  var seq=ev.match(/^(\d+):/),raw=ev.replace(/^\d+:/,'');
  if(seq&&learnSeq!=null&&+seq[1]<=learnSeq)return;
  var m=raw.match(/^note (\d+) /),c=raw.match(/^cc (\d+) /),k,v=null;
  if(learn.indexOf('pad')===0&&m){k=learn;v=m[1]}
  else if(learn.indexOf('btn_cc_')===0&&c){k=learn;v=c[1]}
  else if(learn.indexOf('knobcc')===0&&c){k=learn;v=c[1]}
  else if(learn.indexOf('btn_')===0&&m){k=learn;v=m[1]}
  if(k&&v!==null){
    endLearn();
    var label=k+'='+v;
    learnBox.textContent='CAPTURED '+label;
    setKey(k,v).then(function(){renderAll();msg.textContent='captured '+label+' from '+raw});
  }
}
function toneOptions(sel,cur){
  var o=document.createElement('option');o.value='-1';o.textContent='GLOBAL';sel.appendChild(o);
  presets.forEach(function(p){var q=document.createElement('option');q.value=p.slot;q.textContent=p.name;
    if(String(cur)===String(p.slot))q.selected=true;sel.appendChild(q)});
  sel.value=String(cur==null?-1:cur);
}
function renderPads(){
  var o=parse(),base=o.pad_base!=null?+o.pad_base:52,box=document.getElementById('pads');box.innerHTML='';
  for(var i=1;i<=16;i++){
    var w=document.createElement('div');w.className='padcell';
    var lab=document.createElement('span');lab.textContent='P'+i;
    var inp=document.createElement('input');inp.type='number';inp.min=0;inp.max=127;
    inp.value=o['pad'+i]!=null?o['pad'+i]:base+i-1;
    inp.onchange=function(){setKey('pad'+this.parentElement.dataset.i,this.value)};
    var sel=document.createElement('select');toneOptions(sel,o['padtone'+i]);
    sel.onchange=function(){setKey('padtone'+this.parentElement.dataset.i,this.value)};
    var b=document.createElement('button');b.textContent='LEARN';b.onclick=function(){startLearn('pad'+this.parentElement.dataset.i)};
    w.dataset.i=i;w.appendChild(lab);w.appendChild(inp);w.appendChild(sel);w.appendChild(b);box.appendChild(w);
  }
}
var params=['bpm','vol','cutoff','resonance','attack','decay','sustain','release','lfo','env_depth','osc1','osc2','osc2_scale','fx_depth','fx_speed'];
function renderKnobs(){
  var o=parse(),box=document.getElementById('knobs');box.innerHTML='';
  for(var i=1;i<=8;i++){
    var l=document.createElement('span');l.textContent='K'+i;box.appendChild(l);
    var cc=document.createElement('input');cc.type='number';cc.min=0;cc.max=127;cc.value=o['knobcc'+i]!=null?o['knobcc'+i]:29+i;
    cc.onchange=function(){setKey('knobcc'+this.dataset.i,this.value)};cc.dataset.i=i;box.appendChild(cc);
    var sel=document.createElement('select');params.forEach(function(p){var q=document.createElement('option');q.value=p;q.textContent=p;sel.appendChild(q)});
    sel.value=o['knob'+i]||'bpm';sel.dataset.i=i;sel.onchange=function(){setKey('knob'+this.dataset.i,this.value)};box.appendChild(sel);
    var fx=document.createElement('button');fx.textContent='FXD';fx.onclick=function(){setKey('knob'+this.dataset.i,'fx_depth')};fx.dataset.i=i;box.appendChild(fx);
    var sp=document.createElement('button');sp.textContent='FXS';sp.onclick=function(){setKey('knob'+this.dataset.i,'fx_speed')};sp.dataset.i=i;box.appendChild(sp);
    var b=document.createElement('button');b.textContent='LEARN';b.onclick=function(){startLearn('knobcc'+this.dataset.i)};b.dataset.i=i;box.appendChild(b);
  }
}
function renderBtns(){
  var o=parse(),box=document.getElementById('btns');box.innerHTML='';
  ['play','stop','mode','track','clear'].forEach(function(n){
    var l=document.createElement('span');l.textContent=n.toUpperCase();box.appendChild(l);
    var cc=document.createElement('input');cc.type='number';cc.min=-1;cc.max=127;cc.value=o['btn_cc_'+n]!=null?o['btn_cc_'+n]:-1;
    cc.onchange=function(){setKey('btn_cc_'+this.dataset.n,this.value)};cc.dataset.n=n;box.appendChild(cc);
    var note=document.createElement('input');note.type='number';note.min=-1;note.max=127;note.value=o['btn_'+n]!=null?o['btn_'+n]:-1;
    note.onchange=function(){setKey('btn_'+this.dataset.n,this.value)};note.dataset.n=n;box.appendChild(note);
    var b=document.createElement('button');b.textContent='LEARN';b.onclick=function(){startLearn('btn_cc_'+this.dataset.n)};b.dataset.n=n;box.appendChild(b);
  });
}
function renderAll(){renderPads();renderKnobs();renderBtns()}
document.getElementById('lend').onclick=endLearn;
document.getElementById('lall').onclick=function(){ta.value='';saveMap().then(renderAll)};
ta.addEventListener('input',renderAll);
document.getElementById('f').onsubmit=function(e){e.preventDefault();saveMap().then(renderAll)};
function poll(){
  fetch('/api/state').then(function(r){return r.json()}).then(function(s){
    S=s;document.getElementById('midi').textContent=(s.midi||['no events yet']).join('\n');
    if(learn&&learnSeq==null&&s.midi_seq!=null){
      learnSeq=s.midi_seq;   // baseline: ignore everything already in the ring
    }else if(learn&&s.midi_seq!=null&&s.midi_seq>learnSeq&&s.midi&&s.midi.length){
      for(var q=s.midi.length-1;q>=0;q--){capture(s.midi[q]);if(!learn)break}
    }
  }).catch(function(){});
}
function srcPoll(){
  fetch('/api/bt').then(function(r){return r.json()}).then(function(b){
    var el=document.getElementById('src');
    el.textContent='SRC '+(b.name||'?')+' · '+(b.connected==='yes'?'connected':'offline');
    el.className='st'+(b.connected==='yes'?' on':'');
  }).catch(function(){});
}
setInterval(poll,400);poll();
setInterval(srcPoll,5000);srcPoll();
fetch('/api/presets').then(function(r){return r.json()}).then(function(a){presets=a;renderAll()}).catch(renderAll);
renderAll();
</script>
MPTL
)
        body="$maphead
$mapta
$maptail"
        reply '200' 'text/html; charset=utf-8' "$body"
        ;;
    /api/map)
        if [ "$method" = GET ]; then
            if [ -f "$MAP_FILE" ]; then
                reply '200' 'text/plain; charset=utf-8' "$(cat "$MAP_FILE")"
            else
                reply '200' 'text/plain; charset=utf-8' "$(default_map)"
            fi
        else
            tmp="$MAP_FILE.$$"
            printf '%s\n' "$body_in" > "$tmp"
            mv "$tmp" "$MAP_FILE"
            cp "$MAP_FILE" "$BASE/map.conf" 2>/dev/null || :
            reply '200' 'application/json; charset=utf-8' '{"ok":true}'
        fi
        ;;
esac
