#!/bin/sh
# Explicit evdev regression against the on-screen launcher, not a QtTest mock.
set -eu
Q=${1:?expected launcher PID required}
check_live() {
    [ "$(pidof qmlscene)" = "$Q" ] || { echo 'FAIL: launcher PID changed'; exit 1; }
    [ ! -e /tmp/e1launcher.session-native ] && [ ! -e /tmp/e1launcher.skip ]
    for p in $(pidof SogouE1 2>/dev/null || :); do
        [ "$(readlink /proc/$p/exe 2>/dev/null || :)" != /usr/bin/SogouE1 ] || {
            echo "FAIL: actual native pid=$p"; exit 1;
        }
    done
    awk -v p="$Q" '$2 == p && $4 == "y" {ok=1} END {exit !ok}' /sys/kernel/debug/dri/0/clients
}
nav() {
    expected=$1; shift
    check_live
    start=$(wc -l < /tmp/e1launcher.log)
    /tmp/e1-input-check --swipe "$@"
    # Wait for the real Flickable inertia + 160 ms snap animation.
    sleep 1
    check_live
    awk -v n="$start" -v want="$expected" 'NR > n && /\[nav\]/ {last=$0}
        END {print "NAV " last; exit last != "qml: [nav] page=" want " offset=" (want == 1 ? 0 : 320)}' /tmp/e1launcher.log
}
check_live
before=$(wc -l < /tmp/e1launcher.log)
i=0
while [ "$i" -lt 5 ]; do
    nav 1 30 260 280 260 500
    nav 0 280 80 30 80 500
    i=$((i+1))
done
nav 1 30 260 280 260 500
for target in '140 80' '180 80' '160 200' '145 120'; do
    check_live
    # Intentional word splitting supplies the two tested coordinates.
    /tmp/e1-input-check --roundtrip 160 80 $target 250
    sleep 1
    check_live
    echo "ROUNDTRIP_NO_EXIT target=$target pid=$Q"
done
nav 0 280 80 30 80 500
check_live
awk -v n="$before" 'NR > n && /\[exit\]/ {exits++} END {print "unexpected_exits=" (exits+0); exit exits > 0}' /tmp/e1launcher.log
awk -v n="$before" 'NR > n && /TypeError|ReferenceError|SyntaxError|is not a type/ {errors++} END {print "qml_errors=" (errors+0); exit errors > 0}' /tmp/e1launcher.log
md5sum -c /userdata/system/launcher/backup-swipe-20261205-142420/startup.md5
printf 'LIVE_PASS full_swipes=12 roundtrips=4 unchanged_pid=%s drm_master=y native_binary=0 final_page=home\n' "$Q"
