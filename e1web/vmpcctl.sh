#!/bin/sh
# vmpcctl.sh - start/stop the VMPC headless audio engine for the E1 launcher.
#
#   vmpcctl.sh status
#   vmpcctl.sh start
#   vmpcctl.sh stop
#   vmpcctl.sh volup            (VMPC output gain +5%, only while running)
#   vmpcctl.sh voldown          (VMPC output gain -5%, only while running)
#   vmpcctl.sh volume N         (set VMPC output gain to N percent, 0..100)
#   vmpcctl.sh hit NOTE VEL     (trigger one sampler voice over the ctl FIFO)
#   vmpcctl.sh panic            (all sound off, engine keeps running)
#   vmpcctl.sh detail           (running state + engine status: voices/program/xruns)
#   vmpcctl.sh midi ST D1 D2    (BLE-framed MIDI channel message over the MIDI FIFO)
#
# Backend: vmpc-headless, an aarch64 cross-built ALSA host for the VMPC2000XL
# sampler core (no GUI, audio only).  It renders to an ALSA playback device
# (default hw:0,0) and is driven by BLE/raw MIDI over a FIFO.  There is NO LAN
# port: this is a local audio engine, like drumd/picoloop, not a web server.
#
# Isolation from drum/picoloop (never touch their FIFO/process):
#   * own state dir /tmp/e1-vmpc.
#   * --midi-fifo / --ctl-fifo point at VMPC-only paths, never the drum FIFO
#     (/tmp/e1-drum-midi.fifo is the vmpc-headless built-in default, so it is
#     always overridden here).
#   * process identity is matched by cmdline vmpc-headless AND environ
#     E1_VMPC_MARKER=1, so leftover cleanup can never kill another engine.
#
# Deployment: binary + bundled sysroot libs (libasound 1.1.5 / glibc-2.26) +
# documents live in VMPC_HOME (/mnt/sdcard/e1-linux/vmpc).  The engine runs
# through its bundled ld-linux --library-path (see RUN_PRE) so it never mixes
# the device libc.  If the tree is missing, `start` reports no_server/bad_root.
#
# Prints key=value lines, never credentials:
#   running=0|1 pid= alsa= root= released=0|1 error=CODE
# Exit 0 when the requested state holds, 1 otherwise.
set -u
PATH=/usr/sbin:/sbin:/usr/bin:/bin:${PATH:-}
export PATH

STATE=${E1_VMPC_STATE:-/tmp/e1-vmpc}
DATA=${E1_VMPC_DATA:-/mnt/sdcard/e1-linux/vmpc/documents}
ALSA=${E1_VMPC_ALSA:-hw:0,0}
MIDI=${E1_VMPC_MIDI_FIFO:-/tmp/e1-vmpc-midi.fifo}
CTL=${E1_VMPC_CTL_FIFO:-/tmp/e1-vmpc-ctl.fifo}
PIDF="$STATE/pid"
GAINF="$STATE/gain"
ENVF="$STATE/env"
LOG="$STATE/vmpc.log"
# The host writes one METRIC line per --metrics seconds (default 5 s, about
# 2.4 KB/min) and logs every MIDI event unless --quiet-midi.  Neither has an
# upper bound for a long-running engine, and /tmp is a 245 MB tmpfs.  Use a
# 60 s health line, keep MIDI event logging off by default, and cap both the
# tmpfs log and the engine's own documents/vmpc.log at 256 KiB (keep 64 KiB).
# Soak/debug runs can still override with E1_VMPC_METRICS / E1_VMPC_QUIET_MIDI=0.
METRICS=${E1_VMPC_METRICS:-60}
QUIET_MIDI=${E1_VMPC_QUIET_MIDI:-1}
LOG_MAX=${E1_VMPC_LOG_MAX:-262144}
LOG_KEEP=${E1_VMPC_LOG_KEEP:-65536}
case "$METRICS" in ''|*[!0-9]*) METRICS=60 ;; esac
[ "$METRICS" -ge 1 ] 2>/dev/null || METRICS=60
case "$LOG_MAX" in ''|*[!0-9]*) LOG_MAX=262144 ;; esac
case "$LOG_KEEP" in ''|*[!0-9]*) LOG_KEEP=65536 ;; esac

SELF_DIR=$(cd "$(dirname "$0")" 2>/dev/null && pwd || :)
# Log ceiling = shared trimmer, started through an exec chain (see the CGI fd
# hygiene note below); -watch keeps this script's own identity guard, i.e. the
# trimmer exits as soon as no vmpc-headless process is left.
LOGCAP=${E1_VMPC_LOGCAP:-$SELF_DIR/logcap.sh}
# Engine lives in its own tree (binary + bundled sysroot libs + documents),
# never inside e1web/, so deployment cannot pollute the web/service dir.
VMPC_HOME=${E1_VMPC_HOME:-/mnt/sdcard/e1-linux/vmpc}
LIBDIR=${E1_VMPC_LIB:-$VMPC_HOME/lib}
LOADER="$LIBDIR/ld-linux-aarch64.so.1"
BIN=${E1_VMPC_BIN:-}
[ -n "$BIN" ] || BIN="$VMPC_HOME/vmpc-headless"
# Real-time config on E1 (RK3308): 512-frame engine blocks.  ALSA latency is
# the buffer knob.  50 ms was the earlier verified clean run (32-voice stress,
# xruns=0; 256/20ms xruns).  On 2026-12-09 the default was raised to 100 ms and
# measured on device: alsa: buffer=4410 frames (100.00 ms), period=882 frames
# (20.00 ms), rate=44100, xruns=0 over a 45 s idle soak (32-voice stress at
# 100 ms has NOT been re-run; E1_VMPC_LATENCY_US=50000 restores the old value).
FRAMES=${E1_VMPC_FRAMES:-512}
LATENCY=${E1_VMPC_LATENCY_US:-100000}
# Bundled-loader isolation: invoke our own ld-linux with --library-path so the
# engine resolves libasound/glibc-2.26 from VMPC_HOME/lib, never the device
# libc.  RUN_PRE is empty when no bundled loader exists (direct-exec fallback).
RUN_PRE=
[ -x "$LOADER" ] && RUN_PRE="$LOADER --library-path $LIBDIR"

mkdir -p "$STATE" 2>/dev/null || :
chmod 700 "$STATE" 2>/dev/null || :

die() { printf 'error=%s\n' "$1"; exit 1; }
kv() { sed -n "s/^$1=//p" "$ENVF" 2>/dev/null | head -1 | tr -d '\r'; }

# Bounded one-line write to the engine ctl FIFO.  The write runs in a background
# subshell reaped within ~0.5 s, so a vanished reader can never hang the caller:
# this script is spawned per request by the inetd CGI and must return promptly.
ctl_write() {
    [ -p "$CTL" ] || return 1
    ( printf '%s\n' "$1" >"$CTL" 2>/dev/null ) &
    cw_wp=$!
    cw_n=0
    while [ "$cw_n" -lt 5 ] && kill -0 "$cw_wp" 2>/dev/null; do sleep 0.1; cw_n=$((cw_n + 1)); done
    cw_timed=0
    while [ "$cw_n" -lt 5 ] && kill -0 "$cw_wp" 2>/dev/null; do sleep 0.1; cw_n=$((cw_n + 1)); done
    if kill -0 "$cw_wp" 2>/dev/null; then
        kill -KILL "$cw_wp" 2>/dev/null || :
        cw_timed=1
    fi
    wait "$cw_wp" 2>/dev/null
    cw_rc=$?
    [ "$cw_timed" -eq 0 ] && [ "$cw_rc" -eq 0 ]
}

# CGI fd hygiene.  When this script runs under vmpcweb.sh/api.sh, the command
# substitution that captures its output lives on a high fd (11/12 observed on
# device).  Any detached child that inherits that fd keeps the pipe's write end
# open, so the CGI's $(sh vmpcctl.sh start) never sees EOF and the HTTP response
# hangs until the engine exits.  The engine lines below therefore close fds
# 3..15 explicitly; the engine opens its own fifo/pcm fds after exec, so it
# loses nothing.  (Same defect seen on 2026-12-09 via api.sh: POST /api/vmpc
# action=start never returned while cap_log_loop held pipe:[51906].)
#
# 2026-12-10 device re-test (exp-fd.sh, busybox ash 1.27.2): closing 3..15 on a
# backgrounded *shell function* does NOT release that pipe -- the fork keeps both
# write ends and the substitution still never returns.  Only a child that goes
# through exec is clean, because ash marks those pipes CLOEXEC.  Anything detached
# must therefore be an exec'd program (setsid sh logcap.sh ...), which is why the
# inline cap_log_loop is gone; the engine lines already were, so they stay.

# True only for OUR vmpc-headless instance: cmdline matches AND environ carries
# the VMPC marker.  drumd/picoloop/e1rs never match, so cleanup is safe.
is_vmpc() {
    rp=$1
    rc=$(tr '\0' ' ' < "/proc/$rp/cmdline" 2>/dev/null || :)
    case "$rc" in *vmpc-headless*) ;; *) return 1 ;; esac
    tr '\0' '\n' < "/proc/$rp/environ" 2>/dev/null | grep -q "^E1_VMPC_MARKER=1$"
}

running_pid() {
    [ -f "$PIDF" ] || return 1
    rp=$(cat "$PIDF" 2>/dev/null || :)
    case "$rp" in ''|*[!0-9]*) return 1 ;; esac
    kill -0 "$rp" 2>/dev/null || return 1
    is_vmpc "$rp" || return 1
    printf '%s' "$rp"; return 0
}

leftover_pids() {
    for d in /proc/[0-9]*; do
        lp=${d#/proc/}
        [ "$lp" = "$$" ] && continue
        [ -r "$d/cmdline" ] || continue
        lc=$(tr '\0' ' ' <"$d/cmdline" 2>/dev/null || :)
        case "$lc" in *vmpc-headless*) ;; *) continue ;; esac
        is_vmpc "$lp" && printf '%s\n' "$lp"
    done
}

clean_leftovers() {
    cpids=$(leftover_pids)
    [ -n "$cpids" ] || return 0
    printf '[vmpcctl] cleaning leftover vmpc-headless: %s\n' "$(echo $cpids)" >>"$LOG" 2>/dev/null || :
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

trim_file() { # trim_file FILE MAX KEEP: cap an append-only log in place
    tf=$1; tmax=$2; tkeep=$3
    # Guard first: on the very first start $DATA/vmpc.log does not exist yet, and
    # ash reports the failed `<` itself (the command's 2>/dev/null is applied
    # after), which would put a stray non-key=value line into api.sh's
    # sout=$( sh vmpcctl.sh start ) CGI output.  Same shape as logcap.sh.
    [ -f "$tf" ] || return 0
    tsz=$(wc -c <"$tf" 2>/dev/null || echo 0)
    case "$tsz" in ''|*[!0-9]*) return 0 ;; esac
    [ "$tsz" -gt "$tmax" ] || return 0
    [ -L "$tf" ] && return 0
    ttmp=$(mktemp "${TMPDIR:-/tmp}/.e1vmctl.XXXXXX" 2>/dev/null || :)
    [ -n "$ttmp" ] || return 0
    if tail -c "$tkeep" "$tf" >"$ttmp" 2>/dev/null; then
        # Truncate in place: the engine holds an O_APPEND fd on this inode.
        cat "$ttmp" >"$tf" 2>/dev/null || :
    fi
    rm -f "$ttmp" 2>/dev/null || :
}

emit_up() {
    printf 'running=1\npid=%s\nalsa=%s\nroot=%s\n' "$1" "$ALSA" "$DATA"
    eu_g=$(cat "$GAINF" 2>/dev/null | tr -d '\r' || :)
    case "$eu_g" in ''|*[!0-9]*) eu_g=100 ;; esac
    printf 'gain=%s\n' "$eu_g"
}

do_start() {
    if p=$(running_pid); then
        emit_up "$p"; return 0
    fi
    rm -f "$PIDF" "$ENVF" "$GAINF"
    clean_leftovers || die leftover_stuck
    [ -x "$BIN" ] || die no_server
    [ -d "$DATA" ] || die bad_root

    : >"$LOG" 2>/dev/null || :
    # The engine appends one "Mpc is ready" block per start to documents/
    # vmpc.log and never trims it.  Cap it here, before this start appends.
    trim_file "$DATA/vmpc.log" "$LOG_MAX" "$LOG_KEEP"
    # Audio engine: no LAN bind, no port.  VMPC-only FIFO paths are created by
    # vmpc-headless itself (mkfifo); they never collide with the drum FIFO.
    vm_opt="--metrics=$METRICS"
    [ "$QUIET_MIDI" = 1 ] && vm_opt="$vm_opt --quiet-midi"
    if command -v setsid >/dev/null 2>&1; then
        setsid sh -c 'echo $$ >"$1"; shift; exec "$@"' sh "$PIDF" \
            env E1_VMPC_MARKER=1 $RUN_PRE "$BIN" \
                   --device="$ALSA" --documents="$DATA" \
                   --frames="$FRAMES" --alsa-latency-us="$LATENCY" \
                   --midi-fifo="$MIDI" --ctl-fifo="$CTL" \
                   --fifo-format=ble --duration=0 --gain-file="$GAINF" \
                   $vm_opt \
            >>"$LOG" 2>&1 </dev/null \
            3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- 10>&- 11>&- 12>&- 13>&- 14>&- 15>&- &
    else
        sh -c 'echo $$ >"$1"; shift; exec "$@"' sh "$PIDF" \
            env E1_VMPC_MARKER=1 $RUN_PRE "$BIN" \
                   --device="$ALSA" --documents="$DATA" \
                   --frames="$FRAMES" --alsa-latency-us="$LATENCY" \
                   --midi-fifo="$MIDI" --ctl-fifo="$CTL" \
                   --fifo-format=ble --duration=0 --gain-file="$GAINF" \
                   $vm_opt \
            >>"$LOG" 2>&1 </dev/null \
            3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- 10>&- 11>&- 12>&- 13>&- 14>&- 15>&- &
    fi
    # Readiness poll, same reason as shufflectl/readerctl: the engine plus its
    # bundled loader is read from /mnt/sdcard, and a cold read can beat a single
    # `sleep 1` -- the failure branch below then TERM's the engine that was about
    # to come up.  Bounded so a real start failure still fails fast.
    pr=0
    while [ "$pr" -lt 6 ]; do
        running_pid >/dev/null 2>&1 && break
        sleep 0.5
        pr=$((pr + 1))
    done
    if p=$(running_pid); then
        printf 'alsa=%s\nroot=%s\n' "$ALSA" "$DATA" >"$ENVF"
        # CGI fd hygiene: the trimmer must be an EXEC'd program, not a forked
        # subshell of this script (see the note above), or api.sh's
        # sout=$( sh vmpcctl.sh start ... ) never reaches EOF and the page hangs
        # on 'starting' -- which is exactly the 2026-12-09 incident this line
        # used to paper over with `3>&- .. 15>&-`.  -watch keeps the old
        # is_vmpc() identity guard.
        if [ -f "$LOGCAP" ]; then
            setsid sh "$LOGCAP" -watch vmpc-headless "$LOG" "$LOG_MAX" "$LOG_KEEP" \
                </dev/null >/dev/null 2>&1 &
        else
            setsid sh -c '
                while tr "\0" " " <"/proc/$1/cmdline" 2>/dev/null | grep -q vmpc-headless
                do
                    sleep 60
                    csz=$(wc -c <"$2" 2>/dev/null || echo 0)
                    [ "$csz" -gt "$3" ] 2>/dev/null || continue
                    [ -L "$2" ] && continue
                    ctt=$(mktemp /tmp/.e1vmcap.XXXXXX 2>/dev/null || :)
                    [ -n "$ctt" ] || continue
                    tail -c "$4" "$2" >"$ctt" 2>/dev/null && cat "$ctt" >"$2" 2>/dev/null
                    rm -f "$ctt" 2>/dev/null
                done' sh "$p" "$LOG" "$LOG_MAX" "$LOG_KEEP" \
                </dev/null >/dev/null 2>&1 &
        fi
        emit_up "$p"; return 0
    fi
    reason=$(tail -n 2 "$LOG" 2>/dev/null | tr '\n' ' ' || :)
    printf '[vmpcctl] start failed: %s\n' "$reason" >>"$LOG" 2>/dev/null || :
    p=$(cat "$PIDF" 2>/dev/null || :)
    case "$p" in ''|*[!0-9]*) ;; *)
        kill -TERM -"$p" 2>/dev/null || kill -TERM "$p" 2>/dev/null || :
        kill -KILL -"$p" 2>/dev/null || kill -KILL "$p" 2>/dev/null || : ;;
    esac
    rm -f "$PIDF"
    die start_failed
}

do_stop() {
    p=$(running_pid) || p=
    if [ -z "$p" ]; then
        rm -f "$PIDF" "$ENVF" "$GAINF"
        clean_leftovers || :
        printf 'running=0\nalsa=%s\nroot=%s\nreleased=1\n' "$ALSA" "$DATA"; return 0
    fi
    # Instant mute FIRST: ask the engine to panic (finish every sustaining /
    # looping voice) and quit (drop the buffered PCM tail) over its ctl FIFO.
    # This silences output within one audio block, before - and even if - the
    # signal path below is slow.  Bounded background write so a vanished reader
    # can never hang stop.
    if [ -p "$CTL" ]; then
        ( printf 'panic\nquit\n' >"$CTL" 2>/dev/null ) &
        wp=$!
        n=0
        while [ "$n" -lt 5 ] && kill -0 "$wp" 2>/dev/null; do sleep 0.1; n=$((n + 1)); done
        kill "$wp" 2>/dev/null || :
        wait "$wp" 2>/dev/null || :
    fi
    kill -TERM -"$p" 2>/dev/null || kill -TERM "$p" 2>/dev/null || :
    n=0
    while [ "$n" -lt 5 ] && kill -0 "$p" 2>/dev/null; do sleep 1; n=$((n + 1)); done
    if kill -0 "$p" 2>/dev/null; then
        kill -KILL -"$p" 2>/dev/null || kill -KILL "$p" 2>/dev/null || :
        sleep 1
    fi
    clean_leftovers || :
    rm -f "$PIDF" "$ENVF" "$GAINF"
    released=1
    kill -0 "$p" 2>/dev/null && released=0
    printf 'running=0\nalsa=%s\nroot=%s\nreleased=%s\n' "$ALSA" "$DATA" "$released"
    [ "$released" = 1 ] || { printf 'error=stop_failed\n'; return 1; }
    return 0
}

# Forward a gain command to the running engine, then read back the percent it
# publishes to GAINF.  Only acts while VMPC is running; otherwise the volume
# keys leave system behaviour untouched.
send_gain() {
    sg_cmd=$1
    p=$(running_pid) || { printf 'running=0\nerror=not_running\n'; return 1; }
    if [ ! -p "$CTL" ]; then printf 'running=1\npid=%s\nerror=no_ctl\n' "$p"; return 1; fi
    ctl_write "$sg_cmd" || { printf 'running=1\npid=%s\nerror=fifo_write_failed\n' "$p"; return 1; }
    sleep 0.1  # engine publishes gain within one block (~16 ms)
    sg_g=$(cat "$GAINF" 2>/dev/null | tr -d '\r' || :)
    case "$sg_g" in ''|*[!0-9]*) sg_g=100 ;; esac
    printf 'running=1\npid=%s\ngain=%s\n' "$p" "$sg_g"
    return 0
}

# --- web UI endpoints, used by vmpcweb.sh (independent port 18097) ----------
# Trigger one sampler voice.  The DEPLOYED engine build needs the literal "hit "
# keyword: on 2026-12-09 pid 20704 logged "cmd: 36 100" and did NOT start a voice,
# while "cmd: hit 42 99" produced "hit note=42 vel=99".  The 12-08 package wrote
# the bare "<note> <vel>" line, which this parser silently ignores.
send_hit() {
    h_note=$1; h_vel=$2
    case "$h_note" in ''|*[!0-9]*) h_note=36 ;; esac
    case "$h_vel"  in ''|*[!0-9]*) h_vel=100 ;; esac
    [ "$h_note" -le 127 ] || h_note=127
    [ "$h_vel"  -le 127 ] || h_vel=127
    p=$(running_pid) || { printf 'running=0\nerror=not_running\n'; return 1; }
    if [ ! -p "$CTL" ]; then printf 'running=1\npid=%s\nerror=no_ctl\n' "$p"; return 1; fi
    ctl_write "hit $h_note $h_vel" || { printf 'running=1\npid=%s\nerror=fifo_write_failed\n' "$p"; return 1; }
    printf 'running=1\npid=%s\nnote=%s\nvel=%s\n' "$p" "$h_note" "$h_vel"
    return 0
}

# All sound off without quitting: the engine finishes every sustaining / looping
# voice, so a held pad goes silent instead of droning on.
send_panic() {
    p=$(running_pid) || { printf 'running=0\nerror=not_running\n'; return 1; }
    if [ ! -p "$CTL" ]; then printf 'running=1\npid=%s\nerror=no_ctl\n' "$p"; return 1; fi
    ctl_write "panic" || { printf 'running=1\npid=%s\nerror=fifo_write_failed\n' "$p"; return 1; }
    printf 'running=1\npid=%s\npanic=1\n' "$p"
    return 0
}

# Running state + the engine's own status line (program/voices/sounds/xruns).
# Asks the engine to publish "status:" into LOG, then reads the last one back.
# logLine() prefixes every engine line with "[vmpc-host] ", so the grep MUST BE
# UNANCHORED -- the 12-08 package used '^status:' and therefore always parsed 0.
# trim_file then caps the tmpfs log, which the page's 1.5 s poll grows ~5 KB/min.
do_detail() {
    if p=$(running_pid); then
        emit_up "$p"
        if [ -p "$CTL" ]; then
            ctl_write "status"
            sleep 0.2
        fi
        dl=$(grep 'status: ' "$LOG" 2>/dev/null | tail -1 | tr -d '\r' || :)
        # status: active=A program=P sounds=S notes=N xruns=X blocks=B gain=G%
        for f in active program sounds notes xruns blocks; do
            dv=$(printf '%s\n' "$dl" | sed -n "s/.*[ ]$f=\([0-9]*\).*/\1/p" | head -1)
            case "$dv" in ''|*[!0-9]*) dv=0 ;; esac
            printf '%s=%s\n' "$f" "$dv"
        done
        trim_file "$LOG" "$LOG_MAX" "$LOG_KEEP"
    else
        printf 'running=0\nalsa=%s\nroot=%s\n' "$ALSA" "$DATA"
    fi
}

# Send one BLE-framed MIDI channel message to the engine MIDI FIFO.  Canonical
# packet (matches the E1 BLE bridge filter and the host parser): 80 80 <status>
# <d1> <d2>.  Only 2-data-byte messages parse cleanly -- note off/on 0x80-0x9F
# and CC 0xB0-0xBF -- so anything else falls back to note-on.  Whether a message
# does anything audible depends on the engine's active MIDI-control preset; pads
# use send_hit instead and are preset-independent.
send_midi() {
    m_st=$1; m_d1=$2; m_d2=$3
    case "$m_st" in ''|*[!0-9]*) m_st=144 ;; esac
    case "$m_d1" in ''|*[!0-9]*) m_d1=0 ;; esac
    case "$m_d2" in ''|*[!0-9]*) m_d2=0 ;; esac
    [ "$m_st" -le 255 ] || m_st=144
    case "$m_st" in
        12[89]|1[3-5][0-9]|17[6-9]|18[0-9]|19[01]) ;;
        *) m_st=144 ;;
    esac
    [ "$m_d1" -le 127 ] || m_d1=127
    [ "$m_d2" -le 127 ] || m_d2=127
    p=$(running_pid) || { printf 'running=0\nerror=not_running\n'; return 1; }
    if [ ! -p "$MIDI" ]; then printf 'running=1\npid=%s\nerror=no_midi\n' "$p"; return 1; fi
    o_st=$(printf '%03o' "$m_st"); o_d1=$(printf '%03o' "$m_d1"); o_d2=$(printf '%03o' "$m_d2")
    ( exec 3<>"$MIDI" 2>/dev/null && printf "\\200\\200\\$o_st\\$o_d1\\$o_d2" >&3 ) 2>/dev/null &
    mw_wp=$!
    mw_n=0
    while [ "$mw_n" -lt 5 ] && kill -0 "$mw_wp" 2>/dev/null; do sleep 0.1; mw_n=$((mw_n + 1)); done
    mw_timed=0
    while [ "$mw_n" -lt 5 ] && kill -0 "$mw_wp" 2>/dev/null; do sleep 0.1; mw_n=$((mw_n + 1)); done
    if kill -0 "$mw_wp" 2>/dev/null; then
        kill -KILL "$mw_wp" 2>/dev/null || :
        mw_timed=1
    fi
    wait "$mw_wp" 2>/dev/null
    mw_rc=$?
    if [ "$mw_timed" -ne 0 ] || [ "$mw_rc" -ne 0 ]; then
        printf 'running=1\npid=%s\nerror=fifo_write_failed\n' "$p"
        return 1
    fi
    printf 'running=1\npid=%s\nst=%s\nd1=%s\nd2=%s\n' "$p" "$m_st" "$m_d1" "$m_d2"
    return 0
}

cmd=${1:-status}
shift 2>/dev/null || :
case "$cmd" in
    status)
        if p=$(running_pid); then
            emit_up "$p"
        else
            printf 'running=0\nalsa=%s\nroot=%s\n' "$ALSA" "$DATA"
        fi
        ;;
    start)   do_start ;;
    stop)    do_stop ;;
    volup)   send_gain "gainup" ;;
    voldown) send_gain "gaindown" ;;
    volume)  send_gain "gain ${1:-100}" ;;
    hit)     send_hit "${1:-36}" "${2:-100}" ;;
    panic)   send_panic ;;
    detail)  do_detail ;;
    midi)    send_midi "${1:-144}" "${2:-0}" "${3:-0}" ;;
    *)       die bad_action ;;
esac