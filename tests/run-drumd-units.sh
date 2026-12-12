#!/bin/sh
# Build and run the drumd host unit tests (tests/test_drumd_units.c).
# Needs gcc + libasound2-dev.  AddressSanitizer is used when available so the
# out-of-bounds WAV variant fails loudly; a timeout bounds any parser hang.
set -eu
cd "$(dirname "$0")/.."

CC=${CC:-gcc}
WORK=${TMPDIR:-/tmp}/drumd-units-run.$$
mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT HUP INT TERM

SAN=
if printf 'int main(void){return 0;}\n' > "$WORK/probe.c" &&
   $CC -fsanitize=address "$WORK/probe.c" -o "$WORK/probe" 2>/dev/null; then
    SAN=-fsanitize=address
fi

$CC -O1 -g $SAN tests/test_drumd_units.c -o "$WORK/drumd-units" \
    -lasound -lpthread -lrt -ldl -lm

rc=0
TMPDIR="$WORK" timeout 60 "$WORK/drumd-units" "$@" || rc=$?
if [ "$rc" -ne 0 ]; then
    echo "drumd unit tests failed (rc=$rc)" >&2
fi
exit "$rc"