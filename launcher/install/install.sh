#!/bin/sh
# On-device installer for the E1 launcher/web payload.
#   sh install.sh <stage_dir>
#
# Order: single-instance lock -> firmware identity -> free space -> payload
# manifest -> backup -> atomic replace -> post-install verification
# (installed hashes, key strings, port 18080 listener).  Any failure rolls the
# targets back from the backup directory.  Nothing is rebooted or stopped.
#
# E1_ROOT is a test hook: it prefixes every device path so the same script can
# be exercised against a fake root on the build host.  With E1_ROOT set, the
# /proc mount and listener checks are reported as skipped.
set -u

STAGE=${1:-}
RECOVER_ONLY=0
if [ "$STAGE" = --recover ]; then
    RECOVER_ONLY=1
    STAGE=
else
    [ -n "$STAGE" ] && [ -d "$STAGE" ] || { echo "INSTALL_FAIL stage_missing"; exit 2; }
fi
ROOT=${E1_ROOT:-}
TS=$(date +%Y%m%d-%H%M%S)
LOCK=${E1_LOCK:-/tmp/e1-install.lock}
FILES_TSV=$STAGE/files.tsv
MANIFEST=$STAGE/manifest.sha256
TXN_DIR=$ROOT/userdata/e1-install-txn
TXN_PENDING=$TXN_DIR/pending
TXN_PROGRESS=$TXN_DIR/progress.tsv
OK=0
BACKUP=
LOCK_MODE=
LOCKDIR=
LOCK_NONCE=
lock_starttime() {
    [ -r "/proc/$1/stat" ] || return 1
    sed 's/^.*) //' "/proc/$1/stat" 2>/dev/null | awk '{print $20}' | grep -E '^[0-9]+$' | head -1
}

lock_publish() {
    LOCK_NONCE=$(date +%s)$$$(awk 'BEGIN{srand();print int(rand()*1000000)}')
    [ -n "$LOCK_NONCE" ] || return 1
    ( set -C; printf '%s\n' "$$" >"$LOCKDIR/pid" ) 2>/dev/null || return 1
    ( set -C; printf 'pid %s\nstart %s\nowner %s\nnonce %s\n' \
        "$$" "$(lock_starttime "$$" || :)" "$(date +%s)" "$LOCK_NONCE" \
        >"$LOCKDIR/owner" ) 2>/dev/null || return 1
}

say() { printf '%s\n' "$*"; }
fail() { printf 'INSTALL_FAIL %s\n' "$*"; exit 1; }

# Defaults from the stub, overridable for tests and for a deliberate re-pin.
if [ -f "$STAGE/target.conf" ]; then
    # shellcheck disable=SC1090
    . "$STAGE/target.conf"
fi
EXPECT_VERSION=${E1_EXPECT_VERSION:-${EXPECT_VERSION:-}}
EXPECT_SHA=${E1_EXPECT_SOGOUE1_SHA256:-${EXPECT_SOGOUE1_SHA256:-}}
MIN_KB=${E1_MIN_USERDATA_KB:-${MIN_USERDATA_KB:-2048}}
NSD_KB=${E1_MIN_SDCARD_KB:-${MIN_SDCARD_KB:-10240}}
PORT=${E1_PORT:-${PORT:-18080}}

restore_backup() {
    [ -n "$BACKUP" ] && [ -d "$BACKUP" ] || return 0
    while IFS='|' read -r f dest mode existed old_sha; do
        case "$dest" in ''|'#'*) continue ;; esac
        d=$ROOT$dest
        if [ "$existed" = 1 ]; then
            src="$BACKUP/files$dest"
            got=$(sha256sum "$src" 2>/dev/null | cut -d' ' -f1)
            if [ "$got" != "$old_sha" ]; then
                say "ROLLBACK_FAIL backup_corrupt:$dest"
                continue
            fi
            if cp -p "$src" "$d.tmp.$$" 2>/dev/null; then
                mv -f "$d.tmp.$$" "$d" || say "ROLLBACK_FAIL $dest"
            else
                say "ROLLBACK_FAIL $dest"
            fi
        else
            rm -f "$d"
        fi
    done <"$BACKUP/plan.tsv"
}

# A SIGKILL or power loss skips the EXIT trap, so the persistent pending marker
# is the only record that a multi-file replacement was interrupted.  Recovering
# always restores the whole backup (all-old), never a half-new mix.
recover_pending() {
    [ -f "$TXN_PENDING" ] || return 0
    b=$(sed -n 's/^backup=//p' "$TXN_PENDING" | head -1)
    case "$b" in
        "$ROOT/userdata/e1-install-backup/"*)
            [ -f "$b/plan.tsv" ] || fail "recovery_plan_missing:$b"
            ;;
        *) fail "recovery_bad_backup:$b" ;;
    esac
    say "== recovery from=$b"
    BACKUP=$b
    restore_backup
    rm -f "$TXN_PENDING" "$TXN_PROGRESS"
    sync 2>/dev/null || :
    say "INSTALL_RECOVERED from=$b"
}

finish() {
    rc=$?
    if [ "$OK" -ne 1 ]; then
        say "== rollback"
        restore_backup
        [ -n "$BACKUP" ] && say "ROLLED_BACK $BACKUP"
    fi
    if [ "$OK" -ne 1 ]; then
        rm -f "$TXN_PENDING" "$TXN_PROGRESS"
    fi
    if [ "$LOCK_MODE" = mkdir ] && [ -n "$LOCKDIR" ]; then
        if [ -z "$LOCK_NONCE" ] || \
           [ "$(sed -n 's/^nonce //p' "$LOCKDIR/owner" 2>/dev/null | head -1)" = "$LOCK_NONCE" ]; then
            rm -rf "$LOCKDIR"
        fi
    fi
    exit "$rc"
}
trap finish EXIT

# ---- single instance ------------------------------------------------------
if [ -z "$ROOT" ] && command -v flock >/dev/null 2>&1; then
    exec 9>"$LOCK" || fail lock_open
    flock -xn 9 || fail another_install_running
    LOCK_MODE=flock
else
    LOCKDIR=$LOCK.d
    if ! mkdir "$LOCKDIR" 2>/dev/null; then
        lp=$(cat "$LOCKDIR/pid" 2>/dev/null || :)
        [ -n "$lp" ] || { lp=$(sed -n 's/^pid //p' "$LOCKDIR/owner" 2>/dev/null | head -1); }
        case "$lp" in ''|*[!0-9]*) fail lock_owner_unpublished ;; esac
        if kill -0 "$lp" 2>/dev/null; then
            saved=$(sed -n 's/^start //p' "$LOCKDIR/owner" 2>/dev/null | head -1)
            cur=$(lock_starttime "$lp" || :)
            if [ -z "$saved" ] || { [ -n "$cur" ] && [ "$saved" = "$cur" ]; }; then
                fail another_install_running
            fi
        fi
        stamp=$(sed -n 's/^owner //p' "$LOCKDIR/owner" 2>/dev/null | head -1)
        case "$stamp" in ''|*[!0-9]*) fail lock_owner_unpublished ;; esac
        age=$(( $(date +%s) - stamp ))
        # A SIGKILL or power loss cannot run the EXIT trap to remove the lock.
        # When recovering a pending transaction (or --recover), a dead owner
        # may be taken over immediately; a live owner always wins.
        if [ "$RECOVER_ONLY" -eq 1 ] || [ -f "$TXN_PENDING" ]; then
            kill -0 "$lp" 2>/dev/null && fail another_install_running
        else
            [ "$age" -ge 10 ] || fail lock_owner_unpublished
        fi
        q="$LOCKDIR.quarantine.$$.$(date +%s)"
        mv "$LOCKDIR" "$q" 2>/dev/null || fail another_install_running
        rm -rf "$q" 2>/dev/null || :
        mkdir "$LOCKDIR" 2>/dev/null || fail another_install_running
    fi
    lock_publish || { rm -rf "$LOCKDIR"; fail lock_owner_unpublished; }
    LOCK_MODE=mkdir
fi
say "== lock=$LOCK_MODE ts=$TS root=${ROOT:-/}"

# Any pending transaction from a killed install is resolved before a new
# install starts (and also when invoked explicitly as `install.sh --recover`).
recover_pending
if [ "$RECOVER_ONLY" -eq 1 ]; then
    OK=1
    exit 0
fi

# ---- firmware identity ----------------------------------------------------
[ -n "$EXPECT_VERSION" ] || fail expected_version_unset
[ -n "$EXPECT_SHA" ] || fail expected_sha256_unset
INFO=$ROOT/etc/sogou/system_version.info
[ -f "$INFO" ] || fail no_system_version_info
have_ver=$(sed -n 's/.*"system_version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$INFO" | head -1)
[ "$have_ver" = "$EXPECT_VERSION" ] || fail "firmware_version:$have_ver!=$EXPECT_VERSION"
[ -f "$ROOT/usr/bin/SogouE1" ] || fail no_sogoue1
have_sha=$(sha256sum "$ROOT/usr/bin/SogouE1" | cut -d' ' -f1)
[ "$have_sha" = "$EXPECT_SHA" ] || fail "firmware_sha256:$have_sha"
say "firmware=ok version=$have_ver"

# ---- layout and space -----------------------------------------------------
if [ -z "$ROOT" ]; then
    grep -q '[[:space:]]/mnt/sdcard[[:space:]]' /proc/mounts \
        || fail sdcard_not_mounted
fi
for d in /userdata/system/launcher /userdata/system/launcher/qml \
         /mnt/sdcard/e1-linux/e1web \
         /mnt/sdcard/e1-linux/shuffle /mnt/sdcard/e1-linux/shuffle/webroot; do
    mkdir -p "$ROOT$d" || fail "mkdir:$d"
    [ -w "$ROOT$d" ] || fail "not_writable:$d"
done
free_kb=$(df -Pk "$ROOT/userdata" | awk 'NR==2 {print $4}')
case "$free_kb" in ''|*[!0-9]*) fail "df_unreadable" ;; esac
free_sd=$(df -Pk "$ROOT/mnt/sdcard" 2>/dev/null | awk 'NR==2 {print $4}')
case "$free_sd" in ''|*[!0-9]*) free_sd=0 ;; esac
# Split the budget by destination filesystem.  The launcher lives on
# /userdata (small, ~1 GB) while the webroot goes to /mnt/sdcard (~27 GB);
# one combined check let a huge sdcard payload pass on the wrong fs, or a
# small userdata payload pass while the sdcard was nearly full.  Each side
# needs payload + the backup copy of the file it replaces + its own reserve.
fs_of() {
    case "$1" in /mnt/sdcard/*) printf 'sdcard' ;; *) printf 'userdata' ;; esac
}
payload_u=0
payload_s=0
backup_u=0
backup_s=0
while IFS='|' read -r f dest _mode; do
    case "$dest" in ''|'#'*) continue ;; esac
    k=$(du -sk "$STAGE/$f" 2>/dev/null | awk '{print $1}')
    case "$k" in ''|*[!0-9]*) k=0 ;; esac
    if [ "$(fs_of "$dest")" = sdcard ]; then
        payload_s=$((payload_s + k))
    else
        payload_u=$((payload_u + k))
    fi
    [ -e "$ROOT$dest" ] || continue
    k=$(du -sk "$ROOT$dest" 2>/dev/null | awk '{print $1}')
    case "$k" in ''|*[!0-9]*) k=0 ;; esac
    if [ "$(fs_of "$dest")" = sdcard ]; then
        backup_s=$((backup_s + k))
    else
        backup_u=$((backup_u + k))
    fi
done <"$FILES_TSV"
# Backups always live on /userdata even for sdcard payloads; both backup_u and
# backup_s therefore consume userdata space, while sdcard only needs its own
# payload and reserve.
need_u=$((payload_u + backup_u + backup_s + MIN_KB))
need_s=$((payload_s + NSD_KB))
[ "$free_kb" -ge "$need_u" ] || fail "low_space_userdata:${free_kb}KB<${need_u}KB(payload=${payload_u}+backup=${backup_u}+backup_sd=${backup_s}+reserve=${MIN_KB})"
[ "$free_sd" -ge "$need_s" ] || fail "low_space_sdcard:${free_sd}KB<${need_s}KB(payload=${payload_s}+reserve=${NSD_KB})"
say "free_userdata_kb=$free_kb need_userdata_kb=$need_u free_sdcard_kb=$free_sd need_sdcard_kb=$need_s payload_userdata_kb=$payload_u payload_sdcard_kb=$payload_s backup_userdata_kb=$backup_u backup_sdcard_kb=$backup_s"

# ---- payload manifest -----------------------------------------------------
[ -f "$FILES_TSV" ] || fail files_tsv_missing
[ -f "$MANIFEST" ] || fail manifest_missing
n=0
while read -r h f; do
    [ -n "$f" ] || continue
    [ -f "$STAGE/$f" ] || fail "payload_missing:$f"
    got=$(sha256sum "$STAGE/$f" | cut -d' ' -f1)
    [ "$got" = "$h" ] || fail "payload_hash:$f"
    n=$((n + 1))
done <"$MANIFEST"
want=$(wc -l <"$FILES_TSV")
[ "$n" -eq "$want" ] || fail "payload_count:$n!=$want"
say "payload=ok files=$n"

# ---- backup plan ----------------------------------------------------------
BACKUP=$ROOT/userdata/e1-install-backup/$TS
mkdir -p "$BACKUP" || fail backup_dir
: >"$BACKUP/plan.tsv"
while IFS='|' read -r f dest mode; do
    case "$dest" in ''|'#'*) continue ;; esac
    d=$ROOT$dest
    if [ -e "$d" ]; then
        mkdir -p "$BACKUP/files$(dirname "$dest")" || fail backup_mkdir
        cp -p "$d" "$BACKUP/files$dest" || fail "backup_copy:$dest"
        existed=1
        old_sha=$(sha256sum "$BACKUP/files$dest" | cut -d' ' -f1)
    else
        existed=0
        old_sha=
    fi
    printf '%s|%s|%s|%s|%s\n' "$f" "$dest" "$mode" "$existed" "$old_sha" >>"$BACKUP/plan.tsv"
done <"$FILES_TSV"
say "backup=$BACKUP"

# Only the latest complete backup is kept.  Pruning happens after the new
# backup is complete, so a failed install still has this one to roll back to.
prune_backups() {
    bdir=$ROOT/userdata/e1-install-backup
    [ -d "$bdir" ] || return 0
    n=0
    for d in $(ls -1dt "$bdir"/* 2>/dev/null); do
        [ -d "$d" ] || continue
        n=$((n + 1))
        if [ "$n" -gt 1 ]; then
            rm -rf "$d" || say "prune_backup_failed=$d"
            say "pruned_backup=$d"
        fi
    done
}
prune_backups

# ---- install --------------------------------------------------------------
# The pending marker is written and synced before the first replacement; a
# crash at any boundary leaves it behind so the next install/reboot recovers
# the whole backup instead of a mixed version.
mkdir -p "$TXN_DIR" || fail txn_dir
printf 'backup=%s\n' "$BACKUP" >"$TXN_PENDING"
: >"$TXN_PROGRESS"
sync 2>/dev/null || :
n=0
while IFS='|' read -r f dest mode; do
    case "$dest" in ''|'#'*) continue ;; esac
    d=$ROOT$dest
    # mkdir -p so a payload may land in a directory the mirror (or a fresh
    # board) does not have yet; without it the whole run fails on install_copy.
    mkdir -p "$(dirname "$d")" || fail "mkdir_parent:$dest"
    cp "$STAGE/$f" "$d.tmp.$$" || fail "install_copy:$dest"
    chmod "$mode" "$d.tmp.$$" || fail "install_chmod:$dest"
    mv -f "$d.tmp.$$" "$d" || fail "install_move:$dest"
    n=$((n + 1))
    printf '%s\n' "$dest" >>"$TXN_PROGRESS"
    sync 2>/dev/null || :
    if [ "${E1_TEST_KILL_AFTER:-0}" = "$n" ]; then
        kill -KILL "$$"
    fi
done <"$FILES_TSV"
if [ "${E1_TEST_FAIL_AFTER_INSTALL:-0}" = 1 ]; then
    fail test_injected_after_install
fi
sync 2>/dev/null || :
say "installed=$want"

# ---- post-install verification -------------------------------------------
while IFS='|' read -r f dest mode; do
    case "$dest" in ''|'#'*) continue ;; esac
    d=$ROOT$dest
    got=$(sha256sum "$d" | cut -d' ' -f1)
    want_h=$(awk -v f="$f" '$2 == f {print $1}' "$MANIFEST")
    [ "$got" = "$want_h" ] || fail "verify_hash:$dest"
    got_mode=$(ls -l "$d" | cut -c1-10)
    case "$mode:$got_mode" in
        755:-rwxr-xr-x|644:-rw-r--r--) ;;
        *) fail "verify_mode:$dest:$got_mode" ;;
    esac
done <"$FILES_TSV"

check_key() {
    grep -qF "$2" "$ROOT$1" || fail "key_string:$1:$2"
}
check_key /userdata/system/launcher/run.sh ensure_bt
check_key /userdata/system/launcher/qml/main.qml ftpGetting
check_key /userdata/system/launcher/qml/main.qml ShuffleDrummer
check_key /userdata/system/launcher/qml/main.qml webdavGetting
check_key /userdata/system/launcher/qml/pages/HomePage.qml ShuffleDrummer
check_key /userdata/system/launcher/qml/pages/HomePage.qml vmpcClicked
check_key /userdata/system/launcher/qml/components/QrOverlay.qml onBitsChanged
check_key /mnt/sdcard/e1-linux/e1web/api.sh bt-up.sh
check_key /mnt/sdcard/e1-linux/e1web/api.sh shufflectl.sh
check_key /mnt/sdcard/e1-linux/e1web/api.sh webdavctl.sh
check_key /mnt/sdcard/e1-linux/e1web/api.sh vmpcctl.sh
check_key /userdata/system/launcher/qml/main.qml padwolfToggle
check_key /userdata/system/launcher/qml/pages/HomePage.qml padwolfClicked
check_key /mnt/sdcard/e1-linux/e1web/api.sh "/api/padwolf"
check_key /mnt/sdcard/e1-linux/e1web/api.sh e1-act-padwolf
check_key /mnt/sdcard/padwolf/padwolfweb.sh e1-act-padwolf
check_key /mnt/sdcard/e1-linux/e1web/vmpcweb.sh e1-act-vmpc
check_key /mnt/sdcard/e1-linux/e1web/shufflectl.sh E1RS_TOKEN_FILE
check_key /mnt/sdcard/e1-linux/e1web/bt-up.sh rtk_hciattach
check_key /mnt/sdcard/e1-linux/e1web/drum.html "function btPost"
# The two scripts that resolve their evdev nodes by capability (P1-2).  e1-lite is the
# boot fallback and had no row in the matrix at all, so its committed probe never
# reached the board; a key string here is what turns that class of silence into a
# failed install.
check_key /userdata/system/launcher/run.sh input_nodes
check_key /userdata/system/e1-lite/start.sh input_nodes
# The P1-3 equivalent hardening.  A stale run.sh is otherwise invisible: the
# launcher starts, the network comes up at boot, Bluetooth comes up at boot, and
# only a mid-session crash or a mid-session drop shows that nothing is watching.
check_key /userdata/system/launcher/run.sh watchdog_loop
check_key /userdata/system/launcher/run.sh "re-running ensure_net"
check_key /userdata/system/launcher/run.sh "handover guard round"
say "key_strings=ok"

# The MIDI shim file itself is a payload row now, but whether the served page loads
# it depends on index.html of the offline mirror, which is not repo-tracked.  Report
# it instead of asserting it: a board whose mirror was re-crawled must still receive
# the rest of this deploy, and the operator gets the repair path rather than finding
# a dead "E1 BLE MIDI" port later.
if [ -z "$ROOT" ]; then
    WR=/mnt/sdcard/e1-linux/shuffle/webroot
    if [ ! -f "$WR/index.html" ]; then
        say "webroot_midi_shim=wire=no_index_html"
    elif [ "$(grep -cF '<script src="/e1-midi-shim.js"></script>' "$WR/index.html" 2>/dev/null || :)" = 1 ]; then
        say "webroot_midi_shim=wire=present"
    else
        say "webroot_midi_shim=wire=absent hint=MODE=shim-only sh experiments/e1rs/deploy-webroot.sh"
    fi
fi


if [ -z "$ROOT" ]; then
    hex=$(awk -v p="$PORT" 'BEGIN {printf "%04X", p}')
    awk -v h=":$hex" '$2 ~ h"$" && $4 == "0A" {f = 1} END {exit !f}' \
        /proc/net/tcp /proc/net/tcp6 2>/dev/null || fail "port_not_listening:$PORT"
    say "port_listen=yes:$PORT"
    qpid=$(pidof qmlscene 2>/dev/null | awk '{print $1}')
    if [ -n "$qpid" ]; then
        say "launcher_pid=$qpid (running UI is not restarted by this deploy)"
    else
        say "launcher_pid=none"
    fi
    # This payload installs scripts and HTML only; there is no long-lived
    # executable whose /proc/<pid>/exe hash could be compared.  If one is
    # added later, set E1_RUNTIME_ELF and E1_RUNTIME_PID to enforce it here.
    if [ -n "${E1_RUNTIME_ELF:-}" ] && [ -n "${E1_RUNTIME_PID:-}" ]; then
        exe=$(readlink "/proc/$E1_RUNTIME_PID/exe" 2>/dev/null || :)
        [ "$exe" = "$E1_RUNTIME_ELF" ] || fail "runtime_exe:$exe"
        a=$(sha256sum "$exe" | cut -d' ' -f1)
        b=$(sha256sum "$E1_RUNTIME_ELF" | cut -d' ' -f1)
        [ "$a" = "$b" ] || fail runtime_sha256
        say "runtime_binary=ok:$exe"
    else
        say "runtime_binary=skipped(no_elf_payload)"
    fi
else
    say "port_listen=skipped_fake_root"
    say "runtime_binary=skipped_fake_root"
fi

OK=1
rm -f "$TXN_PENDING" "$TXN_PROGRESS"
sync 2>/dev/null || :
say "INSTALL_OK files=$want backup=$BACKUP"
