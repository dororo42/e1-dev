#!/bin/sh
# ftpctl.sh - anonymous read-write FTP for the E1 launcher.
#
#   ftpctl.sh status
#   ftpctl.sh start [HOST [PORT]]
#   ftpctl.sh stop
#
# Runs e1ftpd (small static server shipped next to this script) bound to the
# LAN address only.  The launcher reaches this through /api/ftp, never
# directly.
#
# Root is the top of the user card, so a phone lands on / and can reach every
# project directory.  It is not "/": anonymous read-write access to the whole
# root filesystem could overwrite the system.  e1ftpd refuses its
# e1-linux/e1web subtree (it holds the launcher web token).  e1ftpd chroots
# into this directory when running as root.
#
# Prints key=value lines and never prints credentials:
#   running=0|1 pid= host= port= url= root= readwrite=1 released=0|1
#   error=CODE
# Exit 0 when the requested state holds, 1 otherwise.
set -u
# inetd/launcher environments often ship a shorter PATH than a login shell;
# ip(8)/ifconfig(1) live in /sbin on the E1.  Add the standard dirs instead of
# trusting the inherited value.
PATH=/usr/sbin:/sbin:/usr/bin:/bin:${PATH:-}
export PATH

STATE=${E1_FTP_STATE:-/tmp/e1-ftp}
ROOT=${E1_FTP_ROOT:-/mnt/sdcard}
DEFPORT=${E1_FTP_PORT:-2121}
PIDF="$STATE/pid"
ENVF="$STATE/env"
LOG="$STATE/ftpd.log"

# e1ftpd is a purpose-built static aarch64 server (busybox on the device has
# no ftpd/tcpsvd, and stock busybox builds drop them too).  E1_FTPD overrides
# for tests.
SELF_DIR=$(cd "$(dirname "$0")" 2>/dev/null && pwd || :)
FTPD=${E1_FTPD:-}
if [ -z "$FTPD" ]; then
    if [ -n "$SELF_DIR" ] && [ -x "$SELF_DIR/e1ftpd" ]; then
        FTPD="$SELF_DIR/e1ftpd"
    else
        FTPD=$(command -v e1ftpd 2>/dev/null || :)
        [ -n "$FTPD" ] || FTPD="$SELF_DIR/e1ftpd"
    fi
fi

mkdir -p "$STATE" 2>/dev/null || :
chmod 700 "$STATE" 2>/dev/null || :

die() { printf 'error=%s\n' "$1"; exit 1; }
kv() { sed -n "s/^$1=//p" "$ENVF" 2>/dev/null | head -1 | tr -d '\r'; }

# Log ceiling (P0-2), same budget and rule as shufflectl/vmpcctl/readerctl:
# e1ftpd logs one line per connection and command, the log lives on tmpfs, and
# an unbounded one competes with the engines for the same 245 MB.  Trimmed IN
# PLACE because the daemon holds this file open with O_APPEND; a rename would
# leave it writing to an orphan nothing ever trims.  api.sh calls ftpctl on
# every panel refresh, so an entry trim keeps even a long transfer bounded, and
# launcher/run.sh trims the same path from its watchdog as backstop.
LOG_MAX=${E1_FTP_LOG_MAX:-262144}
LOG_KEEP=${E1_FTP_LOG_KEEP:-65536}
case "$LOG_MAX" in ''|*[!0-9]*) LOG_MAX=262144 ;; esac
case "$LOG_KEEP" in ''|*[!0-9]*) LOG_KEEP=65536 ;; esac
[ "$LOG_KEEP" -lt "$LOG_MAX" ] 2>/dev/null || LOG_KEEP=$((LOG_MAX / 4))
cap_log_now() {
    cnf=${1:-}
    [ -f "$cnf" ] || return 0
    cnz=$(wc -c <"$cnf" 2>/dev/null || echo 0)
    case "$cnz" in ''|*[!0-9]*) return 0 ;; esac
    [ "$cnz" -gt "$LOG_MAX" ] || return 0
    cnt=/tmp/.e1ftpcap.$$
    if tail -c "$LOG_KEEP" "$cnf" >"$cnt" 2>/dev/null; then
        cat "$cnt" >"$cnf" 2>/dev/null || :
    fi
    rm -f "$cnt" 2>/dev/null || :
}
cap_log_now "$LOG"

# IPv4 of one interface using ip(8) or ifconfig(1), whichever exists.  Same
# helpers as api.sh: the launcher environment may lack one of the tools and
# the interface names are not the desktop ones.
ip4_of() {
    ipa=$(ip -4 addr show "$1" 2>/dev/null \
          | sed -n 's/.*inet \([0-9.]*\).*/\1/p' | head -1 || :)
    [ -n "$ipa" ] || ipa=$(ifconfig "$1" 2>/dev/null \
          | sed -n 's/.*inet addr:\([0-9.]*\).*/\1/p' | head -1 || :)
    [ -n "$ipa" ] || ipa=$(ifconfig "$1" 2>/dev/null \
          | sed -n 's/.*inet \([0-9.]*\).*/\1/p' | head -1 || :)
    printf '%s' "$ipa"
}

# Same uplink preference as api.sh launch_ip: wlan0 is the normal LAN link,
# p2p0 the E1 hotspot, usb0 the USB network.  Never 127/169.254, and never a
# hardcoded guess: an unreachable address is worse than an explicit
# no_lan_ip (the FTP daemon would start but no phone could connect).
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

# A pid file is trusted only while the process is alive AND still is e1ftpd.
running_pid() {
    [ -f "$PIDF" ] || return 1
    rp=$(cat "$PIDF" 2>/dev/null || :)
    case "$rp" in ''|*[!0-9]*) return 1 ;; esac
    kill -0 "$rp" 2>/dev/null || return 1
    rc=$(tr '\0' ' ' < "/proc/$rp/cmdline" 2>/dev/null || :)
    case "$rc" in *e1ftpd*) printf '%s' "$rp"; return 0 ;; esac
    return 1
}

# Listening state is 0A in /proc/net/tcp{,6}; no netstat/ss needed.
port_listening() {
    hx=$(printf '%04X' "$1" 2>/dev/null) || return 0
    grep -qiE ":$hx [0-9A-F]+:[0-9A-F]+ 0A " /proc/net/tcp /proc/net/tcp6 2>/dev/null
}

# True when $1 is an address configured on this box.  Loopback is allowed for
# tests; anything else must exist on an interface, otherwise bind() would fail
# with an unhelpful "cannot listen" (the old generic bind_failed).
lan_has_ip() {
    case "$1" in 127.0.0.1|0.0.0.0) return 0 ;; esac
    case "$1" in ''|*[!0-9.]*) return 1 ;; esac
    for dev in $(ls /sys/class/net 2>/dev/null); do
        [ "$(ip4_of "$dev")" = "$1" ] && return 0
    done
    # Last resort when neither ip(8) nor ifconfig(1) is usable: fib_trie lists
    # every locally configured address without any external tool.
    awk '/\|-- /{a=$2} /host LOCAL/{print a}' /proc/net/fib_trie 2>/dev/null \
        | grep -qx "$1" && return 0
    return 1
}

# Pids of e1ftpd processes that are NOT the one in the pid file (e.g. a copy
# left behind by an earlier launcher session).  Reads /proc directly because
# busybox here has no pgrep.
leftover_pids() {
    for d in /proc/[0-9]*; do
        lp=${d#/proc/}
        [ "$lp" = "$$" ] && continue
        # The pid may exit between glob and read: check readability first so a
        # redirect failure cannot spam the caller's stderr.
        [ -r "$d/cmdline" ] || continue
        lc=$(tr '\0' ' ' <"$d/cmdline" 2>/dev/null || :)
        case "$lc" in *e1ftpd*) printf '%s\n' "$lp" ;; esac
    done
}

# TERM then KILL every stray e1ftpd.  Our own pid file was already checked
# (not running), so anything found here is residue from a previous session.
clean_leftovers() {
    cpids=$(leftover_pids)
    [ -n "$cpids" ] || return 0
    printf '[ftpctl] cleaning leftover e1ftpd: %s\n' "$(echo $cpids)" >>"$LOG" 2>/dev/null || :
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
    printf 'running=1\npid=%s\nhost=%s\nport=%s\nroot=%s\nreadwrite=%s\nurl=ftp://%s:%s\n' \
        "$1" "$2" "$3" "$ROOT" "$4" "$2" "$3"
}

# $1 port, $2 1=read-write, 0=read-only.  The pid file is written by the
# child itself so setsid forking cannot leave a wrong pid behind.
launch_attempt() {
    if [ "$2" = 1 ]; then
        roflag=
    else
        roflag=-R
    fi
    if command -v setsid >/dev/null 2>&1; then
        setsid sh -c 'echo $$ >"$1"; shift; exec "$@"' sh "$PIDF" \
            "$FTPD" -l "$host" -p "$1" -r "$ROOT" $roflag \
            >>"$LOG" 2>&1 </dev/null &
    else
        sh -c 'echo $$ >"$1"; shift; exec "$@"' sh "$PIDF" \
            "$FTPD" -l "$host" -p "$1" -r "$ROOT" $roflag \
            >>"$LOG" 2>&1 </dev/null &
    fi
}

do_start() {
    host=${1:-}
    port=${2:-}
    case "$port" in ''|*[!0-9]*) port=$DEFPORT ;; esac
    [ "$port" -ge 1 ] 2>/dev/null || port=$DEFPORT

    if p=$(running_pid); then
        host=$(kv host)
        port=$(kv port)
        case "$port" in ''|*[!0-9]*) port=$DEFPORT ;; esac
        [ -n "$host" ] || host=$(detect_ip)
        rw=$(kv readwrite)
        [ "$rw" = 0 ] || rw=1
        emit_up "$p" "$host" "$port" "$rw"
        return 0
    fi

    # Not ours per the pid file: drop stale state and sweep any e1ftpd that an
    # earlier launcher session left holding 2121.  This is what turned a normal
    # restart into a misleading "port busy".
    rm -f "$PIDF" "$ENVF"
    clean_leftovers || die leftover_stuck

    [ -n "$host" ] || host=$(detect_ip)
    case "$host" in ''|*[!0-9.]*) die bad_host ;; esac
    lan_has_ip "$host" || die no_lan_ip

    [ -x "$FTPD" ] || die no_ftpd

    [ -d "$ROOT" ] || mkdir -p "$ROOT" 2>/dev/null || die bad_root

    rw=1
    if [ "${E1_FTP_READ_ONLY:-0}" = 1 ]; then
        rw=0
    else
        probe="$ROOT/.e1ftp-probe.$$"
        if ! ( : >"$probe" ) 2>/dev/null; then
            rm -f "$probe" 2>/dev/null
            die root_readonly
        fi
        rm -f "$probe" 2>/dev/null
    fi

    attempted=0
    start_port=$port
    n=0
    while [ "$n" -lt 10 ]; do
        if port_listening "$port"; then
            # Somebody else owns this port (our leftovers were already swept),
            # so move on instead of reporting a dead end.
            port=$((port + 1))
            n=$((n + 1))
            continue
        fi
        attempted=1
        : >"$LOG" 2>/dev/null || :
        launch_attempt "$port" "$rw"
        sleep 1
        if p=$(running_pid) && port_listening "$port"; then
            printf 'host=%s\nport=%s\nroot=%s\nreadwrite=%s\n' \
                "$host" "$port" "$ROOT" "$rw" >"$ENVF"
            emit_up "$p" "$host" "$port" "$rw"
            return 0
        fi
        # Lost a bind race or the daemon died immediately; keep the reason.
        reason=$(tail -n 2 "$LOG" 2>/dev/null | tr '\n' ' ' || :)
        printf '[ftpctl] bind attempt on %s failed: %s\n' "$port" "$reason" >>"$LOG" 2>/dev/null || :
        p=$(cat "$PIDF" 2>/dev/null || :)
        case "$p" in
            ''|*[!0-9]*) ;;
            *) kill -TERM -"$p" 2>/dev/null || kill -TERM "$p" 2>/dev/null || :
               kill -KILL -"$p" 2>/dev/null || kill -KILL "$p" 2>/dev/null || : ;;
        esac
        rm -f "$PIDF"
        sleep 1
        port=$((port + 1))
        n=$((n + 1))
    done
    printf 'root=%s\n' "$ROOT"
    if [ "$attempted" = 0 ]; then
        # Every candidate in [start_port, port) was already taken by a foreign
        # listener; nothing was ever launched.
        printf 'error=ports_busy\ntried=%s\n' "$start_port-$((port - 1))"
        exit 1
    fi
    die bind_failed
}

do_stop() {
    p=$(running_pid) || p=
    if [ -z "$p" ]; then
        rm -f "$PIDF" "$ENVF"
        clean_leftovers || :
        printf 'running=0\nroot=%s\nreadwrite=1\nreleased=1\n' "$ROOT"
        return 0
    fi
    port=$(kv port)
    rw=$(kv readwrite)
    [ "$rw" = 0 ] || rw=1
    # TERM the whole group first (server + its per-session children).  If the
    # daemon was not started via setsid the negative target does not exist and
    # the plain kill is used instead.
    kill -TERM -"$p" 2>/dev/null || kill -TERM "$p" 2>/dev/null || :
    n=0
    while [ "$n" -lt 5 ] && kill -0 "$p" 2>/dev/null; do
        sleep 1
        n=$((n + 1))
    done
    if kill -0 "$p" 2>/dev/null; then
        kill -KILL -"$p" 2>/dev/null || kill -KILL "$p" 2>/dev/null || :
        sleep 1
    fi
    # Sweep anything the group kill missed so a later start cannot trip over
    # an orphan.
    clean_leftovers || :
    rm -f "$PIDF" "$ENVF"
    released=0
    case "$port" in
        ''|*[!0-9]*) released=1 ;;
        *) port_listening "$port" || released=1 ;;
    esac
    printf 'running=0\nroot=%s\nreadwrite=%s\nreleased=%s\n' "$ROOT" "$rw" "$released"
    [ "$released" = 1 ] || { printf 'error=stop_failed\n'; return 1; }
    return 0
}

cmd=${1:-status}
shift 2>/dev/null || :

case "$cmd" in
    status)
        if p=$(running_pid); then
            host=$(kv host)
            port=$(kv port)
            case "$port" in ''|*[!0-9]*) port=0 ;; esac
            [ -n "$host" ] || host=$(detect_ip)
            if [ "$port" -gt 0 ] 2>/dev/null && port_listening "$port"; then
                rw=$(kv readwrite)
                [ "$rw" = 0 ] || rw=1
                emit_up "$p" "$host" "$port" "$rw"
            else
                # pid alive but nothing is listening: crashed/half-up state
                kill -TERM -"$p" 2>/dev/null || kill -TERM "$p" 2>/dev/null || :
                rm -f "$PIDF" "$ENVF"
                printf 'running=0\nroot=%s\nreadwrite=1\n' "$ROOT"
            fi
        else
            printf 'running=0\nroot=%s\nreadwrite=1\n' "$ROOT"
        fi
        ;;
    start)
        do_start "${1:-}" "${2:-}"
        ;;
    stop)
        do_stop
        ;;
    *)
        die bad_action
        ;;
esac
