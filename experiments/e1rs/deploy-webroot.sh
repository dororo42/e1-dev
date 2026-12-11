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

# Two modes:
#
#   MODE=full (default)  replace the whole served tree from SRC, as before.
#   MODE=shim-only       restore only the Web MIDI half -- the shim file plus the
#                        <script> tag in the index.html the device is serving right
#                        now.  SRC is not read, nothing else is overwritten, and no
#                        webroot backup is pruned.  A mirror re-host is what dropped
#                        the shim the first time (index.html went back to the pristine
#                        crawl while selfcheck still asserted the file), so a repair
#                        must not be able to clobber a newer tree.
#
#   MODE=shim-only sh deploy-webroot.sh [SERIAL]
MODE=${MODE:-full}
SRC=${1:-/tmp/review-sd/shuffledrummer-offline}
SERIAL=${2:-}
if [ "$MODE" = shim-only ]; then
    # shim-only has no source argument in the documented form.  Accept an old
    # two-argument call too, but never mistake a bare serial for SRC.
    case "${1:-}" in
        '') [ -z "${2:-}" ] || SERIAL=${2:-} ;;
        *[!A-Za-z0-9]*) SRC=${1:-}; SERIAL=${2:-} ;;
        *) SERIAL=${1:-}; [ -z "${2:-}" ] || SRC=${2:-} ;;
    esac
fi
DST=/mnt/sdcard/e1-linux/shuffle/webroot
BAK=/mnt/sdcard/e1-linux/shuffle/webroot.bak-$(date +%Y%m%d-%H%M%S)
TGZ=e1-sd-webroot.tgz.$$
IDX=e1-sd-index.patched.$$
PO=e1-shimonly-orig.$$
PP=e1-shimonly-patch.$$
cleanup_tmps() { rm -f "$TGZ" "$IDX" "$PO" "$PP" 2>/dev/null || :; }
trap cleanup_tmps EXIT INT TERM
SHIM=${SHIM:-$(cd "$(dirname "$0")" && pwd)/web/e1-midi-shim.js}
TS=$(date +%Y%m%d-%H%M%S)

if [ "$MODE" != shim-only ] && [ ! -f "$SRC/index.html" ]; then
    echo "DEPLOY_FAIL no_index_in_src:$SRC"
    exit 1
fi
[ -f "$SHIM" ] || { echo "DEPLOY_FAIL no_shim:$SHIM"; exit 1; }

SHIM_HOST=$SHIM
case "$(uname -s 2>/dev/null || echo unknown)" in
    MINGW*|MSYS*|CYGWIN*)
        if command -v cygpath >/dev/null 2>&1; then
            SHIM_HOST=$(cygpath -w "$SHIM")
        fi
        ;;
esac

if [ -z "$SERIAL" ]; then
    ndev=$(adb devices | awk 'NR>1 && $2=="device"' | wc -l)
    [ "$ndev" -eq 1 ] || { echo "DEPLOY_FAIL adb_devices=$ndev"; exit 1; }
    SERIAL=$(adb devices | awk 'NR>1 && $2=="device" {print $1}')
fi
A="adb -s $SERIAL"

if [ "$MODE" = shim-only ]; then
    # Backup outside the served root (a file inside $DST would change the count the
    # full mode verifies) and keep the byte-identical guarantee for index.html: the
    # patched copy must reduce to the original once the tag is removed again.
    TS_SHIM=$(date +%Y%m%d-%H%M%S)
    BAK_SHIM=/mnt/sdcard/e1-linux/shuffle/index.html.bak-$TS_SHIM
    $A shell "[ -f $DST/index.html ] || { echo no_index_on_device; exit 1; }; cp -p $DST/index.html $BAK_SHIM" \
        || { echo "DEPLOY_FAIL shim_only_backup"; exit 1; }
    before=$(echo "$($A shell "find $DST -type f 2>/dev/null | wc -l")" | tr -d '\r')
    # Bare relative names, not /tmp: adb is a native binary, so under Git-Bash a
    # "/tmp/..." pull target lands outside the MSYS tree and the host python cannot
    # open it (the script then dies with no output under set -eu).  A bare name is
    # resolved against the shell's cwd by both the native adb and any host python.
    $A pull "$DST/index.html" "$PO" >/dev/null || { echo "DEPLOY_FAIL shim_only_pull"; exit 1; }
    # perl, not python3: on the Windows bench `python3` resolves to the Microsoft
    # Store app-execution alias, which exists for `command -v` but exits 49 without a
    # word, so the old python3 branch made MODE=shim-only die silently right after the
    # pull.  perl is in coreutils-equivalent supply on Linux, macOS and Git-Bash, and
    # Digest::MD5 is a core module, so both the insertion and the byte-clean proof run
    # without a third-party dependency.
    command -v perl >/dev/null 2>&1 || { echo "DEPLOY_FAIL no_perl_on_host"; exit 1; }
    perl -e '
        local $/;
        my ($src, $dst) = @ARGV;
        my $tag = q{<script src="/e1-midi-shim.js"></script>};
        open my $i, "<", $src or die "open $src: $!";
        binmode $i; my $d = do { local $/; <$i> }; close $i;
        if (index($d, $tag) >= 0) {
            print "shim_tag=already_present\n";
        } else {
            my $h = lc $d;
            my $at = index $h, "</head>";
            die "no </head> in the device index.html\n" if $at < 0;
            $d = substr($d, 0, $at) . $tag . substr($d, $at);
        }
        open my $o, ">", $dst or die "open $dst: $!";
        binmode $o; print $o $d; close $o;
    ' "$PO" "$PP" || { echo "DEPLOY_FAIL shim_only_patch"; exit 1; }
    perl -MDigest::MD5=md5_hex -e '
        local $/;
        my ($src, $dst) = @ARGV;
        my $tag = q{<script src="/e1-midi-shim.js"></script>};
        open my $i, "<", $src or die "open $src: $!";
        binmode $i; my $orig = do { local $/; <$i> }; close $i;
        open my $j, "<", $dst or die "open $dst: $!";
        binmode $j; my $pat = do { local $/; <$j> }; close $j;
        if (index($orig, $tag) >= 0) {
            # Already wired: the patch is a no-op, so demand byte identity.  Stripping
            # one tag and comparing (the inserted case) would fail here by construction,
            # which is what the first version of this block got wrong.
            if (md5_hex($pat) ne md5_hex($orig)) {
                die "DEPLOY_FAIL shim_only_rewrite_differs\n";
            }
            printf "patch_ok already_wired bytes=%d\n", length($orig);
        } else {
            (my $strip = $pat) =~ s/\Q$tag\E//;
            if (md5_hex($strip) ne md5_hex($orig)) {
                die "DEPLOY_FAIL shim_only_patch_not_byte_clean\n";
            }
            printf "patch_ok inserted orig_bytes=%d patched_bytes=%d\n",
                length($orig), length($pat);
        }
    ' "$PO" "$PP" || exit 1
    # SHIM_HOST is converted once near argument parsing so both modes behave the
    # same under Git-Bash.  The patched index is a bare relative name.
    $A push "$SHIM_HOST" "$DST/e1-midi-shim.js.new" >/dev/null \
        || { echo "DEPLOY_FAIL shim_only_push_shim:$SHIM_HOST"; exit 1; }
    $A push "$PP" "$DST/index.html.new" >/dev/null \
        || { echo "DEPLOY_FAIL shim_only_push_index"; exit 1; }
    $A shell "mv -f $DST/index.html.new $DST/index.html && mv -f $DST/e1-midi-shim.js.new $DST/e1-midi-shim.js && chmod 644 $DST/index.html $DST/e1-midi-shim.js" \
        || { echo "DEPLOY_FAIL shim_only_move"; exit 1; }
    rm -f "$PO" "$PP"   # also covered by the EXIT trap
    dev_index_md5=$($A shell "md5sum $DST/index.html" | tr -d '\r' | cut -d' ' -f1)
    dev_shim_md5=$($A shell "md5sum $DST/e1-midi-shim.js" | tr -d '\r' | cut -d' ' -f1)
    want_shim_md5=$(md5sum "$SHIM" | cut -d' ' -f1)
    [ "$dev_shim_md5" = "$want_shim_md5" ] || { echo "DEPLOY_FAIL shim_md5:dev=$dev_shim_md5 host=$want_shim_md5"; exit 1; }
    tags=$($A shell "grep -c 'e1-midi-shim.js' $DST/index.html" | tr -d '\r')
    [ "$tags" = 1 ] || { echo "DEPLOY_FAIL shim_tag_count=$tags"; exit 1; }
    after=$(echo "$($A shell "find $DST -type f | wc -l")" | tr -d '\r')
    echo "shim_only files_before=$before files_after=$after index_md5=$dev_index_md5 shim_md5=$dev_shim_md5 backup=$BAK_SHIM"
    echo "DEPLOY_OK shim-only"
    echo "next: sh /mnt/sdcard/e1-linux/e1web/shufflectl.sh stop && sh /mnt/sdcard/e1-linux/e1web/shufflectl.sh start"
    exit 0
fi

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
# Same perl path as shim-only: no Store-alias python3 and no absolute /tmp names
# handed to native adb.exe under Git-Bash.
command -v perl >/dev/null 2>&1 || { echo "DEPLOY_FAIL no_perl_on_host"; exit 1; }
perl -e '
    local $/;
    my ($src, $dst) = @ARGV;
    my $tag = q{<script src="/e1-midi-shim.js"></script>};
    open my $i, "<", $src or die "open $src: $!";
    binmode $i; my $d = do { local $/; <$i> }; close $i;
    if (index($d, $tag) < 0) {
        my $h = lc $d;
        my $at = index $h, "</head>";
        die "no </head> in index.html\n" if $at < 0;
        $d = substr($d, 0, $at) . $tag . substr($d, $at);
    }
    open my $o, ">", $dst or die "open $dst: $!";
    binmode $o; print $o $d; close $o;
' "$SRC/index.html" "$IDX" || { echo "DEPLOY_FAIL patch_index"; exit 1; }
$A push "$SHIM_HOST" "$DST/e1-midi-shim.js" >/dev/null
$A push "$IDX" "$DST/index.html" >/dev/null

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
        tags=$($A shell "grep -cF '<script src=\"/e1-midi-shim.js\"></script>' '$DST/index.html'" | tr -d '\r')
        [ "$tags" = 1 ] || { echo "MD5_FAIL index_shim_tag_count=$tags"; fail=1; }
        continue
    fi
    a=$(md5_host "$SRC/$rel")
    b=$(md5_dev "$DST/$rel")
    if [ "$a" = "$b" ]; then echo "md5_ok $rel $a"; else echo "MD5_FAIL $rel host=$a dev=$b"; fail=1; fi
done
[ "$fail" -eq 0 ] || { echo "DEPLOY_FAIL md5"; exit 1; }

echo "DEPLOY_OK files=$dev_count backup=$BAK ts=$TS"
echo "next: sh /mnt/sdcard/e1-linux/e1web/shufflectl.sh stop && sh /mnt/sdcard/e1-linux/e1web/shufflectl.sh start"
