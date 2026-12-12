#!/bin/sh
# bt-up.sh - bring the E1 Bluetooth stack up without the native SogouE1 app.
#
# Native boots run exactly these pieces (seen in the Nov-29 process baseline):
#   rtk_hciattach -n -s 115200 /dev/ttyS4 rtk_h5
#   /usr/libexec/bluetooth/bluetoothd -C -n -d -E
# and the vendor rfkill gate must be unblocked first.  In launcher mode that
# app never runs, so hci0 is absent, rfkill stays soft-blocked and every
# bluetoothctl scan in drum/PicoLoop dies silently.
#
# Read-only with respect to configuration: no file under /etc or /data is
# written, an already running daemon is reused, and nothing is stopped.
# Idempotent.  Prints key=value lines; exit 0 when hci0 exists.
set -u
PATH=/usr/sbin:/sbin:/usr/bin:/bin:${PATH:-}
export PATH
LOG=${E1_BT_LOG:-/tmp/e1-bt.log}
touch "$LOG" 2>/dev/null || LOG=/dev/null
# P0-2: this log takes every rtk_hciattach/bluetoothd line, and it is written by
# a daemon that is detached from this script, so cap it here on entry (and after
# the daemon starts) instead of depending on a caller that may never run.
# Self-contained on purpose: bt-up.sh must work before any other e1web file is
# deployed.  In place, newest tail kept -- rtk_hciattach appends to this inode.
BT_LOG_MAX=${E1_BT_LOG_MAX:-262144}
BT_LOG_KEEP=${E1_BT_LOG_KEEP:-65536}
case "$BT_LOG_MAX" in ''|*[!0-9]*) BT_LOG_MAX=262144 ;; esac
case "$BT_LOG_KEEP" in ''|*[!0-9]*) BT_LOG_KEEP=65536 ;; esac
cap_bt_log() {
    bz=$(wc -c <"$LOG" 2>/dev/null || echo 0)
    case "$bz" in ''|*[!0-9]*) return 0 ;; esac
    [ "$bz" -gt "$BT_LOG_MAX" ] || return 0
    bt_tmp=/tmp/.e1btcap.$$
    if tail -c "$BT_LOG_KEEP" "$LOG" >"$bt_tmp" 2>/dev/null; then
        cat "$bt_tmp" >"$LOG" 2>/dev/null || :
    fi
    rm -f "$bt_tmp" 2>/dev/null || :
}
cap_bt_log

have_hci() { [ -e /sys/class/bluetooth/hci0 ]; }
bt_on() {
    command -v rfkill >/dev/null 2>&1 && rfkill unblock bluetooth >/dev/null 2>&1 || :
    if [ -e /sys/class/rfkill/rfkill0/state ]; then
        [ "$(cat /sys/class/rfkill/rfkill0/state 2>/dev/null || :)" = 1 ] \
            || echo 1 >/sys/class/rfkill/rfkill0/state 2>/dev/null || :
    fi
}

# The N_HCI line discipline lives in hci_uart.ko.  Native SogouE1 loads it;
# a launcher-only boot does not, and rtk_hciattach then aborts with
# "Can't set line discipline 22, Invalid argument" and hci0 never appears.
ensure_ldisc() {
    grep -q 'n_hci' /proc/tty/ldiscs 2>/dev/null && return 0
    for m in /usr/lib/modules/hci_uart.ko /lib/modules/hci_uart.ko; do
        [ -f "$m" ] || continue
        insmod "$m" >/dev/null 2>&1 || :
        grep -q 'n_hci' /proc/tty/ldiscs 2>/dev/null && return 0
    done
    echo "[bt] no n_hci ldisc (hci_uart.ko missing?)" >>"$LOG"
    return 1
}

start_attach() {
    pidof rtk_hciattach >/dev/null 2>&1 && return 0
    [ -x /usr/bin/rtk_hciattach ] || return 0
    echo "[bt] start rtk_hciattach $(date '+%T')" >>"$LOG"
    if command -v setsid >/dev/null 2>&1; then
        setsid sh -c 'exec /usr/bin/rtk_hciattach -n -s 115200 /dev/ttyS4 rtk_h5' \
            >>"$LOG" 2>&1 </dev/null &
    else
        /usr/bin/rtk_hciattach -n -s 115200 /dev/ttyS4 rtk_h5 >>"$LOG" 2>&1 </dev/null &
    fi
}

wait_hci() {
    n=0
    while ! have_hci && [ "$n" -lt 12 ]; do
        sleep 1
        n=$((n + 1))
    done
    have_hci
}

# A chip left half-initialised by an earlier aborted attach answers no H5
# sync ("OP_H5_SYNC Transmission timeout"); toggling the rfkill power gate
# resets it.
power_cycle() {
    [ -e /sys/class/rfkill/rfkill0/state ] || return 0
    echo 0 >/sys/class/rfkill/rfkill0/state 2>/dev/null
    sleep 1
    echo 1 >/sys/class/rfkill/rfkill0/state 2>/dev/null
    sleep 1
}

# api.sh can be hit twice within one second (scan + connect taps), and two
# rtk_hciattach processes racing on /dev/ttyS4 is worse than waiting.  mkdir is
# the atomic primitive every busybox has; a lock whose owner is gone is stale.
LOCK=${E1_BT_LOCK:-/tmp/e1-bt.lock}
if ! mkdir "$LOCK" 2>/dev/null; then
    lp=$(cat "$LOCK/pid" 2>/dev/null || :)
    if [ -z "$lp" ]; then
        # Owner may be between mkdir and its pid write; give it a moment.
        sleep 1
        lp=$(cat "$LOCK/pid" 2>/dev/null || :)
    fi
    case "$lp" in
        ''|*[!0-9]*) rm -rf "$LOCK" ;;
        *) kill -0 "$lp" 2>/dev/null || rm -rf "$LOCK" ;;
    esac
    if ! mkdir "$LOCK" 2>/dev/null; then
        # Another instance is doing the work; wait for its result.
        n=0
        while [ ! -e /sys/class/bluetooth/hci0 ] && [ "$n" -lt 20 ]; do
            sleep 1
            n=$((n + 1))
        done
        bp=$(pidof bluetoothd 2>/dev/null | awk '{print $1}')
        if [ -e /sys/class/bluetooth/hci0 ] && [ -n "$bp" ]; then
            printf 'hci0=1\nbluetoothd=%s\n' "$bp"
            exit 0
        fi
        printf 'hci0=%s\nbluetoothd=%s\n' \
            "$([ -e /sys/class/bluetooth/hci0 ] && echo 1 || echo 0)" "${bp:-0}"
        exit 1
    fi
fi
printf '%s\n' "$$" >"$LOCK/pid"
trap 'rm -rf "$LOCK"' EXIT INT TERM

if ! have_hci; then
    bt_on
    ensure_ldisc || :
    start_attach
    if ! wait_hci; then
        # Recover a controller stuck without H5 sync after an earlier abort.
        for p in $(pidof rtk_hciattach 2>/dev/null); do kill -9 "$p" 2>/dev/null; done
        power_cycle
        start_attach
        wait_hci || :
    fi
fi

if have_hci; then
    hciconfig hci0 up >/dev/null 2>&1 || :
    if ! pidof bluetoothd >/dev/null 2>&1 && [ -x /usr/libexec/bluetooth/bluetoothd ]; then
        echo "[bt] start bluetoothd $(date '+%T')" >>"$LOG"
        start-stop-daemon --start --quiet --background \
            --exec /usr/libexec/bluetooth/bluetoothd -- -C -n -d -E >>"$LOG" 2>&1 || :
        n=0
        while ! pidof bluetoothd >/dev/null 2>&1 && [ "$n" -lt 5 ]; do
            sleep 1
            n=$((n + 1))
        done
    fi
    if pidof bluetoothd >/dev/null 2>&1 && command -v bluetoothctl >/dev/null 2>&1; then
        bluetoothctl --timeout 3 power on >/dev/null 2>&1 || :
    fi
    # bluetoothd runs with -d (debug) on this build and its output is appended
    # here for as long as the daemon lives; one more cap after the start, and
    # launcher/run.sh keeps trimming it while the UI is up.
    cap_bt_log
fi

bp=$(pidof bluetoothd 2>/dev/null | awk '{print $1}')
if have_hci && [ -n "$bp" ]; then
    printf 'hci0=1\nbluetoothd=%s\n' "$bp"
    exit 0
fi
printf 'hci0=%s\nbluetoothd=%s\n' "$(have_hci && echo 1 || echo 0)" "${bp:-0}"
exit 1
