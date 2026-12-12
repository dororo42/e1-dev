#!/bin/sh
# P1-2: offline check of the evdev probe in launcher/run.sh (and the copy in
# e1-lite/start.sh).  Run it anywhere, no board needed:
#   sh launcher/tests/run-input-probe-test.sh [repo-root]
# The probe is eval'd straight out of run.sh so this file can never drift into
# testing a re-implementation of it.  What the fixtures pin:
#   * the board as captured today still yields event0 / event3 event1, i.e. the
#     same values the hardcoded exports used to give;
#   * the same hardware after a USB keyboard took event0 and the panel probed as
#     event2 follows the devices instead of the numbers;
#   * an EV_ABS device that is not a panel is never added alongside one (Qt would
#     read a gamepad's axes as taps), and is used alone only when it is the only
#     absolute device;
#   * dev_join drops nodes that are not there and does not repeat one.
set -eu
HERE=$(CDPATH= cd "$(dirname "$0")" && pwd)
BASE=${1:-$(dirname "$HERE")}
SRC=$BASE/launcher/run.sh
LITE=$BASE/e1-lite/start.sh
[ -f "$SRC" ] || { echo "input-probe: no $SRC"; exit 1; }

rc=0
check() { # check LABEL EXPECT ACTUAL
    if [ "$3" = "$2" ]; then
        printf 'ok   %s = "%s"\n' "$1" "$3"
    else
        printf 'FAIL %s: expected "%s", got "%s"\n' "$1" "$2" "$3"
        rc=1
    fi
}

# load_probe SRC_FILE TAG -- eval the two helpers out of a script, then run each
# assertion block against it.
load_probe() {
    lp_src=$1
    lp_tag=$2
    eval "$(awk '/^input_nodes\(\) \{/,/^\}$/' "$lp_src")"
    eval "$(awk '/^dev_join\(\) \{/,/^\}$/' "$lp_src")"
    type input_nodes >/dev/null 2>&1 || { echo "FAIL $lp_tag: input_nodes not found"; rc=1; return 0; }
    type dev_join >/dev/null 2>&1 || { echo "FAIL $lp_tag: dev_join not found"; rc=1; return 0; }
    probe() { # probe TABLE WANT
        E1_INPUT_TABLE=$1
        export E1_INPUT_TABLE
        input_nodes "$2"
    }
    assert_tables
    assert_join
}

assert_tables() {
    # --- the board as it is today -------------------------------------------
    check "e1 touch" "event0" "$(probe "$HERE/input-devices-e1.txt" touch)"
    check "e1 keys" "event3 event1" "$(probe "$HERE/input-devices-e1.txt" key)"

    # --- same hardware, different enumeration -------------------------------
    check "renumbered touch" "event2" "$(probe "$HERE/input-devices-renumbered.txt" touch)"
    check "renumbered keys" "event4 event0 event1" \
        "$(probe "$HERE/input-devices-renumbered.txt" key)"

    # --- a gamepad is the only absolute device ------------------------------
    cat >"$TMP/gamepad.txt" <<'FIXTURE'
I: Bus=0003 Vendor=046d Product=c219 Version=0110
N: Name="Logitech Logitech Dual Action"
P: Phys=usb-0000:00:14.0-1/input0
S: Sysfs=/devices/pci0000:00/0000:00:14.0/usb1/1-1/1-1:1.0/input/input5
U: Uniq=
H: Handlers=event7 js0 
B: PROP=0
B: EV=1001b
B: KEY=ffff0000 0 0 0 
B: ABS=3f00 
B: MSC=10
FIXTURE
    check "gamepad-only touch" "event7" "$(probe "$TMP/gamepad.txt" touch)"
    check "gamepad-only keys" "" "$(probe "$TMP/gamepad.txt" key)"

    # --- a gamepad next to the panel must not become a second touchscreen ----
    {
        cat "$HERE/input-devices-e1.txt"
        echo ""
        cat "$TMP/gamepad.txt"
    } >"$TMP/panel-and-gamepad.txt"
    check "panel+gamepad touch" "event0" "$(probe "$TMP/panel-and-gamepad.txt" touch)"
    check "panel+gamepad keys" "event3 event1" "$(probe "$TMP/panel-and-gamepad.txt" key)"

    # --- two absolute devices, neither named like a panel --------------------
    {
        cat "$TMP/gamepad.txt"
        echo ""
        sed -e 's/event7/event8/' -e 's/Dual Action/Wacom Finger/' "$TMP/gamepad.txt"
    } >"$TMP/two-abs.txt"
    check "ambiguous touch falls back" "" "$(probe "$TMP/two-abs.txt" touch)"
}

assert_join() {
    check "dev_join drops a missing node" "" "$(dev_join : event99999)"
    if [ -c /dev/input/event0 ]; then
        check "dev_join joins and dedupes" "/dev/input/event0:/dev/input/event1" \
            "$(dev_join : event0 event1 event0)"
    else
        echo "skip dev_join join/dedupe (no /dev/input/event0 here)"
    fi
}

TMP=$(mktemp -d "${TMPDIR:-/tmp}/e1-input-probe.XXXXXX")
trap 'rm -rf "$TMP"' EXIT HUP INT TERM

echo "== $SRC"
load_probe "$SRC" run.sh
if [ -f "$LITE" ]; then
    echo "== $LITE"
    load_probe "$LITE" e1-lite/start.sh
else
    echo "skip e1-lite/start.sh (not present under $BASE)"
fi

# Live board, informational: a real /proc/bus/input/devices must yield nodes that
# exist, otherwise the launcher would export dead channels.
if [ -r /proc/bus/input/devices ]; then
    E1_INPUT_TABLE=/proc/bus/input/devices
    export E1_INPUT_TABLE
    live_touch=$(input_nodes touch)
    live_keys=$(input_nodes key)
    echo "live probed touch=[$live_touch] keys=[$live_keys]"
fi

if [ "$rc" -eq 0 ]; then
    echo "input-probe: PASS"
else
    echo "input-probe: FAIL"
fi
exit "$rc"
