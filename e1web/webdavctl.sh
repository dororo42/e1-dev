#!/bin/sh
# webdavctl.sh - anonymous read-write WebDAV for the E1 launcher.
#
#   webdavctl.sh status
#   webdavctl.sh start [HOST]
#   webdavctl.sh stop
#
# Runs e1webd (small static aarch64 WebDAV server shipped next to this script)
# bound to the LAN address only, on a fixed port.  The launcher reaches this
# through /api/webdav, never directly.  Anonymous: no token, no password.
#
# Root is the top of the user card (like FTP), so a phone lands on / and can
# reach every project directory.  e1webd refuses its e1-linux/e1web subtree
# (it holds the launcher web token) and chroots into the root when running as
# root, so this is NOT anonymous access to the whole filesystem.
#
#   port 18096 (unused; drum/picoloop 18080, shuffle 18090, reader 18095,
#               ftp 2121-2130)
#
# Prints key=value lines and never prints credentials:
#   running=0|1 pid= host= port= root= readwrite=1 url= released=0|1 error=CODE
# Exit 0 when the requested state holds, 1 otherwise.
set -u
PATH=/usr/sbin:/sbin:/usr/bin:/bin:${PATH:-}
export PATH

STATE=${E1_WEBDAV_STATE:-/tmp/e1-webdav}
ROOT=${E1_WEBDAV_ROOT:-/mnt/sdcard}
PORT=${E1_WEBDAV_PORT:-18096}
PIDF="$STATE/pid"
ENVF="$STATE/env"
LOG="$STATE/webdavd.log"

case "$PORT" in ''|*[!0-9]*) PORT=18096 ;; esac
[ "$PORT" -ge 1 ] 2>/dev/null && [ "$PORT" -le 65535 ] 2>/dev/null || PORT=18096

# e1webd is a purpose-built static aarch64 server (busybox here has no WebDAV
# daemon).  E1_WEBDAV_BIN overrides for tests.
SELF_DIR=$(cd "$(dirname "$0")" 2>/dev/null && pwd || :)
BIN=${E1_WEBDAV_BIN:-}
if [ -z "$BIN" ]; then
    if [ -n "$SELF_DIR" ] && [ -x "$SELF_DIR/e1webd" ]; then
        BIN="$SELF_DIR/e1webd"
    else
        BIN=$(command -v e1webd 2>/dev/null || :)
        [ -n "$BIN" ] || BIN="$SELF_DIR/e1webd"
    fi
fi

mkdir -p "$STATE" 2>/dev/null || :
chmod 700 "$STATE" 2>/dev/null || :

die() { printf 'error=%s\n' "$1"; exit 1; }
kv() { sed -n "s/^$1=//p" "$ENVF" 2>/dev/null | head -1 | tr -d '\r'; }

# Log ceiling (P0-2): e1webd logs one line per WebDAV request and the log lives
# on tmpfs, so a long mount with a sync client looping over a directory tree can
# grow it without bound.  Same budget and the same truncate-in-place rule as
# ftpctl.sh / shufflectl.sh (the daemon keeps the file open with O_APPEND, so a
# rename would orphan the writer), plus launcher/run.sh as watchdog backstop.
LOG_MAX=${E1_WEBDAV_LOG_MAX:-262144}
LOG_KEEP=${E1_WEBDAV_LOG_KEEP:-65536}
case "$LOG_MAX" in ''|*[!0-9]*) LOG_MAX=262144 ;; esac
case "$LOG_KEEP" in ''|*[!0-9]*) LOG_KEEP=65536 ;; esac
[ "$LOG_KEEP" -lt "$LOG_MAX" ] 2>/dev/null || LOG_KEEP=$((LOG_MAX / 4))
cap_log_now() {
    cnf=${1:-}
    [ -f "$cnf" ] || return 0
    cnz=$(wc -c <"$cnf" 2>/dev/null || echo 0)
    case "$cnz" in ''|*[!0-9]*) return 0 ;; esac
    [ "$cnz" -gt "$LOG_MAX" ] || return 0
    cnt=/tmp/.e1wdvcap.$$
    if tail -c "$LOG_KEEP" "$cnf" >"$cnt" 2>/dev/null; then
        cat "$cnt" >"$cnf" 2>/dev/null || :
    fi
    rm -f "$cnt" 2>/dev/null || :
}
cap_log_now "$LOG"

ip4_of() {
    ipa=$(ip -4 addr show "$1" 2>/dev/null \
          | sed -n 's/.*inet \([0-9.]*\).*/\1/p' | head -1 || :)
    [ -n "$ipa" ] || ipa=$(ifconfig "$1" 2>/dev/null \
          | sed -n 's/.*inet addr:\([0-9.]*\).*/\1/p' | head -1 || :)
    [ -n "$ipa" ] || ipa=$(ifconfig "$1" 2>/dev/null \
          | sed -n 's/.*inet \([0-9.]*\).*/\1/p' | head -1 || :)
    printf '%s' "$ipa"
}

detect_ip() {
    for dev in wlan0 p2p0 usb0; do
        ipa=$(ip4_of "$dev")
        case "$ipa" in ''|127.*|169.254.*) ipa= ;; esac
        [ -n "$ipa" ] && { printf '%s' "$ipa"; return 0; }
    done
    dev=$(awk '$2=="00000000" && $4=="0003" {print $1; exit}' /proc/net/route 2>/dev/null || :)
    if [ -n "$dev" ]; then
        ipa=$(ip4_of "$dev")
        case "$ipa" in ''|127.*|169.254.*) ;; *) printf '%s' "$ipa"; return 0 ;; esac
    fi
    for dev in $(ls /sys/class/net 2>/dev/null); do
        [ "$dev" = lo ] && continue
        ipa=$(ip4_of "$dev")
        case "$ipa" in ''|127.*|169.254.*) ;; *) printf '%s' "$ipa"; return 0 ;; esac
    done
    for ipa in $(awk '/\|-- /{a=$2} /host LOCAL/{print a}' /proc/net/fib_trie 2>/dev/null); do
        case "$ipa" in ''|127.*|169.254.*) ;; *) printf '%s' "$ipa"; return 0 ;; esac
    done
    printf ''
}

port_listening() {
    hx=$(printf '%04X' "$1" 2>/dev/null) || return 0
    grep -qiE ":$hx [0-9A-F]+:[0-9A-F]+ 0A " /proc/net/tcp /proc/net/tcp6 2>/dev/null
}

lan_has_ip() {
    case "$1" in 127.0.0.1|0.0.0.0) return 0 ;; esac
    case "$1" in ''|*[!0-9.]*) return 1 ;; esac
    for dev in $(ls /sys/class/net 2>/dev/null); do
        [ "$(ip4_of "$dev")" = "$1" ] && return 0
    done
    awk '/\|-- /{a=$2} /host LOCAL/{print a}' /proc/net/fib_trie 2>/dev/null \
        | grep -qx "$1" && return 0
    return 1
}

# True only for OUR e1webd instance: cmdline is e1webd AND environ carries the
# webdav port marker.  A different service can never match, so leftover
# cleanup below is safe.
is_webdav_e1webd() {
    rp=$1
    rc=$(tr '\0' ' ' < "/proc/$rp/cmdline" 2>/dev/null || :)
    case "$rc" in *e1webd*) ;; *) return 1 ;; esac
    tr '\0' '\n' < "/proc/$rp/environ" 2>/dev/null \
        | grep -q "^E1_WEBDAV_PORT=$PORT$"
}

running_pid() {
    [ -f "$PIDF" ] || return 1
    rp=$(cat "$PIDF" 2>/dev/null || :)
    case "$rp" in ''|*[!0-9]*) return 1 ;; esac
    kill -0 "$rp" 2>/dev/null || return 1
    is_webdav_e1webd "$rp" || return 1
    printf '%s' "$rp"; return 0
}

leftover_pids() {
    for d in /proc/[0-9]*; do
        lp=${d#/proc/}
        [ "$lp" = "$$" ] && continue
        [ -r "$d/cmdline" ] || continue
        lc=$(tr '\0' ' ' <"$d/cmdline" 2>/dev/null || :)
        case "$lc" in *e1webd*) ;; *) continue ;; esac
        is_webdav_e1webd "$lp" && printf '%s\n' "$lp"
    done
}

clean_leftovers() {
    cpids=$(leftover_pids)
    [ -n "$cpids" ] || return 0
    printf '[webdavctl] cleaning leftover e1webd: %s\n' "$(echo $cpids)" >>"$LOG" 2>/dev/null || :
    for cp in $cpids; do kill -TERM "$cp" 2>/dev/null || :; done
    cn=0
    while [ "$cn" -lt 3 ]; do
        calive=
        for cp in $cpids; do kill -0 "$cp" 2>/dev/null && calive=1; done
        [ -z "$calive" ] && break
        sleep 1
        cn=$((cn + 1))
    done
    for cp in $cpids; do kill -KILL "$cp" 2>/dev/null || :; done
    sleep 1
    [ -z "$(leftover_pids)" ]
}

emit_up() {
    printf 'running=1\npid=%s\nhost=%s\nport=%s\nroot=%s\nreadwrite=%s\nurl=http://%s:%s/\n' \
        "$1" "$2" "$3" "$ROOT" "$4" "$2" "$3"
}

do_start() {
    host=${1:-}
    if p=$(running_pid); then
        host=$(kv host); port=$(kv port)
        case "$port" in ''|*[!0-9]*) port=$PORT ;; esac
        [ -n "$host" ] || host=$(detect_ip)
        rw=$(kv readwrite); [ "$rw" = 0 ] || rw=1
        emit_up "$p" "$host" "$port" "$rw"; return 0
    fi
    rm -f "$PIDF" "$ENVF"
    clean_leftovers || die leftover_stuck
    [ -n "$host" ] || host=$(detect_ip)
    case "$host" in ''|*[!0-9.]*) die bad_host ;; esac
    lan_has_ip "$host" || die no_lan_ip
    [ -x "$BIN" ] || die no_server
    [ -d "$ROOT" ] || mkdir -p "$ROOT" 2>/dev/null || die bad_root
    port_listening "$PORT" && die ports_busy

    rw=1
    if [ "${E1_WEBDAV_READ_ONLY:-0}" = 1 ]; then
        rw=0
    else
        probe="$ROOT/.e1webdav-probe.$$"
        if ! ( : >"$probe" ) 2>/dev/null; then
            rm -f "$probe" 2>/dev/null
            die root_readonly
        fi
        rm -f "$probe" 2>/dev/null
    fi
    if [ "$rw" = 1 ]; then roflag=; else roflag=-R; fi

    : >"$LOG" 2>/dev/null || :
    if command -v setsid >/dev/null 2>&1; then
        setsid sh -c 'echo $$ >"$1"; shift; exec "$@"' sh "$PIDF" \
            env E1_WEBDAV_PORT="$PORT" \
            "$BIN" -l "$host" -p "$PORT" -r "$ROOT" $roflag \
            >>"$LOG" 2>&1 </dev/null &
    else
        sh -c 'echo $$ >"$1"; shift; exec "$@"' sh "$PIDF" \
            env E1_WEBDAV_PORT="$PORT" \
            "$BIN" -l "$host" -p "$PORT" -r "$ROOT" $roflag \
            >>"$LOG" 2>&1 </dev/null &
    fi
    sleep 1
    if p=$(running_pid) && port_listening "$PORT"; then
        printf 'host=%s\nport=%s\nroot=%s\nreadwrite=%s\n' "$host" "$PORT" "$ROOT" "$rw" >"$ENVF"
        emit_up "$p" "$host" "$PORT" "$rw"; return 0
    fi
    reason=$(tail -n 2 "$LOG" 2>/dev/null | tr '\n' ' ' || :)
    printf '[webdavctl] start on %s failed: %s\n' "$PORT" "$reason" >>"$LOG" 2>/dev/null || :
    p=$(cat "$PIDF" 2>/dev/null || :)
    case "$p" in ''|*[!0-9]*) ;; *)
        kill -TERM -"$p" 2>/dev/null || kill -TERM "$p" 2>/dev/null || :
        kill -KILL -"$p" 2>/dev/null || kill -KILL "$p" 2>/dev/null || : ;;
    esac
    rm -f "$PIDF"
    die bind_failed
}

do_stop() {
    p=$(running_pid) || p=
    if [ -z "$p" ]; then
        rm -f "$PIDF" "$ENVF"
        clean_leftovers || :
        printf 'running=0\nroot=%s\nreadwrite=1\nreleased=1\n' "$ROOT"; return 0
    fi
    port=$(kv port); rw=$(kv readwrite); [ "$rw" = 0 ] || rw=1
    kill -TERM -"$p" 2>/dev/null || kill -TERM "$p" 2>/dev/null || :
    n=0
    while [ "$n" -lt 5 ] && kill -0 "$p" 2>/dev/null; do sleep 1; n=$((n + 1)); done
    if kill -0 "$p" 2>/dev/null; then
        kill -KILL -"$p" 2>/dev/null || kill -KILL "$p" 2>/dev/null || :
        sleep 1
    fi
    clean_leftovers || :
    rm -f "$PIDF" "$ENVF"
    released=0
    case "$port" in ''|*[!0-9]*) released=1 ;; *) port_listening "$port" || released=1 ;; esac
    printf 'running=0\nroot=%s\nreadwrite=%s\nreleased=%s\n' "$ROOT" "$rw" "$released"
    [ "$released" = 1 ] || { printf 'error=stop_failed\n'; return 1; }
    return 0
}

cmd=${1:-status}
shift 2>/dev/null || :
case "$cmd" in
    status)
        if p=$(running_pid); then
            host=$(kv host); port=$(kv port)
            case "$port" in ''|*[!0-9]*) port=0 ;; esac
            [ -n "$host" ] || host=$(detect_ip)
            if [ "$port" -gt 0 ] 2>/dev/null && port_listening "$port"; then
                rw=$(kv readwrite); [ "$rw" = 0 ] || rw=1
                emit_up "$p" "$host" "$port" "$rw"
            else
                kill -TERM -"$p" 2>/dev/null || kill -TERM "$p" 2>/dev/null || :
                rm -f "$PIDF" "$ENVF"
                printf 'running=0\nroot=%s\nreadwrite=1\n' "$ROOT"
            fi
        else
            printf 'running=0\nroot=%s\nreadwrite=1\n' "$ROOT"
        fi
        ;;
    start) do_start "${1:-}" ;;
    stop)  do_stop ;;
    *)     die bad_action ;;
esac