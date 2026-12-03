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
printf 'tamper\n' >>"$T/stage2/api.sh"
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

# ---- 4. lock held ---------------------------------------------------------
mkroot "$T/root4"; R=$T/root4
mkdir -p "$T/lock4.d"; printf '%s\n' "$$" >"$T/lock4.d/pid"
E1_ROOT=$R E1_LOCK=$T/lock4 E1_EXPECT_VERSION=1.2.6 \
    E1_EXPECT_SOGOUE1_SHA256=$FSHA sh "$STAGE/install.sh" "$STAGE" \
    >"$T/log4" 2>&1
[ "$?" -ne 0 ] || bad "lock not enforced"
grep -q "INSTALL_FAIL another_install_running" "$T/log4" || bad "lock reason"

if [ -s "$FAILS" ]; then
    echo "SELFTEST_FAILED count=$(wc -l <"$FAILS") dir=$T"
    exit 1
fi
echo "SELFTEST_OK (success, tamper, rollback, lock)"
