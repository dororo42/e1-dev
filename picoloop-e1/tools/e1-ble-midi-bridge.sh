#!/bin/sh
set -eu

# The Web UI persists the picked device in bt-device.conf; fall back to the
# SMC-PAD default only when nothing was selected yet.
MAC_DEFAULT=${E1_BT_MAC:-57:05:F9:DA:62:17}
BT_CONF=${E1_BT_CONF:-/mnt/sdcard/e1-linux/e1web/bt-device.conf}
# Standard BLE MIDI service / characteristic UUID (MIDI over BLE spec).
MIDI_UUID=7772e5db-3868-4112-a1a9-f2669d106bf3
FIFO=${E1_MIDI_FIFO:-/tmp/e1-picoloop-midi.fifo}
# Mirror stream for the e1rs WebSocket viewer.  It must be a different FIFO:
# two readers on one FIFO split the byte stream, which silently starves the
# audio engine whenever the Shuffle web service is running.
# DISABLED BY DEFAULT: the per-byte shell probe measured 6.7 ms/call on E1 and
# turned a 20-byte chord into a 198 ms arpeggio.  Only enable after redesign.
FIFO2=${E1_MIDI_FIFO2:-/tmp/e1-shuffle-midi.fifo}
MIRROR_FLAG=${E1_MIDI_MIRROR_FLAG:-/mnt/sdcard/e1-linux/e1web/midi-mirror.enable}
MIDI_MIRROR=${E1_MIDI_MIRROR:-0}
case "$MIDI_MIRROR" in
    1|on|true|yes) MIDI_MIRROR=1 ;;
    *) MIDI_MIRROR=0 ;;
esac
# Device-side opt-in without editing scripts.  Absent flag means OFF.
[ "$MIDI_MIRROR" -eq 1 ] || { [ -f "$MIRROR_FLAG" ] && MIDI_MIRROR=1; }
# BLE framing demux; copied to RAM by control.sh together with this script.
FILTER=${E1_MIDI_FILTER:-/tmp/e1-ble-midi-filter.awk}
# Runtime files live in RAM: /mnt/sdcard (ext2 on eMMC) has logged read
# errors, and a failed mkfifo/append must not kill the supervisor.
BASE=${E1_BRIDGE_BASE:-/tmp/e1-bridge}
LOG=$BASE/ble-midi-bridge.log
HEXLOG=$BASE/ble-midi-hex.log
CTRL=$BASE/ble-midi-btctl.in
RAW=$BASE/ble-midi-btctl.out
FILTER_IN=$BASE/ble-midi-filter.in
HEX=$BASE/ble-midi-reader.in
DISCOVERY=$BASE/ble-midi-discovery.log
# Shared with API disconnect/connect; only the API clears this marker.
PAUSED=${E1_BT_PAUSED:-/mnt/sdcard/e1-linux/e1web/bt-paused}
# Web SCAN cooperation: BlueZ cancels an ongoing inquiry whenever a client
# connects.  The bridge retries "connect" every few seconds, so a scan
# started right after PicoLoop came up was canceled before it found anything.
# api.sh maintains this marker for exactly the lifetime of a scan; while it
# is set the bridge delays its connect attempts instead of killing the scan.
SCAN_ACTIVE=${E1_BT_SCAN_ACTIVE:-/mnt/sdcard/e1-linux/e1web/bt-scan.active}
SCAN_PID=${E1_BT_SCAN_PID:-/mnt/sdcard/e1-linux/e1web/bt-scan.pid}
MIRROR_READY=${E1_MIDI_MIRROR_READY:-/tmp/e1-shuffle/midi-mirror.ready}

# Read /proc/<pid>/stat field 22 (starttime) with shell builtins only.  The
# command name may contain spaces, so strip through the last ") " first.
read_proc_start() {
    [ -r "/proc/$1/stat" ] || return 1
    IFS= read -r mrs_stat <"/proc/$1/stat" || return 1
    mrs_rest=${mrs_stat##*) }
    set -- $mrs_rest
    [ "$#" -ge 20 ] || return 1
    mrs_start=${20}
    [ -n "$mrs_start" ]
}

# Mirror only while shufflectl has published PID + starttime for a live e1rs.
# No cat/tr/grep here: the old per-byte probe cost 6.7 ms and arpeggiated chords.
mirror_cached_pid=
mirror_cached_start=
mirror_enabled() {
    [ "$MIDI_MIRROR" -eq 1 ] || return 1
    [ -f "$MIRROR_READY" ] || return 1
    IFS= read -r mk mp msk ms <"$MIRROR_READY" 2>/dev/null || return 1
    [ "$mk" = pid ] && [ "$msk" = start ] || return 1
    case "$mp" in ''|*[!0-9]*) return 1 ;; esac
    case "$ms" in ''|*[!0-9]*) return 1 ;; esac
    kill -0 "$mp" 2>/dev/null || return 1
    read_proc_start "$mp" || return 1
    [ "$mrs_start" = "$ms" ] || return 1
    mirror_pid=$mp
    mirror_start=$ms
    return 0
}

scan_running() {
    [ -f "$SCAN_ACTIVE" ] || return 1
    sp=$(cat "$SCAN_PID" 2>/dev/null || :)
    [ -n "$sp" ] || return 1
    kill -0 "$sp" 2>/dev/null || return 1
    sc=$(tr '\0' ' ' < "/proc/$sp/cmdline" 2>/dev/null || :)
    case "$sc" in *bluetoothctl*) ;; *) return 1 ;; esac
    case "$sc" in *"scan on"*) return 0 ;; esac
    return 1
}

ensure_fifo() {
    [ -p "$1" ] && return 0
    # Do not unlink even a conflicting file: never replace an existing inode.
    if [ -e "$1" ] || [ -L "$1" ]; then
        printf 'not a FIFO: %s\n' "$1" >>"$LOG"
        return 1
    fi
    mkfifo "$1" || [ -p "$1" ]
}

mkdir -p "$BASE"
for f in "$FIFO" "$CTRL" "$RAW" "$FILTER_IN" "$HEX"; do
    ensure_fifo "$f" || exit 1
done
[ "$MIDI_MIRROR" -eq 1 ] && { ensure_fifo "$FIFO2" || exit 1; }

# Size-cap the append-only logs.  LOG gains a full discovery dump on every
# reconnect cycle (even with no pad present) and HEXLOG one line per MIDI
# notification; both live in tmpfs, so an unbounded tail eats RAM over a long
# session.  Past 128 KiB keep only the newest 64 KiB.  Best effort: a failed
# rotation must never kill the bridge.
#
# Trim in place, never by rename.  `tail > tmp; mv -f tmp log` orphans the
# writers that hold the old inode -- LOG is fed by `tee -a`, HEXLOG by the
# reader subshell's `printf >>`, both of which keep the pre-rename file open.
# On tmpfs an unlinked-but-open file also keeps every block resident, so the
# rename version grew RAM instead of freeing it.  O_APPEND writers resume at
# offset 0 after the in-place truncate, so the space is really returned.
LOG_MAX=${E1_BRIDGE_LOG_MAX:-131072}
LOG_KEEP=${E1_BRIDGE_LOG_KEEP:-65536}
case "$LOG_MAX" in ''|*[!0-9]*) LOG_MAX=131072 ;; esac
case "$LOG_KEEP" in ''|*[!0-9]*) LOG_KEEP=65536 ;; esac
rotate_log() {
    # Guard against a missing file: `wc -c < "$1"` on an absent path makes the
    # SHELL print "can't open ...: no such file" to stderr before wc's own
    # 2>/dev/null applies, leaking into the wrapper log every cycle (HEXLOG
    # does not exist until the first MIDI notification).  Skip if not a file.
    [ -f "$1" ] || return 0
    rl_sz=$(wc -c < "$1" 2>/dev/null || echo 0)
    case "$rl_sz" in ''|*[!0-9]*) return 0 ;; esac
    rl_max=${2:-$LOG_MAX}
    rl_keep=${3:-$LOG_KEEP}
    [ "$rl_sz" -gt "$rl_max" ] || return 0
    rl_tmp=/tmp/.e1bridgerot.$$
    if tail -c "$rl_keep" "$1" >"$rl_tmp" 2>/dev/null; then
        cat "$rl_tmp" >"$1" 2>/dev/null || :
    fi
    rm -f "$rl_tmp" 2>/dev/null || :
}
rotate_logs() {
    rotate_log "$LOG"
    rotate_log "$HEXLOG"
}
rotate_logs

BT_PID=
TEE_PID=
AWK_PID=
READER_PID=
CTRL_OPEN=0
SESSION=0
CONNECTING=0
stop_children() {
    for p in "$@"; do
        [ -n "$p" ] && kill "$p" 2>/dev/null || :
    done
    # Bound shutdown even if a stage is stuck writing to a FIFO.
    sleep 1
    for p in "$@"; do
        [ -n "$p" ] || continue
        kill -KILL "$p" 2>/dev/null || :
        wait "$p" 2>/dev/null || :
    done
}

cleanup() {
    [ "$SESSION" -eq 1 ] || return 0
    stop_children "$BT_PID" "$TEE_PID" "$AWK_PID" "$READER_PID"
    BT_PID= TEE_PID= AWK_PID= READER_PID=
    if [ "$CTRL_OPEN" -eq 1 ]; then
        exec 3>&-
        CTRL_OPEN=0
    fi
    if [ "$CONNECTING" -eq 1 ]; then
        cat "$DISCOVERY" >>"$LOG" 2>/dev/null || :
        CONNECTING=0
    fi
    # Stop all writers before best-effort all-notes-off. Read-write avoids
    # blocking on FIFO open when the engine is gone; keep its inode intact.
    if [ -p "$FIFO" ]; then
        ( exec 3<>"$FIFO" 2>/dev/null && printf '\200\200\263\000' >&3 ) 2>/dev/null || :
    fi
    SESSION=0
}
trap cleanup EXIT
trap 'exit 0' INT TERM

current_mac() {
    m=
    if [ -f "$BT_CONF" ]; then
        m=$(sed -n 's/^mac=//p' "$BT_CONF" 2>/dev/null | head -1 | tr -d '\r')
    fi
    case "$m" in
        [0-9A-Fa-f][0-9A-Fa-f]:[0-9A-Fa-f][0-9A-Fa-f]:[0-9A-Fa-f][0-9A-Fa-f]:[0-9A-Fa-f][0-9A-Fa-f]:[0-9A-Fa-f][0-9A-Fa-f]:[0-9A-Fa-f][0-9A-Fa-f]) printf '%s' "$m" | tr 'a-f' 'A-F' ;;
        *) printf '%s' "$MAC_DEFAULT" | tr 'a-f' 'A-F' ;;
    esac
}

# Read this session's live list-attributes output. Reset the candidate on
# every object/record, so another device/service/descriptor cannot supply UUID.
discover_char() {
    awk -v uuid="$MIDI_UUID" -v mac="$MAC" '
        function stripANSI(s) {
            gsub(/\033\[[0-?]*[ -\/]*[@-~]/, "", s)
            gsub(/\r/, "", s)
            return s
        }
        BEGIN { gsub(/:/, "_", mac); device = "/dev_" tolower(mac) "/" }
        {
            line = stripANSI($0)
            if (line ~ /(^|[[:space:]])(Primary Service|Secondary Service|Characteristic|Descriptor)([[:space:]]|$)/) p = ""
            if (match(line, /\/org\/bluez\/[^[:space:]]+/)) {
                p = substr(line, RSTART, RLENGTH)
                # BusyBox awk ends an ERE literal at the first unescaped '/',
                # even inside a bracket expression: [^/] made the whole regex
                # '^\/org\/bluez\/[^' and every discovery died with
                # "bad regex ... Invalid regular expression", so notify on was
                # never reached.  Escape it as [^\/].
                if (p !~ /^\/org\/bluez\/[^\/]+\/dev_[^\/]+\/service[0-9A-Fa-f]+\/char[0-9A-Fa-f]+$/ || index(tolower(p), device) == 0) p = ""
            }
            n = split(line, a, /[[:space:]]+/)
            for (i = 1; i <= n; i++) {
                if (tolower(a[i]) == uuid && p != "") { print p; exit }
            }
        }
    ' "$DISCOVERY"
}

session_allowed() {
    [ ! -e "$PAUSED" ] && [ "$(current_mac)" = "$MAC" ]
}

property_true() {
    value=$(gdbus call --system --dest org.bluez --object-path "$1" \
        --method org.freedesktop.DBus.Properties.Get --timeout 2 "$2" "$3" 2>/dev/null) || return 1
    [ "$value" = '(<true>,)' ]
}

device_ready() {
    property_true "$DEVICE" org.bluez.Device1 Connected &&
        property_true "$DEVICE" org.bluez.Device1 ServicesResolved
}

children_alive() {
    for p in "$BT_PID" "$TEE_PID" "$AWK_PID" "$READER_PID"; do
        [ -n "$p" ] && kill -0 "$p" 2>/dev/null || return 1
    done
}

run_once() {
    rotate_logs
    # DISCOVERY is opened with a truncate redirect, not O_APPEND, so trimming it
    # while bluetoothctl holds the fd would leave a stale write offset and punch
    # a sparse hole.  This point in the loop is the only moment no discovery
    # writer can exist: cleanup() has already stopped the previous session.
    rotate_log "$DISCOVERY" 65536 16384
    MAC=$(current_mac)
    session_allowed || return 1
    # Never fall through after a timed scan wait; the supervisor retries later.
    scan_running && return 1
    if [ ! -f "$FILTER" ]; then
        printf 'midi filter missing: %s\n' "$FILTER" >>"$LOG"
        return 1
    fi
    command -v gdbus >/dev/null 2>&1 || return 1

    SESSION=1
    exec 3<>"$CTRL"
    CTRL_OPEN=1
    CONNECTING=1
    bluetoothctl 3>&- <"$CTRL" >"$DISCOVERY" 2>&1 &
    BT_PID=$!
    session_allowed || return 1
    scan_running && return 1
    # Keep stdin open until asynchronous connection AND service resolution.
    # One connect only: subscription below must not cancel a newly started scan.
    printf 'connect %s\nmenu gatt\n' "$MAC" >&3
    deadline=$(( $(date +%s) + 20 ))
    ready=0
    while [ "$(date +%s)" -lt "$deadline" ]; do
        session_allowed || return 1
        scan_running && return 1
        kill -0 "$BT_PID" 2>/dev/null || return 1
        printf 'list-attributes %s\n' "$MAC" >&3
        CHAR=$(discover_char) || CHAR=
        if [ -n "$CHAR" ]; then
            # Use the actual discovered object, not an invented property path.
            DEVICE=${CHAR%/service*}
            if device_ready; then ready=1; break; fi
        fi
        sleep 1
    done
    if [ "$ready" -ne 1 ]; then
        printf 'connect/services/MIDI discovery not ready on %s\n' "$MAC" >>"$LOG"
        return 1
    fi
    stop_children "$BT_PID"
    BT_PID=
    cat "$DISCOVERY" >>"$LOG" 2>/dev/null || :
    CONNECTING=0
    # Closing the last control fd also discards unread discovery commands.
    exec 3>&-
    exec 3<>"$CTRL"
    session_allowed || return 1
    CHAR_SHORT=${CHAR#"$DEVICE"}
    printf 'bridging %s %s\n' "$MAC" "$CHAR" >>"$LOG"
    # Publish the characteristic this session actually selected so api.sh can
    # ask D-Bus whether notifications are on (real MIDI readiness, not just
    # "Connected: yes").  RAM only; a stale path reports Notifying=false.
    printf '%s\n' "$CHAR" >"$BASE/ble-midi-char" 2>/dev/null || :

    # Separate FIFO stages make $! the real process for each stage, not just
    # the last shell in a pipeline. Children must not inherit the stdin keeper.
    (
        trap - EXIT INT TERM
        exec 3>&-
        rl_n=0
        mirror_fd=0
        while IFS= read -r hex; do
            printf '%s\n' "$hex" >>"$HEXLOG"
            rl_n=$(( rl_n + 1 ))
            # Cap the per-notification hex log during a long live session.
            if [ $(( rl_n % 256 )) -eq 0 ]; then rotate_log "$HEXLOG"; fi
            # Decide once per BLE packet, not once per byte.  Switching e1rs
            # identity closes and reopens O_RDWR fd 4 so no stale FIFO is used.
            mirror_this=0
            if [ "$MIDI_MIRROR" -eq 1 ] && mirror_enabled; then
                if [ "$mirror_pid" != "$mirror_cached_pid" ] || \
                   [ "$mirror_start" != "$mirror_cached_start" ]; then
                    [ "$mirror_fd" -eq 0 ] || { exec 4>&- 2>/dev/null || :; }
                    exec 4<>"$FIFO2" 2>/dev/null && mirror_fd=1 || mirror_fd=0
                    mirror_cached_pid=$mirror_pid
                    mirror_cached_start=$mirror_start
                fi
                [ "$mirror_fd" -eq 1 ] && mirror_this=1
            else
                [ "$mirror_fd" -eq 0 ] || { exec 4>&- 2>/dev/null || :; mirror_fd=0; }
                mirror_cached_pid=
                mirror_cached_start=
            fi
            rest=$hex
            while [ -n "$rest" ]; do
                byte=${rest%${rest#??}}
                rest=${rest#??}
                dec=$((0x$byte))
                oct=$(printf '%03o' "$dec")
                printf "\\$oct" >>"$FIFO"
                [ "$mirror_this" -eq 1 ] && printf "\\$oct" >&4
            done
        done <"$HEX"
    ) &
    READER_PID=$!
    awk -v want="$CHAR_SHORT" -f "$FILTER" 3>&- <"$FILTER_IN" >"$HEX" &
    AWK_PID=$!
    tee -a "$LOG" 3>&- <"$RAW" >"$FILTER_IN" &
    TEE_PID=$!
    bluetoothctl 3>&- <"$CTRL" >"$RAW" 2>&1 &
    BT_PID=$!
    session_allowed || return 1
    printf 'menu gatt\nselect-attribute %s\nnotify on\n' "$CHAR" >&3
    notify_deadline=$(( $(date +%s) + 10 ))
    while session_allowed; do
        children_alive || return 1
        if ! device_ready; then
            printf 'device properties unavailable/not ready: %s\n' "$MAC" >>"$LOG"
            return 1
        fi
        # StartNotify is asynchronous; allow it a grace period, then watch it
        # even when the selected MAC and bluetoothctl process have not changed.
        if [ "$(date +%s)" -ge "$notify_deadline" ] &&
            ! property_true "$CHAR" org.bluez.GattCharacteristic1 Notifying; then
            printf 'notification property unavailable/not true: %s\n' "$CHAR" >>"$LOG"
            return 1
        fi
        sleep 2
    done
}

# Supervisor loop: if bluetoothctl exits (BLE disconnect, BlueZ restart),
# respawn it so MIDI input does not die silently. Transient failures (e.g.
# FIFO errors) retry instead of killing the bridge.
while :; do
    run_once || :
    cleanup
    sleep 2
done
