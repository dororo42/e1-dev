#!/bin/sh
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
RUNTIME=/tmp/e1-lite
PIDFILE="$RUNTIME/record.pid"
FILEFILE="$RUNTIME/record.file"
SCENEFILE="$RUNTIME/record.scene"
mkdir -p "$RUNTIME"

json_escape() {
    printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

state() {
    recording=false
    file=""
    scene=""
    pid=""
    if [ -f "$PIDFILE" ]; then
        pid=$(cat "$PIDFILE")
        if kill -0 "$pid" 2>/dev/null; then recording=true; fi
    fi
    [ -f "$FILEFILE" ] && file=$(cat "$FILEFILE")
    [ -f "$SCENEFILE" ] && scene=$(cat "$SCENEFILE")
    printf '{"recording":%s,"file":"%s","scene":"%s","pid":"%s"}' \
        "$recording" "$(json_escape "$file")" "$(json_escape "$scene")" "$pid"
}

set_group() {
    idx=$1
    val=$2
    side=$3
    amixer -c 0 sset "ADC MIC Group $idx $side" "$val" >/dev/null 2>&1 || :
}

apply_scene() {
    scene=$1
    for i in 0 1 2 3; do
        set_group "$i" Mute Left
        set_group "$i" Mute Right
    done
    case "$scene" in
        music)
            set_group 0 Work Left
            set_group 0 Work Right
            ;;
        meeting|interview|memo)
            for i in 0 1 2 3; do
                set_group "$i" Work Left
                set_group "$i" Work Right
            done
            ;;
    esac
}

case "${1:-status}" in
    status)
        state
        ;;
    start)
        scene=${2:-music}
        case "$scene" in music|meeting|interview|memo) ;; *) scene=music ;; esac
        if [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
            printf '{"error":"already_recording"}'
            exit 0
        fi
        apply_scene "$scene"
        now=$(date +%Y%m%d%H%M%S)
        month=$(date +%Y.%m)
        dir="/mnt/sdcard/tempUser/$month"
        mkdir -p "$dir"
        file="$dir/${now}_${scene}.wav"
        : > "$file"
        arecord -D hw:0,0 -c 2 -r 48000 -f S32_LE -t wav "$file" >/dev/null 2>&1 &
        pid=$!
        printf '%s\n' "$pid" > "$PIDFILE"
        printf '%s\n' "$file" > "$FILEFILE"
        printf '%s\n' "$scene" > "$SCENEFILE"
        state
        ;;
    stop)
        if [ ! -f "$PIDFILE" ]; then
            printf '{"error":"not_recording"}'
            exit 0
        fi
        pid=$(cat "$PIDFILE")
        kill -TERM "$pid" 2>/dev/null || :
        sleep 1
        kill -KILL "$pid" 2>/dev/null || :
        rm -f "$PIDFILE"
        sync
        file=$(cat "$FILEFILE" 2>/dev/null || :)
        printf '{"stopped":true,"file":"%s"}' "$(json_escape "$file")"
        ;;
    *)
        printf '{"error":"unknown"}'
        ;;
esac
