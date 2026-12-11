#!/bin/sh
# Shared log ceiling for the E1 engines (P0-2 unified log capping).
#
#   sh logcap.sh <pid> <file> [max] [keep]   trim <file> while <pid> is alive
#   sh logcap.sh -once <file> [max] [keep]   trim once and exit
#   sh logcap.sh -watch <pat> <file> [max] [keep]
#                                            trim while a /proc cmdline matches
#
# Why a separate script: the engines (drumd, the picoloop synth, the BLE bridge)
# are started from inetd/CGI requests and keep running after the launcher hands
# the screen over to the native app, and launcher/run.sh's watchdog dies with the
# UI.  A trimmer bound to the engine pid therefore covers the whole session,
# whichever boot path started the engine.
#
# Truncation is IN PLACE on purpose.  A writer that opened the log with
# O_APPEND re-reads the end of file on every write, so trimming never loses more
# than the tail we deliberately drop, and the writer never notices.  Renaming
# instead would leave it appending to an orphan copy that nothing ever trims.
# Writers that were opened WITHOUT O_APPEND would keep a stale file offset and
# punch a sparse hole; their start scripts therefore truncate the file once and
# then open it with >> (see start-drum.sh / control.sh).
#
# State files must never be passed here.  /tmp/e1-drum-state.json in particular
# is the launcher idle keep-alive source: api.sh activity_now() reads its mtime
# and drumd rewrites it only on a real state change, so touching it would extend
# the UI's idle life.  This script only ever writes files named on its command
# line and never touches /tmp/e1-drum-state.json, $BASE/status.tmp, drum-kit.last,
# bt-*.active, token or any *.pid file.
#
# No dependency on bash, no dependency on the caller's functions (busybox ash
# cannot export a function), and it must survive its parent: callers start it
# with setsid.
set -u

LOG_MAX=${E1_LOG_MAX:-262144}
LOG_KEEP=${E1_LOG_KEEP:-65536}
case "$LOG_MAX" in ''|*[!0-9]*) LOG_MAX=262144 ;; esac
case "$LOG_KEEP" in ''|*[!0-9]*) LOG_KEEP=65536 ;; esac
[ "$LOG_KEEP" -lt "$LOG_MAX" ] 2>/dev/null || LOG_KEEP=$((LOG_MAX / 4))
# How long to sleep between size checks.  Growth is slow (one line per event),
# so 60 s is enough to keep a runaway writer inside roughly LOG_MAX + burst.
CHECK_SECS=${E1_LOGCAP_SECS:-60}
case "$CHECK_SECS" in ''|*[!0-9]*) CHECK_SECS=60 ;; esac
[ "$CHECK_SECS" -ge 5 ] 2>/dev/null || CHECK_SECS=60

trim_file() { # trim_file FILE MAX KEEP
    tf=${1:-}
    [ -f "$tf" ] || return 0
    tmax=${2:-$LOG_MAX}
    tkeep=${3:-$LOG_KEEP}
    tsz=$(wc -c <"$tf" 2>/dev/null || echo 0)
    case "$tsz" in ''|*[!0-9]*) return 0 ;; esac
    [ "$tsz" -gt "$tmax" ] || return 0
    [ -L "$tf" ] && return 0
    # Scratch in RAM: never ask a possibly full filesystem for room, and never
    # leave a .rot sibling behind if this script is killed mid-trim.  mktemp is
    # O_EXCL; a predictable /tmp name could be symlinked to a root-owned file.
    ttmp=$(mktemp /tmp/.e1logcap.XXXXXX 2>/dev/null || :)
    [ -n "$ttmp" ] || return 0
    if tail -c "$tkeep" "$tf" >"$ttmp" 2>/dev/null; then
        cat "$ttmp" >"$tf" 2>/dev/null || :
    fi
    rm -f "$ttmp" 2>/dev/null || :
}

MODE=loop
case "${1:-}" in
    -once) MODE=once; shift ;;
    -watch) MODE=watch; shift ;;
esac

if [ "$MODE" = once ]; then
    trim_file "${1:-}" "${2:-$LOG_MAX}" "${3:-$LOG_KEEP}"
    exit 0
fi

# -watch PATTERN FILE [MAX] [KEEP]: for a writer whose pid the caller cannot
# know.  exec-started UIs (e1-lite) replace their launcher shell, so there is no
# pid to hand to the loop form; this matches /proc/<pid>/cmdline instead, the way
# control.sh identifies strays.  Exits as soon as no matching process is left.
if [ "$MODE" = watch ]; then
    PAT=${1:-}
    [ -n "$PAT" ] || { printf 'logcap: no pattern\n' >&2; exit 2; }
    FILE=${2:-}
    [ -n "$FILE" ] || { printf 'logcap: no file\n' >&2; exit 2; }
    MX=${3:-$LOG_MAX}
    KP=${4:-$LOG_KEEP}
    # A PATTERN is a plain argv substring, so a too-generic one (a bare number, or
    # a word that also appears in the caller's own command line) can keep matching
    # something and the loop would never end.  Give -watch a lifetime cap so the
    # worst case is a stopped trimmer, not a permanent process: 24 h at 60 s.
    ROUNDS=${E1_LOGCAP_ROUNDS:-1440}
    case "$ROUNDS" in ''|*[!0-9]*) ROUNDS=1440 ;; esac
    pattern_alive() {
        for wd in /proc/[0-9]*; do
            [ -d "$wd" ] || continue
            wp=${wd#/proc/}
            [ "$wp" = "$$" ] && continue
            wcmd=$(tr '\0' ' ' <"$wd/cmdline" 2>/dev/null || :)
            # Never count this script itself: the -watch argv contains PATTERN, so
            # a self-match would keep the trimmer running after its writer is gone.
            case "$wcmd" in *logcap.sh*) continue ;; esac
            case "$wcmd" in *"$PAT"*) return 0 ;; esac
        done
        return 1
    }
    rn=0
    while pattern_alive; do
        sleep "$CHECK_SECS"
        rn=$((rn + 1))
        [ "$rn" -lt "$ROUNDS" ] || break
        pattern_alive || break
        trim_file "$FILE" "$MX" "$KP"
    done
    exit 0
fi

PIDC=${1:-}
case "$PIDC" in ''|*[!0-9]*) printf 'logcap: bad pid\n' >&2; exit 2 ;; esac
FILE=${2:-}
[ -n "$FILE" ] || { printf 'logcap: no file\n' >&2; exit 2; }
MX=${3:-$LOG_MAX}
KP=${4:-$LOG_KEEP}

# Exit as soon as the watched engine is gone, so a stopped engine never leaves a
# trimmer behind.  The pid must be the engine itself: start scripts write the
# daemon pid (setsid/nohup exec in place) before launching this.
while kill -0 "$PIDC" 2>/dev/null; do
    sleep "$CHECK_SECS"
    kill -0 "$PIDC" 2>/dev/null || break
    trim_file "$FILE" "$MX" "$KP"
done
