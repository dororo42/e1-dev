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

has_dup() {
    # $1 = column, $2 = value; exit 0 when files.tsv already carries that value.
    awk -F'|' -v c="$1" -v v="$2" '$c == v {found = 1} END {exit !found}' "$STAGE/files.tsv"
}

while IFS='|' read -r src dest mode; do
    case "$src" in ''|'#'*) continue ;; esac
    [ -f "$REPO/$src" ] || { echo "stage: missing $src" >&2; exit 1; }
    # The stage directory is flat and files.tsv keys every payload by this name, so
    # it has to be unique across rows.  basename() would put e1web/start.sh and
    # e1-lite/start.sh on the same "start.sh": the second cp overwrites the first and
    # the installer then installs one file's content at the other's destination, with
    # a manifest that still verifies -- because the manifest is keyed by name too.
    # Encoding the source path keeps the staged file readable in a log and makes the
    # collision impossible to hide.
    base=$(printf '%s' "$src" | tr '/' '-')
    # if/then rather than `cmd && { ...; }`: this loop runs under set -eu and a
    # short-circuited AND list is the kind of thing a shell differs on.
    if has_dup 1 "$base"; then
        echo "stage: duplicate payload name $base (from $src)" >&2
        exit 1
    fi
    if has_dup 2 "$dest"; then
        echo "stage: duplicate destination $dest (from $src)" >&2
        exit 1
    fi
    cp "$REPO/$src" "$STAGE/$base"
    printf '%s|%s|%s\n' "$base" "$dest" "$mode" >>"$STAGE/files.tsv"
done <"$CONF"

[ -s "$STAGE/files.tsv" ] || { echo "stage: empty target list" >&2; exit 1; }
cp "$REPO/launcher/install/target.conf" "$STAGE/target.conf"
cp "$REPO/launcher/install/install.sh" "$STAGE/install.sh"
(
    cd "$STAGE"
    # shellcheck disable=SC2046
    # Normalise the manifest separator.  GNU coreutils and busybox print
    # "hash  name"; the Git-Bash build hashes in binary mode and prints
    # "hash *name", and install.sh reads it with `while read -r h f`, so the
    # star becomes part of the file name and every payload fails as
    # payload_missing:*file.  Strip it here so one stage works on either host,
    # and refuse to emit anything else, because a silently wrong manifest is
    # the one thing this pipeline must never produce.
    sha256sum $(cut -d'|' -f1 files.tsv) \
        | sed 's/^\([0-9a-fA-F]\{64\}\)[ ]*\*\{0,1\}/\1  /' >manifest.sha256
    bad=$(grep -cv '^[0-9a-f]\{64\}  [^ ].*$' manifest.sha256 || :)
    [ "$bad" = 0 ] || {
        echo "stage: manifest has $bad malformed line(s):" >&2
        grep -v '^[0-9a-f]\{64\}  [^ ].*$' manifest.sha256 | head -3 >&2
        exit 1
    }
    sha256sum -c manifest.sha256 >/dev/null
)
echo "staged=$(wc -l <"$STAGE/files.tsv") dir=$STAGE"
