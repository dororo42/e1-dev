#!/bin/sh
# Deploy the shuffledrummer-offline web tree into the E1 ShuffleDrummer
# webroot, add the Web MIDI shim script tag, verify count + md5.
#
#   sh deploy-webroot.sh [SRC_DIR] [SERIAL]
#
# Defaults: SRC=/tmp/review-sd/shuffledrummer-offline, SERIAL from
# `adb devices` when exactly one device is attached.  Requires adb on the
# host; nothing on the device is rebooted.  e1rs is restarted by the caller
# via shufflectl.sh stop/start.
#
# NOTE: the original page is domain-locked in src/main.js to
# shuffledrummer.com / www.shuffledrummer.com / localhost / 127.0.0.1 and
# replaces itself with an "unauthorized copy" notice on any other hostname.
# This script does not touch that check; the tree only renders on the
# vendor-allowed localhost/127.0.0.1 entry (e.g. adb forward to 18090).
set -eu

SRC=${1:-/tmp/review-sd/shuffledrummer-offline}
DST=/mnt/sdcard/e1-linux/shuffle/webroot
BAK=/mnt/sdcard/e1-linux/shuffle/webroot.bak-$(date +%Y%m%d-%H%M%S)
TGZ=/tmp/e1-sd-webroot.tgz
SHIM=${SHIM:-$(cd "$(dirname "$0")" && pwd)/web/e1-midi-shim.js}
TS=$(date +%Y%m%d-%H%M%S)

[ -f "$SRC/index.html" ] || { echo "DEPLOY_FAIL no_index_in_src:$SRC"; exit 1; }
[ -f "$SHIM" ] || { echo "DEPLOY_FAIL no_shim:$SHIM"; exit 1; }

if [ "${2:-}" ]; then
    SERIAL=$2
else
    ndev=$(adb devices | awk 'NR>1 && $2=="device"' | wc -l)
    [ "$ndev" -eq 1 ] || { echo "DEPLOY_FAIL adb_devices=$ndev"; exit 1; }
    SERIAL=$(adb devices | awk 'NR>1 && $2=="device" {print $1}')
fi
A="adb -s $SERIAL"

host_count=$(find "$SRC" -type f | wc -l)
host_bytes=$(du -sb "$SRC" | awk '{print $1}')
echo "src=$SRC files=$host_count bytes=$host_bytes serial=$SERIAL"

# Space check: new tree + 20% + a full copy of the current tree (the single
# backup) + reserve.  The old backup is pruned later, after the new one exists.
free_kb=$($A shell "df -Pk $DST 2>/dev/null | awk 'NR==2 {print \$4}'" | tr -d '\r')
old_kb=$($A shell "du -sk $DST 2>/dev/null | awk '{print \$1}'" | tr -d '\r')
case "$old_kb" in ''|*[!0-9]*) old_kb=0 ;; esac
need_kb=$(( (host_bytes / 1024) * 12 / 10 + old_kb + 2048 ))
case "$free_kb" in ''|*[!0-9]*) echo "DEPLOY_FAIL df_unreadable"; exit 1 ;; esac
[ "$free_kb" -ge "$need_kb" ] || { echo "DEPLOY_FAIL low_space:${free_kb}KB<$need_kb"; exit 1; }
echo "free_kb=$free_kb need_kb=$need_kb old_kb=$old_kb"

# Back up whatever is there now (the placeholder/previous tree), outside the
# served root so it never shows up as a file of the site.
$A shell "if [ -d $DST ] && [ -n \"\$(ls -A $DST 2>/dev/null)\" ]; then mkdir -p $BAK && cp -a $DST/. $BAK/; fi; mkdir -p $DST"
echo "backup=$BAK"
# Keep only the newest webroot backup; log every deletion by path.
$A shell "n=0; for b in \$(ls -1dt ${DST}.bak-* 2>/dev/null); do n=\$((n+1)); if [ \$n -gt 1 ]; then rm -rf \"\$b\" && echo pruned_backup=\$b || echo prune_backup_failed=\$b; fi; done"

# One tar stream is much faster than 637 individual adb pushes.
tar -czf "$TGZ" -C "$SRC" .
$A push "$TGZ" /tmp/e1-sd-webroot.tgz >/dev/null
$A shell "gzip -dc /tmp/e1-sd-webroot.tgz | tar -xf - -C $DST && rm -f /tmp/e1-sd-webroot.tgz"

# Shim + patched index (insert once, keep the rest of the file byte-identical).
$A push "$SHIM" "$DST/e1-midi-shim.js" >/dev/null
python3 - "$SRC/index.html" /tmp/e1-sd-index.patched.html <<'PY'
import sys
src, dst = sys.argv[1], sys.argv[2]
data = open(src, "rb").read()
tag = b'<script src="/e1-midi-shim.js"></script>'
if tag not in data:
    i = data.lower().find(b"</head>")
    if i < 0:
        sys.exit("no </head> in index.html")
    data = data[:i] + tag + data[i:]
open(dst, "wb").write(data)
PY
$A push /tmp/e1-sd-index.patched.html "$DST/index.html" >/dev/null
rm -f /tmp/e1-sd-index.patched.html

# ---- verification ---------------------------------------------------------
dev_count=$($A shell "find $DST -type f | wc -l" | tr -d '\r')
want_count=$((host_count + 1))   # + e1-midi-shim.js
[ "$dev_count" -eq "$want_count" ] || { echo "DEPLOY_FAIL count:${dev_count}!=${want_count}"; exit 1; }
echo "files_ok=$dev_count"

md5_host() { md5sum "$1" | cut -d' ' -f1; }
md5_dev() { $A shell "md5sum '$1'" | tr -d '\r' | cut -d' ' -f1; }

fail=0
for rel in index.html e1-midi-shim.js $(cd "$SRC" && ls src/main.js styles/*.css 2>/dev/null | head -2) \
           $(cd "$SRC" && find "assets/DRUMS KIT" -type f -name '*.wav' -o -name '*.WAV' 2>/dev/null | head -1); do
    [ -f "$SRC/$rel" ] || continue
    if [ "$rel" = index.html ]; then
        # index.html is patched on purpose; compare only the shim tag presence.
        $A shell "grep -q 'e1-midi-shim.js' '$DST/index.html'" >/dev/null \
            || { echo "MD5_FAIL index_missing_shim"; fail=1; }
        continue
    fi
    a=$(md5_host "$SRC/$rel")
    b=$(md5_dev "$DST/$rel")
    if [ "$a" = "$b" ]; then echo "md5_ok $rel $a"; else echo "MD5_FAIL $rel host=$a dev=$b"; fail=1; fi
done
[ "$fail" -eq 0 ] || { echo "DEPLOY_FAIL md5"; exit 1; }

echo "DEPLOY_OK files=$dev_count backup=$BAK ts=$TS"
echo "next: sh /mnt/sdcard/e1-linux/e1web/shufflectl.sh stop && sh /mnt/sdcard/e1-linux/e1web/shufflectl.sh start"
