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
echo "== log=$LOG rc=$rc"
exit "$rc"
