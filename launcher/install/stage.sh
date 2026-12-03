#!/bin/sh
# Build a deploy stage from targets.conf:
#   stage/files.tsv       basename|device_path|mode
#   stage/manifest.sha256 sha256sum-style list of every staged file
#   stage/target.conf     expected firmware identity + limits
#   stage/install.sh      the on-device installer
# Usage: sh stage.sh <repo_root> <empty_or_missing_stage_dir>
set -eu
REPO=${1:?repo_root}
STAGE=${2:?stage_dir}
CONF=$REPO/launcher/install/targets.conf
[ -f "$CONF" ] || { echo "stage: $CONF missing" >&2; exit 1; }

rm -rf "$STAGE"
mkdir -p "$STAGE"
: >"$STAGE/files.tsv"

while IFS='|' read -r src dest mode; do
    case "$src" in ''|'#'*) continue ;; esac
    [ -f "$REPO/$src" ] || { echo "stage: missing $src" >&2; exit 1; }
    base=$(basename "$src")
    cp "$REPO/$src" "$STAGE/$base"
    printf '%s|%s|%s\n' "$base" "$dest" "$mode" >>"$STAGE/files.tsv"
done <"$CONF"

[ -s "$STAGE/files.tsv" ] || { echo "stage: empty target list" >&2; exit 1; }
cp "$REPO/launcher/install/target.conf" "$STAGE/target.conf"
cp "$REPO/launcher/install/install.sh" "$STAGE/install.sh"
(
    cd "$STAGE"
    # shellcheck disable=SC2046
    sha256sum $(cut -d'|' -f1 files.tsv) >manifest.sha256
    sha256sum -c manifest.sha256 >/dev/null
)
echo "staged=$(wc -l <"$STAGE/files.tsv") dir=$STAGE"
