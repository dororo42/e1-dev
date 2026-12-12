#!/bin/sh
# readerctl.sh - start/stop the E1 ReaderServer (static epub+md reader) for the
# launcher.  Reuses the proven e1rs static HTTP binary (same aarch64 build the
# ShuffleDrummer server uses) as a SEPARATE instance:
#
#   readerctl.sh status
#   readerctl.sh start [HOST]
#   readerctl.sh stop
#
#   port 18095 (unused; drum/picoloop 18080, shuffle 18090, ftp 2121)
#   root /mnt/sdcard/e1-linux/readerserver
#   E1RS_AUTH=0  -> LAN-open read-only book server (no token, no ticket)
#
# Isolation from ShuffleDrummer (never touch its webroot/port/process):
#   * own state dir /tmp/e1-reader, own port 18095, own root.
#   * E1RS_MIDI_FIFO / E1RS_CMD_FIFO point at reader-only paths that are never
#     created, so e1rs's background MIDI thread cannot compete with the real
#     picoloop/drum FIFO (midi.rs open() fails -> sleep -> retry, non-blocking).
#   * process identity is matched by /proc/<pid>/environ E1RS_BIND=0.0.0.0:18095,
#     NOT by cmdline alone: leftover cleanup must never kill the shuffle e1rs.
#
# Prints key=value lines, never credentials:
#   running=0|1 pid= host= port= root= url= released=0|1 error=CODE
# Exit 0 when the requested state holds, 1 otherwise.
set -u
PATH=/usr/sbin:/sbin:/usr/bin:/bin:${PATH:-}
export PATH

STATE=${E1_READER_STATE:-/tmp/e1-reader}
ROOT=${E1_READER_ROOT:-/mnt/sdcard/e1-linux/readerserver}
PORT=${E1_READER_PORT:-18095}
PIDF="$STATE/pid"
ENVF="$STATE/env"
LOG="$STATE/reader.log"
# e1rs logs one line per request; cap the append-only log on tmpfs.
LOG_MAX=${E1_READER_LOG_MAX:-262144}
LOG_KEEP=${E1_READER_LOG_KEEP:-65536}
case "$LOG_MAX" in ''|*[!0-9]*) LOG_MAX=262144 ;; esac
case "$LOG_KEEP" in ''|*[!0-9]*) LOG_KEEP=65536 ;; esac

case "$PORT" in ''|*[!0-9]*) PORT=18095 ;; esac
[ "$PORT" -ge 1 ] 2>/dev/null && [ "$PORT" -le 65535 ] 2>/dev/null || PORT=18095

SELF_DIR=$(cd "$(dirname "$0")" 2>/dev/null && pwd || :)
BIN=${E1_READER_BIN:-}
[ -n "$BIN" ] || BIN="$SELF_DIR/e1rs"
# Log ceiling = shared trimmer, started through an exec chain.  A backgrounded
# shell function is a fork of this script that never execs, so it keeps the
# high fds of api.sh's sout=$( sh readerctl.sh start ... ) substitution pipe and
# the CGI never sees EOF; exec drops them (CLOEXEC) for free.
LOGCAP=${E1_READER_LOGCAP:-$SELF_DIR/logcap.sh}

mkdir -p "$STATE" 2>/dev/null || :
chmod 700 "$STATE" 2>/dev/null || :

die() { printf 'error=%s\n' "$1"; exit 1; }
kv() { sed -n "s/^$1=//p" "$ENVF" 2>/dev/null | head -1 | tr -d '\r'; }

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

# True only for OUR e1rs instance: cmdline is e1rs AND environ carries the
# reader bind.  The shuffle instance (bind :18090) never matches, so cleanup
# below can never kill ShuffleDrummer.
is_reader_e1rs() {
    rp=$1
    rc=$(tr '\0' ' ' < "/proc/$rp/cmdline" 2>/dev/null || :)
    case "$rc" in *e1rs*) ;; *) return 1 ;; esac
    tr '\0' '\n' < "/proc/$rp/environ" 2>/dev/null \
        | grep -q "^E1RS_BIND=0.0.0.0:$PORT$"
}

running_pid() {
    [ -f "$PIDF" ] || return 1
    rp=$(cat "$PIDF" 2>/dev/null || :)
    case "$rp" in ''|*[!0-9]*) return 1 ;; esac
    kill -0 "$rp" 2>/dev/null || return 1
    is_reader_e1rs "$rp" || return 1
    printf '%s' "$rp"; return 0
}

leftover_pids() {
    for d in /proc/[0-9]*; do
        lp=${d#/proc/}
        [ "$lp" = "$$" ] && continue
        [ -r "$d/cmdline" ] || continue
        lc=$(tr '\0' ' ' <"$d/cmdline" 2>/dev/null || :)
        case "$lc" in *e1rs*) ;; *) continue ;; esac
        is_reader_e1rs "$lp" && printf '%s\n' "$lp"
    done
}

clean_leftovers() {
    cpids=$(leftover_pids)
    [ -n "$cpids" ] || return 0
    printf '[readerctl] cleaning leftover reader e1rs: %s\n' "$(echo $cpids)" >>"$LOG" 2>/dev/null || :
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

do_start() {
    host=${1:-}
    if p=$(running_pid); then
        host=$(kv host); port=$(kv port)
        case "$port" in ''|*[!0-9]*) port=$PORT ;; esac
        [ -n "$host" ] || host=$(detect_ip)
        emit_up "$p" "$host" "$port"; return 0
    fi
    rm -f "$PIDF" "$ENVF"
    clean_leftovers || die leftover_stuck
    [ -n "$host" ] || host=$(detect_ip)
    case "$host" in ''|*[!0-9.]*) die bad_host ;; esac
    lan_has_ip "$host" || die no_lan_ip
    [ -x "$BIN" ] || die no_server
    [ -d "$ROOT" ] || die bad_root
    port_listening "$PORT" && die ports_busy

    : >"$LOG" 2>/dev/null || :
    # LAN-open static server.  Reader-only FIFO paths are never created, so the
    # background MIDI thread idles without touching the synth/drum FIFO.
    if command -v setsid >/dev/null 2>&1; then
        setsid sh -c 'echo $$ >"$1"; shift; exec "$@"' sh "$PIDF" \
            env E1RS_BIND="0.0.0.0:$PORT" \
                E1RS_ROOT="$ROOT" \
                E1RS_AUTH=0 \
                E1RS_MIDI_FIFO=/tmp/e1-reader-midi.fifo \
                E1RS_CMD_FIFO=/tmp/e1-reader-cmd.fifo \
            "$BIN" >>"$LOG" 2>&1 </dev/null &
    else
        sh -c 'echo $$ >"$1"; shift; exec "$@"' sh "$PIDF" \
            env E1RS_BIND="0.0.0.0:$PORT" \
                E1RS_ROOT="$ROOT" \
                E1RS_AUTH=0 \
                E1RS_MIDI_FIFO=/tmp/e1-reader-midi.fifo \
                E1RS_CMD_FIFO=/tmp/e1-reader-cmd.fifo \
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
        # CGI fd hygiene: exec'd trimmer only, see the LOGCAP note above.  A
        # leaked fork here is what pins the launcher row on 'starting' forever.
        if [ -f "$LOGCAP" ]; then
            setsid sh "$LOGCAP" "$p" "$LOG" "$LOG_MAX" "$LOG_KEEP" \
                </dev/null >/dev/null 2>&1 &
        else
            setsid sh -c '
                while kill -0 "$1" 2>/dev/null; do
                    sleep 60
                    csz=$(wc -c <"$2" 2>/dev/null || echo 0)
                    [ "$csz" -gt "$3" ] 2>/dev/null || continue
                    [ -L "$2" ] && continue
                    ctt=$(mktemp /tmp/.e1rdcap.XXXXXX 2>/dev/null || :)
                    [ -n "$ctt" ] || continue
                    tail -c "$4" "$2" >"$ctt" 2>/dev/null && cat "$ctt" >"$2" 2>/dev/null
                    rm -f "$ctt" 2>/dev/null
                done' sh "$p" "$LOG" "$LOG_MAX" "$LOG_KEEP" \
                </dev/null >/dev/null 2>&1 &
        fi
        emit_up "$p" "$host" "$PORT"; return 0
    fi
    reason=$(tail -n 2 "$LOG" 2>/dev/null | tr '\n' ' ' || :)
    printf '[readerctl] start on %s failed: %s\n' "$PORT" "$reason" >>"$LOG" 2>/dev/null || :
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
        printf 'running=0\nroot=%s\nreleased=1\n' "$ROOT"; return 0
    fi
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
            host=$(kv host); port=$(kv port)
            case "$port" in ''|*[!0-9]*) port=0 ;; esac
            [ -n "$host" ] || host=$(detect_ip)
            if [ "$port" -gt 0 ] 2>/dev/null && port_listening "$port"; then
                emit_up "$p" "$host" "$port"
            else
                kill -TERM -"$p" 2>/dev/null || kill -TERM "$p" 2>/dev/null || :
                rm -f "$PIDF" "$ENVF"
                printf 'running=0\nroot=%s\n' "$ROOT"
            fi
        else
            printf 'running=0\nroot=%s\n' "$ROOT"
        fi
        ;;
    start) do_start "${1:-}" ;;
    stop)  do_stop ;;
    *)     die bad_action ;;
esac