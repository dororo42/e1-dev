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
REMOTE=${E1_REMOTE_STAGE:-/tmp/e1-stage}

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
adb -s "$SERIAL" shell "rm -rf $REMOTE && mkdir -p $REMOTE" >/dev/null \
    || { echo "DEPLOY_FAIL remote_stage"; exit 1; }
adb -s "$SERIAL" push "$STAGE/." "$REMOTE/" >/dev/null \
    || { echo "DEPLOY_FAIL push"; exit 1; }

echo "== install"
{
    echo "== deploy $TS serial=$SERIAL"
    adb -s "$SERIAL" shell \
        "E1_EXPECT_VERSION='${E1_EXPECT_VERSION:-}' \
         E1_EXPECT_SOGOUE1_SHA256='${E1_EXPECT_SOGOUE1_SHA256:-}' \
         sh $REMOTE/install.sh $REMOTE"
    echo "rc=$?"
} 2>&1 | tee "$LOG"
rc=${PIPESTATUS[0]}

# Optional: e1rs is architecture-specific and never part of git or the
# manifest payload, so it is pushed separately and verified by hash.
if [ "$rc" -eq 0 ] && [ -n "${E1_SHUFFLE_BIN:-}" ]; then
    echo "== shuffle binary"
    [ -f "$E1_SHUFFLE_BIN" ] || { echo "DEPLOY_FAIL shuffle_bin_missing"; exit 1; }
    adb -s "$SERIAL" push "$E1_SHUFFLE_BIN" /mnt/sdcard/e1-linux/e1web/e1rs.tmp >/dev/null \
        || { echo "DEPLOY_FAIL shuffle_bin_push"; exit 1; }
    adb -s "$SERIAL" shell "chmod 755 /mnt/sdcard/e1-linux/e1web/e1rs.tmp && mv -f /mnt/sdcard/e1-linux/e1web/e1rs.tmp /mnt/sdcard/e1-linux/e1web/e1rs" \
        || { echo "DEPLOY_FAIL shuffle_bin_chmod"; exit 1; }
    local_sha=$(sha256sum "$E1_SHUFFLE_BIN" | cut -d' ' -f1)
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
    adb -s "$SERIAL" shell "chmod 755 /mnt/sdcard/e1-linux/e1web/e1webd.tmp && mv -f /mnt/sdcard/e1-linux/e1web/e1webd.tmp /mnt/sdcard/e1-linux/e1web/e1webd" \
        || { echo "DEPLOY_FAIL webdav_bin_chmod"; exit 1; }
    local_sha=$(sha256sum "$E1_WEBDAV_BIN" | cut -d' ' -f1)
    remote_sha=$(adb -s "$SERIAL" shell "sha256sum /mnt/sdcard/e1-linux/e1web/e1webd" | cut -d' ' -f1 | tr -d '\r')
    [ "$local_sha" = "$remote_sha" ] || { echo "DEPLOY_FAIL webdav_bin_sha"; exit 1; }
    echo "webdav_bin=ok sha256=$local_sha"
fi

echo "== log=$LOG rc=$rc"
exit "$rc"
