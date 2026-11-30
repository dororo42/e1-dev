#!/bin/sh
set -eu

USER_SYSTEM=/userdata/system
WRAPPER=$USER_SYSTEM/SogouE1
MARKER=$USER_SYSTEM/e1-headless-wrapper.installed

if [ ! -e "$WRAPPER" ] && [ ! -e "$MARKER" ]; then
    echo "headless wrapper not installed"
    exit 0
fi

if [ -f "$MARKER" ]; then
    backup=$(head -n 1 "$MARKER" 2>/dev/null || :)
    if [ -n "$backup" ] && [ -f "$backup" ]; then
        mv -f "$backup" "$WRAPPER"
        echo "restored previous wrapper from $backup"
    else
        rm -f "$WRAPPER"
        echo "removed headless wrapper; no previous wrapper to restore"
    fi
    rm -f "$MARKER"
else
    rm -f "$WRAPPER"
    echo "removed headless wrapper; marker missing"
fi

echo "rollback complete; reboot to restore original UI"
