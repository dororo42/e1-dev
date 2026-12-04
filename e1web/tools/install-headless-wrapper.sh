#!/bin/sh
set -eu

USER_SYSTEM=/userdata/system
WRAPPER=$USER_SYSTEM/SogouE1
MARKER=$USER_SYSTEM/e1-headless-wrapper.installed
LAUNCHER=/mnt/sdcard/e1-linux/e1web/tools/headless-launch.sh

[ -f "$LAUNCHER" ] || { echo "missing $LAUNCHER" >&2; exit 1; }
[ "$(uname -r)" = 4.4.143 ] || { echo "unexpected kernel: $(uname -r)" >&2; exit 1; }
grep -q '"system_version": "1.2.6"' /etc/sogou/system_version.info || {
    echo "unexpected system version" >&2
    exit 1
}

if [ -e "$WRAPPER" ]; then
    if grep -q 'headless-launch.sh' "$WRAPPER" 2>/dev/null; then
        echo "headless wrapper already installed"
        exit 0
    fi
    stamp=$(date +%Y%m%d%H%M%S)
    backup="$WRAPPER.backup.$stamp"
    cp -p "$WRAPPER" "$backup"
    printf '%s\n' "$backup" > "$MARKER"
    n=0
    for b in $(ls -1dt "$WRAPPER".backup.* 2>/dev/null); do
        n=$((n + 1))
        if [ "$n" -gt 1 ]; then rm -f "$b" && echo "pruned_backup=$b"; fi
    done
else
    : > "$MARKER"
fi

cat > "$WRAPPER" <<EOF
#!/bin/sh
exec $LAUNCHER
EOF
chmod 755 "$WRAPPER"

echo "headless wrapper installed"
echo "rollback: sh /mnt/sdcard/e1-linux/e1web/tools/rollback-headless-wrapper.sh"
