#!/bin/sh
# Run on E1 with: sh launcher/tests/run-qml-tests.sh [launcher-source-directory]
# Uses a disposable blank-credential fixture, never the live runtime/token.
set -eu
HERE=$(CDPATH= cd "$(dirname "$0")" && pwd)
BASE=${1:-$(dirname "$HERE")}
[ -f "$BASE/qml/main.qml" ]
TMP=$(mktemp -d /tmp/e1-launcher-qtest.XXXXXX)
trap 'rm -rf "$TMP"' EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
cp -R "$BASE/qml" "$TMP/qml"
printf '.pragma library\nvar TOK = "";\nvar IDLE = 300;\nvar TOOLS_TITLE = "Tools";\n' > "$TMP/qml/token.js"
cp "$HERE/tst_swipe.qml" "$TMP/tst_swipe.qml"
cp "$HERE/tst_api_generation.qml" "$TMP/tst_api_generation.qml"
export QT_QPA_PLATFORM=offscreen
export QT_QPA_PLATFORM_PLUGIN_PATH=/usr/lib/qt/plugins/
export QMLSCENE_DEVICE=softwarecontext
export QT_QUICK_BACKEND=software
export QT_QUICK_RENDER_LOOP=basic
export QT_QPA_FONTDIR=/usr/share/fonts
export LC_CTYPE=C.UTF-8
export LD_LIBRARY_PATH=/data/system/lib:/data
rc=0
for t in tst_swipe tst_api_generation; do
    qmltestrunner -input "$TMP/$t.qml" -o "$TMP/$t.txt",txt || rc=$?
    # Report the whole credential-free QtTest result; enforce a totals line
    # even on older adb versions that do not propagate a device exit code.
    cat "$TMP/$t.txt"
    awk '/^QWARN|^QFATAL|^FAIL/ {bad=1} /^Totals: / {seen=1; if ($4 != 0 || $6 != 0) bad=1} END {exit !seen || bad}' "$TMP/$t.txt" || rc=1
done
[ "$rc" -eq 0 ]
echo QML_SUITE_OK
