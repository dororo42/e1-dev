#!/bin/bash
# Offline test of the installer logic against a fake root (no device needed).
# Covers: successful install, manifest tamper refusal, rollback after a
# post-install failure, and the single-instance lock.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
T=$(mktemp -d /tmp/e1-install-selftest.XXXXXX)
trap 'rm -rf "$T"' EXIT
STAGE=$T/stage
bash "$HERE/stage.sh" "$REPO" "$STAGE" >/dev/null || { echo "SELFTEST_FAIL stage"; exit 1; }
FAILS=$T/fails
: >"$FAILS"
bad() { echo "SELFTEST_FAIL $*"; printf 'x\n' >>"$FAILS"; }

dests() { cut -d'|' -f2 "$STAGE/files.tsv"; }

# Payload names in files.tsv are encoded source paths (e1web-api.sh), not basenames:
# two targets may legitimately share a basename -- e1web/start.sh and
# e1-lite/start.sh -- and a flat stage directory cannot hold both under one name.
payload_of() { awk -F'|' -v d="$1" '$2 == d {print $1}' "$STAGE/files.tsv"; }

# ---- 0. the matrix is one-to-one -----------------------------------------
rows=$(grep -vc '^#\|^$' "$REPO/launcher/install/targets.conf")
[ "$(wc -l <"$STAGE/files.tsv")" -eq "$rows" ] || bad "staged_count_ != rows"
for col in 1 2; do
    dups=$(cut -d'|' "-f$col" "$STAGE/files.tsv" | sort | uniq -d)
    [ -z "$dups" ] || bad "duplicate_column_$col: $(printf '%s' "$dups" | tr '\n' ' ')"
done
# The collision that motivated the encoded names: both start.sh files must be present
# as separate payloads, or one destination silently receives the other's script.
for p in e1web-start.sh e1-lite-start.sh launcher-run.sh; do
    grep -q "^$p|" "$STAGE/files.tsv" || bad "missing_payload:$p"
done

mkroot() {
    R=$1
    rm -rf "$R"
    mkdir -p "$R/etc/sogou" "$R/usr/bin" "$R/userdata" \
             "$R/mnt/sdcard/e1-linux/e1web"
    printf '{"system_version": "1.2.6", "build": "stock"}\n' \
        >"$R/etc/sogou/system_version.info"
    printf 'stock-firmware-binary\n' >"$R/usr/bin/SogouE1"
    FSHA=$(sha256sum "$R/usr/bin/SogouE1" | cut -d' ' -f1)
    dests | while IFS= read -r d; do
        mkdir -p "$R$(dirname "$d")"
        printf 'OLD\n' >"$R$d"
    done
}

run_install() {
    E1_ROOT=$R E1_LOCK=$T/lock E1_EXPECT_VERSION=1.2.6 \
        E1_EXPECT_SOGOUE1_SHA256=$FSHA \
        env $EXTRA_ENV sh "$STAGE/install.sh" "$STAGE" >"$T/log" 2>&1
    RC=$?
}

# ---- 1. success -----------------------------------------------------------
mkroot "$T/root1"; R=$T/root1
EXTRA_ENV=
run_install
[ "$RC" -eq 0 ] || bad "success rc=$RC $(tail -3 "$T/log")"
grep -q INSTALL_OK "$T/log" || bad "success no INSTALL_OK"
dests | while IFS= read -r d; do
    grep -qx OLD "$R$d" && bad "not_replaced:$d"
done
bak=$(find "$R/userdata/e1-install-backup" -name api.sh 2>/dev/null | head -1)
[ -n "$bak" ] && grep -qx OLD "$bak" || bad "backup_missing_or_wrong"
mode=$(ls -l "$R/mnt/sdcard/e1-linux/e1web/api.sh" | cut -c1-10)
[ "$mode" = -rwxr-xr-x ] || bad "mode_755_got:$mode"

# ---- 2. tampered payload --------------------------------------------------
mkroot "$T/root2"; R=$T/root2
cp -a "$STAGE" "$T/stage2"
printf 'tamper\n' >>"$T/stage2/$(payload_of /mnt/sdcard/e1-linux/e1web/api.sh)"
STAGE=$T/stage2
EXTRA_ENV=
run_install
[ "$RC" -ne 0 ] || bad "tamper accepted"
grep -q "INSTALL_FAIL payload_hash" "$T/log" || bad "tamper reason"
dests | while IFS= read -r d; do
    grep -qx OLD "$R$d" || bad "tamper_changed:$d"
done
STAGE=$T/stage

# ---- 3. rollback after install -------------------------------------------
mkroot "$T/root3"; R=$T/root3
EXTRA_ENV=E1_TEST_FAIL_AFTER_INSTALL=1
run_install
[ "$RC" -ne 0 ] || bad "rollback run succeeded"
grep -q ROLLED_BACK "$T/log" || bad "rollback not reported"
dests | while IFS= read -r d; do
    grep -qx OLD "$R$d" || bad "rollback_left_new:$d"
done

# ---- 3b. SIGKILL at replacement boundaries + persistent recovery ----------
# SIGKILL skips the EXIT trap, so a pending transaction must restore all-old
# on the next recovery entry point; a subsequent install must restore all-new.
nrows=$(wc -l <"$STAGE/files.tsv")
for n in 1 $((nrows / 2)) $((nrows - 1)); do
    mkroot "$T/rootk$n"; R=$T/rootk$n
    EXTRA_ENV=E1_TEST_KILL_AFTER=$n
    run_install
    [ "$RC" -ne 0 ] || bad "kill boundary $n survived"
    [ -f "$R/userdata/e1-install-txn/pending" ] || bad "kill boundary $n no pending"
    E1_ROOT=$R E1_LOCK=$T/lock sh "$STAGE/install.sh" --recover >"$T/rec$n" 2>&1
    grep -q INSTALL_RECOVERED "$T/rec$n" || bad "kill boundary $n no recovery"
    [ ! -f "$R/userdata/e1-install-txn/pending" ] || bad "kill boundary $n pending left"
    dests | while IFS= read -r d; do
        grep -qx OLD "$R$d" || bad "kill boundary $n mixed_after_recovery:$d"
    done
    EXTRA_ENV=
    run_install
    [ "$RC" -eq 0 ] || bad "kill boundary $n reinstall rc=$RC"
    dests | while IFS= read -r d; do
        grep -qx OLD "$R$d" && bad "kill boundary $n reinstall_left_old:$d"
    done
done
# Auto recovery at install start (no --recover) must also resolve pending.
mkroot "$T/rootkauto"; R=$T/rootkauto
EXTRA_ENV=E1_TEST_KILL_AFTER=2
run_install
EXTRA_ENV=
run_install
[ "$RC" -eq 0 ] || bad "auto recovery rc=$RC"
grep -q INSTALL_RECOVERED "$T/log" || bad "auto recovery log missing"

# ---- 4. lock held ---------------------------------------------------------
mkroot "$T/root4"; R=$T/root4
mkdir -p "$T/lock4.d"; printf '%s\n' "$$" >"$T/lock4.d/pid"
E1_ROOT=$R E1_LOCK=$T/lock4 E1_EXPECT_VERSION=1.2.6 \
    E1_EXPECT_SOGOUE1_SHA256=$FSHA sh "$STAGE/install.sh" "$STAGE" \
    >"$T/log4" 2>&1
[ "$?" -ne 0 ] || bad "lock not enforced"
grep -q "INSTALL_FAIL another_install_running" "$T/log4" || bad "lock reason"

# ---- 5. the stager refuses an ambiguous matrix ----------------------------
# Two rows aiming at one destination would install whichever cp ran last, and the
# manifest would still verify, because it is keyed by payload name.  Same for two
# rows that encode to one staged name.
FAKE=$T/fakerepo
mkdir -p "$FAKE/launcher/install" "$FAKE/a" "$FAKE/b"
cp "$HERE/install.sh" "$HERE/target.conf" "$FAKE/launcher/install/"
printf '#!/bin/sh\necho a\n' >"$FAKE/a/start.sh"
printf '#!/bin/sh\necho b\n' >"$FAKE/b/start.sh"
printf 'a/start.sh|/x/one.sh|755\nb/start.sh|/x/one.sh|755\n' \
    >"$FAKE/launcher/install/targets.conf"
if bash "$HERE/stage.sh" "$FAKE" "$T/fakestage" >"$T/fakelog" 2>&1; then
    bad "duplicate destination staged anyway"
fi
grep -q "duplicate destination" "$T/fakelog" || bad "duplicate destination reason"
printf 'a/start.sh|/x/one.sh|755\nb/start.sh|/x/two.sh|755\n' \
    >"$FAKE/launcher/install/targets.conf"
bash "$HERE/stage.sh" "$FAKE" "$T/fakestage2" >"$T/fakelog2" 2>&1 \
    || bad "same-basename matrix refused: $(tail -2 "$T/fakelog2")"
for p in a-start.sh b-start.sh; do
    grep -q "^$p|" "$T/fakestage2/files.tsv" || bad "encoded_name_missing:$p"
done
cmp -s "$T/fakestage2/a-start.sh" "$FAKE/a/start.sh" || bad "wrong_bytes_for_a"
cmp -s "$T/fakestage2/b-start.sh" "$FAKE/b/start.sh" || bad "wrong_bytes_for_b"

if [ -s "$FAILS" ]; then
    echo "SELFTEST_FAILED count=$(wc -l <"$FAILS") dir=$T"
    exit 1
fi
echo "SELFTEST_OK (matrix, success, tamper, rollback, SIGKILL recovery, lock, stager refusals)"
