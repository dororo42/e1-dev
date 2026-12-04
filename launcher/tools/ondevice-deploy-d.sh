#!/bin/sh
# Round-D deploy (runs ON the E1).  Pushed files:
#   /tmp/run.sh.new  /tmp/api.sh.new  /tmp/main.qml.new  /tmp/token-stub.js
# Backs up each target in place, installs, prints old/new md5, syntax-checks
# both shell scripts and runs an offscreen QML smoke test.
# Does NOT restart the launcher, the native UI or any engine: run.sh takes
# effect on the next launcher start, main.qml on the next qmlscene start,
# api.sh is spawned per request by inetd (so it is live immediately).
set -u
B=/mnt/sdcard/e1-linux/e1web
L=/userdata/system/launcher
TS=$(date +%Y%m%d-%H%M%S)
echo "TS=$TS"
free_kb=$(df -Pk /userdata 2>/dev/null | awk 'NR==2 {print $4}')
case "$free_kb" in ''|*[!0-9]*) echo "deploy_fail df_unreadable"; exit 1 ;; esac
[ "$free_kb" -ge 2048 ] || { echo "deploy_fail low_space:${free_kb}KB<2048"; exit 1; }
echo "== before"
md5sum "$B/api.sh" "$L/run.sh" "$L/qml/main.qml" 2>/dev/null || :

for f in "$B/api.sh" "$L/run.sh" "$L/qml/main.qml"; do
    [ -f "$f" ] && cp -f "$f" "$f.bak-$TS" || echo "backup $f failed"
done
# One backup generation only: delete older .bak-* and say exactly what went.
for f in "$B/api.sh" "$L/run.sh" "$L/qml/main.qml"; do
    n=0
    for b in $(ls -1dt "$f".bak-* 2>/dev/null); do
        n=$((n + 1))
        if [ "$n" -gt 1 ]; then rm -f "$b" && echo "pruned_backup=$b"; fi
    done
done

cp -f /tmp/api.sh.new   "$B/api.sh"       && chmod 755 "$B/api.sh"       || echo "install api failed"
cp -f /tmp/run.sh.new   "$L/run.sh"       && chmod 755 "$L/run.sh"       || echo "install run failed"
cp -f /tmp/main.qml.new "$L/qml/main.qml" && chmod 666 "$L/qml/main.qml" || echo "install qml failed"
sync

echo "== after"
md5sum "$B/api.sh" "$L/run.sh" "$L/qml/main.qml"
sh -n "$B/api.sh" && echo api_syntax_ok
sh -n "$L/run.sh" && echo run_syntax_ok
grep -q 'ensure_net' "$L/run.sh" && echo ensure_net_present
grep -q 'net_detail' "$B/api.sh" && echo net_detail_present

echo "== qml smoke (offscreen, 6s)"
rm -rf /tmp/qmlsmoke
mkdir -p /tmp/qmlsmoke
cp "$L/qml/main.qml" /tmp/qmlsmoke/
if [ -f /tmp/token-stub.js ]; then
    cp /tmp/token-stub.js /tmp/qmlsmoke/token.js
else
    printf '.pragma library\nvar TOK = "";\nvar IDLE = 300;\nvar TOOLS_TITLE = "x";\n' > /tmp/qmlsmoke/token.js
fi
cd /tmp/qmlsmoke || exit 0
QT_QPA_PLATFORM=offscreen qmlscene main.qml > /tmp/qml-smoke.log 2>&1 &
p=$!
sleep 6
kill "$p" 2>/dev/null
sleep 1
kill -9 "$p" 2>/dev/null
echo "smoke_lines=$(wc -l < /tmp/qml-smoke.log)"
cat /tmp/qml-smoke.log
cd / || :
rm -rf /tmp/qmlsmoke

echo "== ftp status"
sh "$B/ftpctl.sh" status 2>&1
rm -f /tmp/api.sh.new /tmp/run.sh.new /tmp/main.qml.new /tmp/token-stub.js
