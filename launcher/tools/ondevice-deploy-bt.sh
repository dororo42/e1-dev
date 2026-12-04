#!/bin/sh
# Deploy the BT bring-up round on the E1 (pushed as /tmp/*.new).
#   /tmp/run.sh.new    -> /userdata/system/launcher/run.sh  (ensure_bt)
#   /tmp/api.sh.new    -> /mnt/sdcard/e1-linux/e1web/api.sh (bt-up on demand,
#                         scan failure detail)
#   /tmp/bt-up.sh.new  -> /mnt/sdcard/e1-linux/e1web/bt-up.sh (locked, idempotent)
#   /tmp/drum.html.new -> /mnt/sdcard/e1-linux/e1web/drum.html (visible scan errors)
# Backs up targets, prints old/new md5, syntax-checks, then brings BT up
# once so the current launcher session gets it without a restart.
set -u
B=/mnt/sdcard/e1-linux/e1web
L=/userdata/system/launcher
TS=$(date +%Y%m%d-%H%M%S)
echo "TS=$TS"
free_kb=$(df -Pk /userdata 2>/dev/null | awk 'NR==2 {print $4}')
case "$free_kb" in ''|*[!0-9]*) echo "deploy_fail df_unreadable"; exit 1 ;; esac
[ "$free_kb" -ge 2048 ] || { echo "deploy_fail low_space:${free_kb}KB<2048"; exit 1; }
echo "== before"
md5sum "$B/api.sh" "$B/bt-up.sh" "$B/drum.html" "$L/run.sh" 2>/dev/null || :
for f in "$B/api.sh" "$B/bt-up.sh" "$B/drum.html" "$L/run.sh"; do
    [ -f "$f" ] && cp -f "$f" "$f.bak-$TS" || :
done
for f in "$B/api.sh" "$B/bt-up.sh" "$B/drum.html" "$L/run.sh"; do
    n=0
    for b in $(ls -1dt "$f".bak-* 2>/dev/null); do
        n=$((n + 1))
        if [ "$n" -gt 1 ]; then rm -f "$b" && echo "pruned_backup=$b"; fi
    done
done
cp -f /tmp/api.sh.new    "$B/api.sh"    && chmod 755 "$B/api.sh"    || echo "install api failed"
cp -f /tmp/bt-up.sh.new  "$B/bt-up.sh"  && chmod 755 "$B/bt-up.sh"  || echo "install bt-up failed"
cp -f /tmp/drum.html.new "$B/drum.html" && chmod 644 "$B/drum.html" || echo "install drum failed"
cp -f /tmp/run.sh.new    "$L/run.sh"    && chmod 755 "$L/run.sh"    || echo "install run failed"
sync
echo "== after"
md5sum "$B/api.sh" "$B/bt-up.sh" "$B/drum.html" "$L/run.sh"
sh -n "$B/api.sh" && echo api_syntax_ok
sh -n "$B/bt-up.sh" && echo btup_syntax_ok
sh -n "$L/run.sh" && echo run_syntax_ok
grep -q ensure_bt "$L/run.sh" && echo ensure_bt_present
grep -q bt-up.sh "$B/api.sh" && echo api_btup_hook_present
grep -q 'function btPost' "$B/drum.html" && echo drum_scan_error_ui_present
echo "== bt up now"
sh "$B/bt-up.sh"
echo "bt_rc=$?"
sleep 2
hciconfig -a 2>&1 | head -12
hcitool dev 2>&1
ps | grep -E "[r]tk_hciattach|[b]luetoothd"
echo "== bt log"
tail -10 /tmp/e1-bt.log 2>/dev/null
rm -f /tmp/api.sh.new /tmp/bt-up.sh.new /tmp/drum.html.new /tmp/run.sh.new
