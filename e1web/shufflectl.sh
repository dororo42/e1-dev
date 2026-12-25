#!/bin/sh
# shufflectl.sh - start/stop the ShuffleDrummer server (e1rs) for the launcher.
#
#   shufflectl.sh status
#   shufflectl.sh start [HOST]
#   shufflectl.sh stop
#   shufflectl.sh ticket [--reuse] [TTL]
#
# e1rs is the std-only Rust server in experiments/e1rs: it serves the
# replaceable webroot over HTTP + WebSocket on one fixed LAN port.  The
# launcher reaches this through /api/shuffle, never directly.
#
# The webroot defaults to /mnt/sdcard/e1-linux/shuffle/webroot and can be
# replaced wholesale (drop a new index.html) without touching the binary.
# The page is LAN-open by default (E1RS_AUTH=0); export E1RS_AUTH=1 to
# restore the access-code gate.  When the gate is on, the code is the same
# e1web token, read from a file so it never appears in the process list; the
# QR URL http://HOST:PORT/t/<token>/ keeps working in both modes.
#
# Prints key=value lines and never prints credentials:
#   running=0|1 pid= host= port= root= url= error=CODE
# Exit 0 when the requested state holds, 1 otherwise.
set -u
PATH=/usr/sbin:/sbin:/usr/bin:/bin:${PATH:-}
export PATH

STATE=${E1_SHUFFLE_STATE:-/tmp/e1-shuffle}
ROOT=${E1_SHUFFLE_ROOT:-/mnt/sdcard/e1-linux/shuffle/webroot}
PORT=${E1_SHUFFLE_PORT:-18090}
PIDF="$STATE/pid"
ENVF="$STATE/env"
LOG="$STATE/e1rs.log"
MFIFO=${E1RS_MIDI_FIFO:-/tmp/e1-shuffle-midi.fifo}
MIRROR_READY=${E1_MIDI_MIRROR_READY:-$STATE/midi-mirror.ready}
MIRROR_FLAG=${E1_MIDI_MIRROR_FLAG:-/mnt/sdcard/e1-linux/e1web/midi-mirror.enable}
MIRROR=${E1_MIDI_MIRROR:-0}
case "$MIRROR" in
    1|on|true|yes) MIRROR=1 ;;
    *) MIRROR=0 ;;
esac
[ "$MIRROR" -eq 1 ] || { [ -f "$MIRROR_FLAG" ] && MIRROR=1; }
# e1rs logs one line per HTTP request (assets, API, ticket).  The log is
# truncated on start, but a long-running page left open would still grow it
# without bound on tmpfs.  Cap at 256 KiB, keeping the newest 64 KiB.
LOG_MAX=${E1_SHUFFLE_LOG_MAX:-262144}
LOG_KEEP=${E1_SHUFFLE_LOG_KEEP:-65536}
case "$LOG_MAX" in ''|*[!0-9]*) LOG_MAX=262144 ;; esac
case "$LOG_KEEP" in ''|*[!0-9]*) LOG_KEEP=65536 ;; esac
TICKET_FILE=${E1_SHUFFLE_TICKET_FILE:-$STATE/ticket}
TICKET_TTL=${E1_SHUFFLE_TICKET_TTL:-300}

case "$PORT" in
    ''|*[!0-9]*) PORT=18090 ;;
esac
[ "$PORT" -ge 1 ] 2>/dev/null && [ "$PORT" -le 65535 ] 2>/dev/null || PORT=18090

SELF_DIR=$(cd "$(dirname "$0")" 2>/dev/null && pwd || :)
BIN=${E1_SHUFFLE_BIN:-}
[ -n "$BIN" ] || BIN="$SELF_DIR/e1rs"
TOKEN_FILE=${E1_SHUFFLE_TOKEN_FILE:-$SELF_DIR/token}
# The log ceiling lives in the shared trimmer, not in an inline function.  A
# backgrounded shell function is a fork of THIS script that never execs, so it
# keeps whatever high fds the caller had open; under api.sh's
# sout=$( sh shufflectl.sh start ... ) that is the substitution pipe itself, and
# the CGI then waits for an EOF that only arrives when e1rs exits.  `setsid sh
# logcap.sh` goes through exec, which drops those fds (CLOEXEC) for free.
# Explicit `3>&- .. 15>&-` on the function call is NOT enough: re-tested on
# device 2026-12-10 (exp-fd.sh, busybox ash 1.27.2), the fork kept both pipe
# write ends and the substitution still never returned.
LOGCAP=${E1_SHUFFLE_LOGCAP:-$SELF_DIR/logcap.sh}

mkdir -p "$STATE" 2>/dev/null || :
chmod 700 "$STATE" 2>/dev/null || :

die() { printf 'error=%s\n' "$1"; exit 1; }
kv() { sed -n "s/^$1=//p" "$ENVF" 2>/dev/null | head -1 | tr -d '\r'; }

publish_mirror_ready() {
    [ "$MIRROR" -eq 1 ] || return 0
    mrp=$1
    mrs=
    mrstat=
    mrtmp=
    case "$mrp" in ''|*[!0-9]*) return 0 ;; esac
    [ -r "/proc/$mrp/stat" ] || return 0
    IFS= read -r mrstat <"/proc/$mrp/stat" || return 0
    mrs=${mrstat##*) }
    set -- $mrs
    [ "$#" -ge 20 ] || return 0
    mrs=${20}
    case "$mrs" in ''|*[!0-9]*) return 0 ;; esac
    mrtmp=$MIRROR_READY.$$
    printf 'pid %s start %s\n' "$mrp" "$mrs" >"$mrtmp" 2>/dev/null || return 0
    mv -f "$mrtmp" "$MIRROR_READY" 2>/dev/null || return 0
}

ip4_of() {
    ipa=$(ip -4 addr show "$1" 2>/dev/null \
          | sed -n 's/.*inet \([0-9.]*\).*/\1/p' | head -1 || :)
    [ -n "$ipa" ] || ipa=$(ifconfig "$1" 2>/dev/null \
          | sed -n 's/.*inet addr:\([0-9.]*\).*/\1/p' | head -1 || :)
    [ -n "$ipa" ] || ipa=$(ifconfig "$1" 2>/dev/null \
          | sed -n 's/.*inet \([0-9.]*\).*/\1/p' | head -1 || :)
    printf '%s' "$ipa"
}

# Same uplink preference as api.sh / ftpctl.sh: wlan0, hotspot, USB, then
# the default route and finally any non-loopback address.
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

# A process is the server only when its first argv fields name e1rs (or the
# configured binary).  A plain substring match on the whole cmdline also hit
# unrelated shells/wrappers that merely mentioned the path in their script.
proc_is_server() {
    [ -r "/proc/$1/cmdline" ] || return 1
    tr '\0' '\n' <"/proc/$1/cmdline" 2>/dev/null | head -3 | while IFS= read -r a; do
        [ -n "$a" ] || continue
        [ "$a" = "$BIN" ] && { echo yes; break; }
        [ "${a##*/}" = "e1rs" ] && { echo yes; break; }
    done | grep -q yes
}

# True only for OUR shuffle instance: argv names e1rs AND environ carries the
# shuffle bind (0.0.0.0:$PORT).  The reader e1rs (:18095) never matches, so
# leftover cleanup below can never kill ReaderServer (same gate as readerctl).
proc_is_shuffle() {
    proc_is_server "$1" || return 1
    tr '\0' '\n' < "/proc/$1/environ" 2>/dev/null \
        | grep -q "^E1RS_BIND=0.0.0.0:$PORT$"
}

# A pid file is trusted only while the process is alive AND still our shuffle.
running_pid() {
    [ -f "$PIDF" ] || return 1
    rp=$(cat "$PIDF" 2>/dev/null || :)
    case "$rp" in ''|*[!0-9]*) return 1 ;; esac
    kill -0 "$rp" 2>/dev/null || return 1
    proc_is_shuffle "$rp" || return 1
    printf '%s' "$rp"
}

# Listening state is 0A in /proc/net/tcp{,6}; no netstat/ss needed.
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

leftover_pids() {
    for d in /proc/[0-9]*; do
        lp=${d#/proc/}
        [ "$lp" = "$$" ] && continue
        [ "$lp" = "1" ] && continue
        proc_is_shuffle "$lp" && printf '%s\n' "$lp"
    done
}

clean_leftovers() {
    cpids=$(leftover_pids)
    [ -n "$cpids" ] || return 0
    printf '[shufflectl] cleaning leftover e1rs: %s\n' "$(echo $cpids)" >>"$LOG" 2>/dev/null || :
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
    printf 'running=1\npid=%s\nhost=%s\nport=%s\nroot=%s\nurl=http://%s:%s/\n' \
        "$1" "$2" "$3" "$ROOT" "$2" "$3"
}

# ---- ticket minting -------------------------------------------------------
# One short-lived, single-use QR ticket shared (via <ticket>.lock) with e1rs's
# own mint/consume code.  Same lock format and stale-reclaim rule as
# experiments/e1rs/src/ticket.rs: mkdir is the atomic gate, owner file holds
# "pid N / start N / owner EPOCH", and a lock whose owner is dead or whose
# starttime no longer matches is reclaimed after LOCK_STALE seconds.
TICKET_LOCK_STALE=${E1_SHUFFLE_TICKET_LOCK_STALE:-10}
TICKET_REUSE=${E1_SHUFFLE_TICKET_REUSE:-60}

ticket_starttime() {
    ts_pid=$1
    [ -r "/proc/$ts_pid/stat" ] || return 1
    sed 's/^.*) //' "/proc/$ts_pid/stat" 2>/dev/null \
        | awk '{print $20}' | grep -E '^[0-9]+$' | head -1
}

ticket_owner_write() {
    to_pid=$$
    to_start=$(ticket_starttime "$to_pid")
    [ -n "$to_start" ] || to_start=0
    TICKET_NONCE=$(date +%s)$$$(awk 'BEGIN{srand();print int(rand()*1000000)}')
    printf 'pid %s\nstart %s\nowner %s\nnonce %s\n' \
        "$to_pid" "$to_start" "$(date +%s)" "$TICKET_NONCE" \
        >"$1/owner" 2>/dev/null || :
}

# 0 = lock held; 1 = busy.  Caller must remove the lock when finished.
ticket_lock_take() {
    tk_lock="$TICKET_FILE.lock"
    if mkdir "$tk_lock" 2>/dev/null; then
        ticket_owner_write "$tk_lock"
        return 0
    fi
    tk_try=0
    while [ "$tk_try" -lt 2 ]; do
        tk_pid=$(sed -n 's/^pid //p' "$tk_lock/owner" 2>/dev/null | head -1)
        tk_start=$(sed -n 's/^start //p' "$tk_lock/owner" 2>/dev/null | head -1)
        tk_owner=$(sed -n 's/^owner //p' "$tk_lock/owner" 2>/dev/null | head -1)
        [ -n "$tk_pid$tk_start$tk_owner" ] && break
        # mkdir and owner write are not atomic together; give the holder a
        # moment before deciding the lock was left without an owner.
        sleep 1
        tk_try=$((tk_try + 1))
    done
    case "$tk_pid" in ''|*[!0-9]*) tk_pid=0 ;; esac
    case "$tk_owner" in ''|*[!0-9]*) tk_owner=0 ;; esac
    tk_now=$(date +%s)
    tk_age=$((tk_now - tk_owner))
    tk_dead=1
    if [ "$tk_pid" -gt 0 ] && kill -0 "$tk_pid" 2>/dev/null; then
        tk_cur=$(ticket_starttime "$tk_pid")
        if [ -n "$tk_cur" ] && [ "$tk_cur" = "$tk_start" ]; then
            tk_dead=0
        fi
    fi
    case "$tk_start" in ''|*[!0-9]*) tk_start=0 ;; esac
    if [ "$tk_pid" -gt 0 ] && [ "$tk_start" -gt 0 ] &&
       [ "$tk_dead" = 1 ] && [ "$tk_age" -ge "$TICKET_LOCK_STALE" ]; then
        # Atomically quarantine stale lock; only the winner reclaims it.
        tk_q="$tk_lock.quarantine.$$.$tk_now"
        mv "$tk_lock" "$tk_q" 2>/dev/null || return 1
        rm -rf "$tk_q" 2>/dev/null || :
        if mkdir "$tk_lock" 2>/dev/null; then
            ticket_owner_write "$tk_lock"
            return 0
        fi
    fi
    return 1
}

ticket_lock_drop() {
    tk_cur=$(sed -n 's/^nonce //p' "$TICKET_FILE.lock/owner" 2>/dev/null | head -1)
    if [ -z "${TICKET_NONCE:-}" ] || [ "$tk_cur" = "$TICKET_NONCE" ]; then
        rm -rf "$TICKET_FILE.lock" 2>/dev/null || :
    fi
    TICKET_NONCE=
}

# read_ticket PATH -> 0 and rt_code/rt_exp on success (shape-checked).
read_ticket() {
    rt_code=
    rt_exp=
    [ -f "$1" ] || return 1
    set -- $(sed -n '1p' "$1" 2>/dev/null)
    [ $# -ge 2 ] || return 1
    rt_code=$1
    rt_exp=$2
    [ ${#rt_code} -eq 48 ] || return 1
    case "$rt_code" in *[!0-9a-fA-F]*) return 1 ;; esac
    case "$rt_exp" in ''|*[!0-9]*) return 1 ;; esac
    return 0
}

# do_ticket [--reuse] [TTL]
#   default: force a new ticket (control-port mint)
#   --reuse: hand back the current ticket while it has more than
#            $TICKET_REUSE seconds left, so re-rendering the launcher QR does
#            not invalidate the code already on screen.
# A still-valid ticket replaced by a forced mint is kept as <ticket>.prev and
# e1rs accepts it once, so a QR scanned mid-refresh keeps working.
do_ticket() {
    dt_reuse=0
    if [ "${1:-}" = "--reuse" ]; then
        dt_reuse=1
        shift
    fi
    dt_ttl=${1:-$TICKET_TTL}
    case "$dt_ttl" in ''|*[!0-9]*) dt_ttl=300 ;; esac
    [ "$dt_ttl" -ge 30 ] 2>/dev/null || dt_ttl=30
    [ "$dt_ttl" -le 3600 ] 2>/dev/null || dt_ttl=3600
    mkdir -p "$STATE" 2>/dev/null || :
    ticket_lock_take || die ticket_busy
    trap 'ticket_lock_drop' 0 1 2 3 15

    dt_now=$(date +%s)
    # Expired sidecar is noise; a malformed one cannot be consumed anyway.
    if read_ticket "$TICKET_FILE.prev"; then
        [ "$rt_exp" -le "$dt_now" ] && rm -f "$TICKET_FILE.prev" 2>/dev/null
    else
        rm -f "$TICKET_FILE.prev" 2>/dev/null || :
    fi

    if read_ticket "$TICKET_FILE"; then
        dt_rem=$((rt_exp - dt_now))
        if [ "$dt_reuse" = 1 ] && [ "$dt_rem" -gt "$TICKET_REUSE" ]; then
            printf 'ticket=%s\nexp=%s\nttl=%s\nreused=1\n' \
                "$rt_code" "$rt_exp" "$dt_rem"
            ticket_lock_drop
            trap - 0 1 2 3 15
            return 0
        fi
        if [ "$dt_rem" -le 0 ]; then
            rm -f "$TICKET_FILE" 2>/dev/null
        elif [ "$dt_rem" -gt "$TICKET_REUSE" ]; then
            dt_tmp="$TICKET_FILE.prev.tmp.$$"
            if printf '%s %s\n' "$rt_code" "$rt_exp" >"$dt_tmp" 2>/dev/null \
               && chmod 600 "$dt_tmp" 2>/dev/null; then
                mv -f "$dt_tmp" "$TICKET_FILE.prev" 2>/dev/null \
                    || rm -f "$dt_tmp" 2>/dev/null
            else
                rm -f "$dt_tmp" 2>/dev/null
            fi
        fi
    fi

    dt_code=$(dd if=/dev/urandom bs=32 count=1 2>/dev/null | sha256sum | cut -c1-48)
    case "$dt_code" in ''|*[!0-9a-fA-F]*) die ticket_failed ;; esac
    dt_exp=$((dt_now + dt_ttl))
    dt_tmp="$TICKET_FILE.tmp.$$"
    printf '%s %s\n' "$dt_code" "$dt_exp" >"$dt_tmp" || die ticket_failed
    chmod 600 "$dt_tmp" 2>/dev/null || :
    mv -f "$dt_tmp" "$TICKET_FILE" || die ticket_failed
    ticket_lock_drop
    trap - 0 1 2 3 15
    printf 'ticket=%s\nexp=%s\nttl=%s\n' "$dt_code" "$dt_exp" "$dt_ttl"
}

do_start() {
    host=${1:-}
    if p=$(running_pid); then
        host=$(kv host)
        port=$(kv port)
        case "$port" in ''|*[!0-9]*) port=$PORT ;; esac
        [ -n "$host" ] || host=$(detect_ip)
        # The flag may have been enabled after this e1rs was already running.
        publish_mirror_ready "$p" || :
        emit_up "$p" "$host" "$port"
        return 0
    fi

    rm -f "$PIDF" "$ENVF"
    clean_leftovers || die leftover_stuck

    [ -n "$host" ] || host=$(detect_ip)
    case "$host" in ''|*[!0-9.]*) die bad_host ;; esac
    lan_has_ip "$host" || die no_lan_ip
    [ -x "$BIN" ] || die no_server
    [ -d "$ROOT" ] || mkdir -p "$ROOT" 2>/dev/null || die bad_root
    port_listening "$PORT" && die ports_busy

    : >"$LOG" 2>/dev/null || :
    # The bridge mirrors MIDI bytes here; e1rs must never read picoloop's FIFO.
    # Recreate on every start so a previous session cannot leak stale bytes.
    rm -f "$MFIFO" "$MIRROR_READY"
    mkfifo "$MFIFO" || die midi_fifo_failed
    # Bind all interfaces: the launcher talks over loopback and phones over
    # the LAN, and e1rs itself is the only listener on this port.  The page
    # is LAN-open by default (E1RS_AUTH=0); export E1RS_AUTH=1 to restore
    # the access-code gate without touching this script.
    if command -v setsid >/dev/null 2>&1; then
        setsid sh -c 'echo $$ >"$1"; shift; exec "$@"' sh "$PIDF" \
            env E1RS_BIND="0.0.0.0:$PORT" \
                E1RS_ROOT="$ROOT" E1RS_TOKEN_FILE="$TOKEN_FILE" \
                E1RS_AUTH="${E1RS_AUTH:-0}" \
                E1RS_MIDI_FIFO="$MFIFO" \
                E1RS_CMD_FIFO="${E1RS_CMD_FIFO:-/tmp/e1-cmd.fifo}" \
                E1RS_TICKET_FILE="$TICKET_FILE" \
            "$BIN" >>"$LOG" 2>&1 </dev/null &
    else
        sh -c 'echo $$ >"$1"; shift; exec "$@"' sh "$PIDF" \
            env E1RS_BIND="0.0.0.0:$PORT" \
                E1RS_ROOT="$ROOT" E1RS_TOKEN_FILE="$TOKEN_FILE" \
                E1RS_AUTH="${E1RS_AUTH:-0}" \
                E1RS_MIDI_FIFO="$MFIFO" \
                E1RS_CMD_FIFO="${E1RS_CMD_FIFO:-/tmp/e1-cmd.fifo}" \
                E1RS_TICKET_FILE="$TICKET_FILE" \
            "$BIN" >>"$LOG" 2>&1 </dev/null &
    fi
    # Readiness poll rather than a flat `sleep 1`: e1rs is a 1.2 MB binary on
    # /mnt/sdcard, and a cold read (first start after boot) can exceed one
    # second.  With one sleep the first tap reported bind_failed AND then TERM'd
    # the engine that was about to come up, because the failure branch below
    # kills the pid it just started.  Bounded at 3 s so a genuinely bad bind
    # still fails fast.
    pr=0
    while [ "$pr" -lt 6 ]; do
        running_pid >/dev/null 2>&1 && port_listening "$PORT" && break
        sleep 0.5
        pr=$((pr + 1))
    done
    if p=$(running_pid) && port_listening "$PORT"; then
        printf 'host=%s\nport=%s\nroot=%s\n' "$host" "$PORT" "$ROOT" >"$ENVF"
        publish_mirror_ready "$p" || :
        # CGI fd hygiene, see the LOGCAP note above: the trimmer must be an
        # exec'd program, never a forked subshell of this script, or api.sh's
        # sout=$( sh shufflectl.sh start ... ) never reaches EOF.  The launcher
        # then shows 'starting' forever and, because shuffleBusy is only cleared
        # inside the XHR callback, every later tap (including stop) is ignored.
        if [ -f "$LOGCAP" ]; then
            setsid sh "$LOGCAP" "$p" "$LOG" "$LOG_MAX" "$LOG_KEEP" \
                </dev/null >/dev/null 2>&1 &
        else
            # Degraded path (no logcap.sh): same loop, still through an exec so
            # the caller's substitution pipe is not inherited.
            setsid sh -c '
                while kill -0 "$1" 2>/dev/null; do
                    sleep 60
                    csz=$(wc -c <"$2" 2>/dev/null || echo 0)
                    [ "$csz" -gt "$3" ] 2>/dev/null || continue
                    [ -L "$2" ] && continue
                    ctt=$(mktemp /tmp/.e1shcap.XXXXXX 2>/dev/null || :)
                    [ -n "$ctt" ] || continue
                    tail -c "$4" "$2" >"$ctt" 2>/dev/null && cat "$ctt" >"$2" 2>/dev/null
                    rm -f "$ctt" 2>/dev/null
                done' sh "$p" "$LOG" "$LOG_MAX" "$LOG_KEEP" \
                </dev/null >/dev/null 2>&1 &
        fi
        emit_up "$p" "$host" "$PORT"
        return 0
    fi
    reason=$(tail -n 2 "$LOG" 2>/dev/null | tr '\n' ' ' || :)
    printf '[shufflectl] start on %s failed: %s\n' "$PORT" "$reason" >>"$LOG" 2>/dev/null || :
    p=$(cat "$PIDF" 2>/dev/null || :)
    case "$p" in
        ''|*[!0-9]*) ;;
        *) kill -TERM -"$p" 2>/dev/null || kill -TERM "$p" 2>/dev/null || :
           kill -KILL -"$p" 2>/dev/null || kill -KILL "$p" 2>/dev/null || : ;;
    esac
    rm -f "$PIDF"
    die bind_failed
}

do_stop() {
    p=$(running_pid) || p=
    rm -f "$MIRROR_READY"
    if [ -z "$p" ]; then
        rm -f "$PIDF" "$ENVF"
        clean_leftovers || :
        printf 'running=0\nroot=%s\nreleased=1\n' "$ROOT"
        return 0
    fi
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
    clean_leftovers || :
    rm -f "$PIDF" "$ENVF"
    released=0
    port_listening "$PORT" || released=1
    printf 'running=0\nroot=%s\nreleased=%s\n' "$ROOT" "$released"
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
                emit_up "$p" "$host" "$port"
            else
                printf 'running=1\nstate=degraded\nroot=%s\nerror=port_not_listening\n' "$ROOT"
            fi
        else
            printf 'running=0\nroot=%s\n' "$ROOT"
        fi
        ;;
    start)
        do_start "${1:-}"
        ;;
    ticket)
        do_ticket "${1:-}" "${2:-}"
        ;;
    stop)
        do_stop
        ;;
    *)
        die bad_action
        ;;
esac
