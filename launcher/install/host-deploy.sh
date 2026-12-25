#!/bin/bash
# Host-side deploy for the E1 payload.
#   E1_SERIAL=... bash host-deploy.sh
# Builds a verified stage, checks adb identity, pushes it, runs the on-device
# installer, and keeps the local log.  No reboot, no service stop.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
SERIAL=${E1_SERIAL:-9bf85236432e9459}
TS=$(date +%Y%m%d-%H%M%S)
STAGE=${E1_STAGE:-/tmp/e1-stage-$TS}
LOG=${E1_LOG:-/tmp/e1-deploy-$TS.log}
REMOTE=${E1_REMOTE_STAGE:-/tmp/e1-stage-$TS-$$}
cleanup_remote() {
    [ -n "${REMOTE:-}" ] && [ "$REMOTE" != / ] || return 0
    adb -s "$SERIAL" shell "rm -rf $REMOTE" >/dev/null 2>&1 || :
}
trap cleanup_remote EXIT
# Git-Bash rewrites POSIX-looking values before they reach a native executable
# and before they are inherited from the command line, so an
# "E1_REMOTE_STAGE=/tmp/e1-stage" invocation can arrive as
# "C:/Program Files/Git/tmp/e1-stage".  That string is harmless as a *device*
# path only by accident, and it is spliced into `adb shell rm -rf $REMOTE`, so
# refuse it here instead of letting the remote command run with a mangled
# target.  The script exports MSYS2_ARG_CONV_EXCL itself (see "== push"), so the
# default /tmp stage works from either host; a custom E1_REMOTE_STAGE that has
# already been rewritten by an outer shell is caught by these checks.
case "$REMOTE" in
    /[A-Za-z]:[\\/]*|[A-Za-z]:*)
        echo "DEPLOY_FAIL remote_stage_rewritten:$REMOTE (run with MSYS2_ARG_CONV_EXCL='*')"; exit 1 ;;
esac
case "$REMOTE" in
    /*) : ;;
    *) echo "DEPLOY_FAIL remote_stage_not_absolute:$REMOTE"; exit 1 ;;
esac
case "$REMOTE" in
    *' '*|*'*'*|*'\'*|*'$'*|*'`'*|*';'*|*'&'*|*'|'*|*'<'*|*'>'*)
        echo "DEPLOY_FAIL remote_stage_unsafe_chars:$REMOTE"; exit 1 ;;
esac
[ "$REMOTE" != / ] || { echo "DEPLOY_FAIL remote_stage_is_root"; exit 1; }

echo "== stage $TS"
sh "$HERE/stage.sh" "$REPO" "$STAGE" || { echo "DEPLOY_FAIL stage"; exit 1; }

echo "== host manifest check"
( cd "$STAGE" && sha256sum -c manifest.sha256 >/dev/null ) \
    || { echo "DEPLOY_FAIL host_manifest"; exit 1; }

echo "== adb identity"
command -v adb >/dev/null 2>&1 || { echo "DEPLOY_FAIL no_adb"; exit 1; }
adb devices | grep -Eq "^${SERIAL}[[:space:]]+device$" \
    || { echo "DEPLOY_FAIL device_not_ready:$SERIAL"; exit 1; }
[ "$(adb -s "$SERIAL" get-state 2>/dev/null)" = device ] \
    || { echo "DEPLOY_FAIL device_state"; exit 1; }
adb -s "$SERIAL" shell true >/dev/null 2>&1 \
    || { echo "DEPLOY_FAIL device_shell"; exit 1; }
echo "device=$SERIAL"

echo "== push"
# adb is a native binary, and this script runs under Git-Bash on the Windows
# host.  Two consequences, both of which bit a real deploy:
#   - the device paths below ($REMOTE, the install command) are NOT Windows
#     paths, so MSYS must not rewrite them.  Turning argument conversion off
#     here means a caller cannot pass a hostile E1_REMOTE_STAGE by accident, and
#     the sanity checks above are what reject a mangled one.
#   - with conversion off, a host path has to reach adb in the form adb can
#     stat.  Pushing from inside the stage directory sidesteps that entirely,
#     and E1_SHUFFLE_BIN goes through cygpath explicitly.
export MSYS2_ARG_CONV_EXCL='*'
adb -s "$SERIAL" shell "rm -rf $REMOTE && mkdir -p $REMOTE" >/dev/null \
    || { echo "DEPLOY_FAIL remote_stage"; exit 1; }
( cd "$STAGE" && adb -s "$SERIAL" push . "$REMOTE/" ) >/dev/null \
    || { echo "DEPLOY_FAIL push"; exit 1; }

echo "== install"
{
    echo "== deploy $TS serial=$SERIAL"
    adb -s "$SERIAL" shell \
        "E1_EXPECT_VERSION='${E1_EXPECT_VERSION:-}' \
         E1_EXPECT_SOGOUE1_SHA256='${E1_EXPECT_SOGOUE1_SHA256:-}' \
         sh $REMOTE/install.sh $REMOTE" 2>&1 | tee -a "$LOG"
    rc=${PIPESTATUS[0]}
    echo "rc=$rc" | tee -a "$LOG"
} >/dev/null

# Optional: e1rs is architecture-specific and never part of git or the
# manifest payload, so it is pushed separately and verified by hash.
if [ "$rc" -eq 0 ] && [ -n "${E1_SHUFFLE_BIN:-}" ]; then
    echo "== shuffle binary"
    [ -f "$E1_SHUFFLE_BIN" ] || { echo "DEPLOY_FAIL shuffle_bin_missing"; exit 1; }
    case $(uname -s 2>/dev/null) in
        MINGW*|MSYS*|CYGWIN*) bin_src=$(cygpath -w "$E1_SHUFFLE_BIN" 2>/dev/null || printf '%s' "$E1_SHUFFLE_BIN") ;;
        *) bin_src=$E1_SHUFFLE_BIN ;;
    esac
    adb -s "$SERIAL" push "$bin_src" /mnt/sdcard/e1-linux/e1web/e1rs.tmp >/dev/null \
        || { echo "DEPLOY_FAIL shuffle_bin_push"; exit 1; }
    local_sha=$(sha256sum "$E1_SHUFFLE_BIN" | cut -d' ' -f1)
    tmp_sha=$(adb -s "$SERIAL" shell "sha256sum /mnt/sdcard/e1-linux/e1web/e1rs.tmp" | cut -d' ' -f1 | tr -d '\r')
    if [ "$local_sha" != "$tmp_sha" ]; then
        adb -s "$SERIAL" shell "rm -f /mnt/sdcard/e1-linux/e1web/e1rs.tmp" >/dev/null 2>&1 || :
        echo "DEPLOY_FAIL shuffle_bin_sha"; exit 1
    fi
    adb -s "$SERIAL" shell "chmod 755 /mnt/sdcard/e1-linux/e1web/e1rs.tmp && mv -f /mnt/sdcard/e1-linux/e1web/e1rs.tmp /mnt/sdcard/e1-linux/e1web/e1rs" \
        || { echo "DEPLOY_FAIL shuffle_bin_chmod"; exit 1; }
    remote_sha=$(adb -s "$SERIAL" shell "sha256sum /mnt/sdcard/e1-linux/e1web/e1rs" | cut -d' ' -f1 | tr -d '\r')
    [ "$local_sha" = "$remote_sha" ] || { echo "DEPLOY_FAIL shuffle_bin_sha"; exit 1; }
    echo "shuffle_bin=ok sha256=$local_sha"
fi

# Optional: e1webd is the static aarch64 WebDAV server.  Like e1rs it is a
# binary, never part of git or the manifest payload, so it is pushed
# separately and verified by hash.  webdavctl.sh finds it next to itself.
if [ "$rc" -eq 0 ] && [ -n "${E1_WEBDAV_BIN:-}" ]; then
    echo "== webdav binary"
    [ -f "$E1_WEBDAV_BIN" ] || { echo "DEPLOY_FAIL webdav_bin_missing"; exit 1; }
    adb -s "$SERIAL" push "$E1_WEBDAV_BIN" /mnt/sdcard/e1-linux/e1web/e1webd.tmp >/dev/null \
        || { echo "DEPLOY_FAIL webdav_bin_push"; exit 1; }
    local_sha=$(sha256sum "$E1_WEBDAV_BIN" | cut -d' ' -f1)
    tmp_sha=$(adb -s "$SERIAL" shell "sha256sum /mnt/sdcard/e1-linux/e1web/e1webd.tmp" | cut -d' ' -f1 | tr -d '\r')
    if [ "$local_sha" != "$tmp_sha" ]; then
        adb -s "$SERIAL" shell "rm -f /mnt/sdcard/e1-linux/e1web/e1webd.tmp" >/dev/null 2>&1 || :
        echo "DEPLOY_FAIL webdav_bin_sha"; exit 1
    fi
    adb -s "$SERIAL" shell "chmod 755 /mnt/sdcard/e1-linux/e1web/e1webd.tmp && mv -f /mnt/sdcard/e1-linux/e1web/e1webd.tmp /mnt/sdcard/e1-linux/e1web/e1webd" \
        || { echo "DEPLOY_FAIL webdav_bin_chmod"; exit 1; }
    remote_sha=$(adb -s "$SERIAL" shell "sha256sum /mnt/sdcard/e1-linux/e1web/e1webd" | cut -d' ' -f1 | tr -d '\r')
    [ "$local_sha" = "$remote_sha" ] || { echo "DEPLOY_FAIL webdav_bin_sha"; exit 1; }
    echo "webdav_bin=ok sha256=$local_sha"
fi

echo "== log=$LOG rc=$rc"
exit "$rc"
