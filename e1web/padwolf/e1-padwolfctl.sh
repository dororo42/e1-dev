#!/bin/sh
# e1-padwolfctl.sh - start/stop the padwolf static+control listener (18091).
#   sh e1-padwolfctl.sh start|stop|status|restart
# Does not touch drumd, picoloop, VMPC, e1web (18080) or the launcher.
#
# Privilege drop (P0): set E1_PADWOLF_RUNAS=<user> to run the CGI as that
# user instead of root.  The script preflights the FIFO, the state directory
# and amixer; if any is unavailable it falls back to root with a warning
# (set E1_PADWOLF_STRICT=1 to fail instead).  The state directory defaults to
# the drum directory so activate/restore survive a reboot.
set -u
ROOT=${E1_PADWOLF_ROOT:-/mnt/sdcard/padwolf}
CONF=/tmp/padwolf-inetd.conf
PIDF=/tmp/padwolf-inetd.pid
PORT=${E1_PADWOLF_PORT:-18091}
CMD=${E1_CMD:-/tmp/e1-drum.cmd}
DRUM=${E1_DRUM_DIR:-/mnt/sdcard/e1-linux/drum}
STATE_DIR=${E1_PADWOLF_STATE_DIR:-$DRUM}
RUNAS=${E1_PADWOLF_RUNAS:-root}
STRICT=${E1_PADWOLF_STRICT:-0}

is_ours() {
    p=$1
    [ -n "$p" ] || return 1
    kill -0 "$p" 2>/dev/null || return 1
    tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -q "$CONF"
}

running() {
    [ -f "$PIDF" ] || return 1
    is_ours "$(cat "$PIDF" 2>/dev/null || :)"
}

warn() { printf 'warning: %s\n' "$*" >&2; }

runas_test() { # user shell-command
    su -s /bin/sh "$1" -c "$2" >/dev/null 2>&1
}

prepare_runas() {
    [ "$RUNAS" = root ] && return 0
    if ! id "$RUNAS" >/dev/null 2>&1; then
        warn "E1_PADWOLF_RUNAS=$RUNAS does not exist"
        return 1
    fi
    # drumd creates the FIFO 0666 but may be affected by umask; make it
    # writable for the dropped user when we see it.
    if [ -p "$CMD" ] && ! runas_test "$RUNAS" "test -w '$CMD'"; then
        chmod 666 "$CMD" 2>/dev/null || :
    fi
    if [ -p "$CMD" ] && ! runas_test "$RUNAS" "test -w '$CMD'"; then
        warn "$RUNAS cannot write $CMD; hits will fail"
        return 1
    fi
    if [ ! -d "$STATE_DIR" ] || ! runas_test "$RUNAS" "test -w '$STATE_DIR'"; then
        # Keep the state on SD, not in /tmp: a dedicated directory we own.
        mkdir -p "$ROOT/.state" 2>/dev/null || :
        chown "$RUNAS" "$ROOT/.state" 2>/dev/null || :
        if runas_test "$RUNAS" "test -w '$ROOT/.state'"; then
            STATE_DIR=$ROOT/.state
        else
            warn "$RUNAS cannot write $STATE_DIR or $ROOT/.state"
            return 1
        fi
    fi
    if ! runas_test "$RUNAS" "amixer -c 0 cget numid=79"; then
        warn "$RUNAS cannot read amixer numid=79; master volume stays unchanged"
    fi
    return 0
}

do_start() {
    if running; then
        echo "padwolf already on :$PORT pid=$(cat "$PIDF")"
        return 0
    fi
    [ -x "$ROOT/padwolfweb.sh" ] || chmod 755 "$ROOT/padwolfweb.sh" 2>/dev/null || :
    [ -x "$ROOT/padwolfweb.sh" ] || { echo "missing $ROOT/padwolfweb.sh" >&2; return 1; }

    if [ "$RUNAS" != root ] && ! prepare_runas; then
        if [ "$STRICT" = 1 ]; then
            echo "refusing to start: privilege drop preflight failed" >&2
            return 1
        fi
        warn "falling back to root (set E1_PADWOLF_STRICT=1 to forbid)"
        RUNAS=root
        [ -d "$STATE_DIR" ] || STATE_DIR=$DRUM
    fi
    mkdir -p "$STATE_DIR" 2>/dev/null || :
    [ -w "$STATE_DIR" ] || warn "state dir $STATE_DIR is not writable; status will report a /tmp fallback"

    # The CGI inherits this environment from inetd.
    export E1_PADWOLF_ROOT="$ROOT"
    export E1_PADWOLF_STATE_DIR="$STATE_DIR"
    export E1_DRUM_DIR="$DRUM"
    export E1_CMD="$CMD"

    printf '0.0.0.0:%s stream tcp nowait %s /bin/sh sh %s/padwolfweb.sh %s\n' \
        "$PORT" "$RUNAS" "$ROOT" "$ROOT" > "$CONF"
    # P0-2: this inetd runs with -f (foreground) inside setsid and keeps the log
    # open for the life of the padwolf page, so truncate once and then append --
    # an O_APPEND writer is what lets a cap trim free space instead of punching a
    # sparse hole.  launcher/run.sh also trims this path while the UI is up.
    : >/tmp/padwolf-inetd.log 2>/dev/null || :
    setsid sh -c "exec /usr/sbin/inetd -f -e $CONF >>/tmp/padwolf-inetd.log 2>&1" </dev/null &
    sleep 1
    pid=$(pidof inetd | tr ' ' '\n' | while read -r p; do
        tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -q "$CONF" && { echo "$p"; break; }
    done)
    [ -n "$pid" ] || { echo "inetd failed to start" >&2; tail -5 /tmp/padwolf-inetd.log >&2; return 1; }
    printf '%s\n' "$pid" > "$PIDF"
    # Ceiling that outlives this shell: bound it to the daemon pid.  This script
    # is deployed under /mnt/sdcard/padwolf while logcap.sh lives in e1web, so try
    # the e1web path first and fall back to a sibling copy.
    pw_lc=/mnt/sdcard/e1-linux/e1web/logcap.sh
    [ -f "$pw_lc" ] || pw_lc="$(dirname "$0")/logcap.sh"
    if [ -f "$pw_lc" ]; then
        setsid sh "$pw_lc" "$pid" /tmp/padwolf-inetd.log \
            "${E1_LOG_MAX:-262144}" "${E1_LOG_KEEP:-65536}" \
            </dev/null >/dev/null 2>&1 &
    fi
    ip=$(ip -4 addr show wlan0 2>/dev/null | sed -n 's/.*inet \([0-9.]*\).*/\1/p' | head -1)
    echo "padwolf on :$PORT pid=$pid user=$RUNAS state=$STATE_DIR url=http://${ip:-<no-ip>}:$PORT/"
}

do_stop() {
    if [ -f "$PIDF" ]; then
        p=$(cat "$PIDF" 2>/dev/null || :)
        if is_ours "$p"; then kill -TERM "$p" 2>/dev/null || :; fi
    fi
    rm -f "$PIDF"
    echo "padwolf stopped"
}

case "${1:-status}" in
    start) do_start ;;
    stop) do_stop ;;
    restart) do_stop; sleep 1; do_start ;;
    status)
        if running; then
            echo "running=1 pid=$(cat "$PIDF") port=$PORT user=$RUNAS root=$ROOT state=$STATE_DIR"
        else
            echo "running=0 port=$PORT user=$RUNAS root=$ROOT state=$STATE_DIR"
        fi
        ;;
    *) echo "usage: $0 start|stop|status|restart" >&2; exit 2 ;;
esac
