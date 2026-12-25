#!/bin/sh
# padwolfweb.sh - static padwolf host + E1 drum control, one inetd CGI.
#
#   inetd: 0.0.0.0:18091 stream tcp nowait <user> /bin/sh sh <this> /mnt/sdcard/padwolf
#
# Serves the offline padwolf tree from $1 and a same-origin API that writes
# drumd commands into the drum FIFO.  Contract v2 adds:
#   * Origin/Host/Sec-Fetch-Site checks plus an X-Padwolf header on every
#     mutating request (a custom header cannot be sent by a cross-site form
#     or by fetch(..., {mode:'no-cors'})).
#   * one persistent state file (default: the drum directory) with the
#     original kit/vol/master, the pads.conf backup md5 and the boot id.
#   * honest replies: unsupported banks, unknown samples and restores that
#     need a drumd restart no longer report a plain success.
#
# API (same origin as the page):
#   POST /e1/hit?pad=N&vel=V       -> drumd "hit N V"
#   POST /e1/stop|stopall          -> 501 unsupported (drumd is one-shot)
#   POST /e1/bank?name=A|0         -> A only; B..H and kit names are refused
#   POST /e1/sample?pad=N&file=..  -> accept the 16 preinstalled trap WAVs only
#   POST /e1/activate              -> point 16 pads at preset:pw-trap1/0..15
#   POST /e1/restore               -> roll the file back; report restart_required
#   POST /e1/export?name=x.wav     -> store request body in exports/
#   GET  /e1/status                -> live drumd/pid + state JSON
#   GET  /e1/log                   -> recent hit log (text)
#   GET  /e1/export?kind=kit       -> build kit tar in exports/, reply JSON
#   GET  /exports/                 -> HTML listing of exported files
#
# All POSTs to /e1/* need: X-Padwolf: 1 and, when Origin is present,
# Origin == http://<Host>.  OPTIONS is refused (no CORS).
#
# Offline test overrides (all optional):
#   E1_PADWOLF_ROOT, E1_DRUM_DIR, E1_CMD, E1_DRUM_STATE, E1_LOG,
#   E1_PADWOLF_STATE_DIR, E1_PIDOF, E1_AMIXER, E1_BOOT_ID, E1_MD5SUM

ROOT=${1:-${E1_PADWOLF_ROOT:-/mnt/sdcard/padwolf}}
DRUM=${E1_DRUM_DIR:-/mnt/sdcard/e1-linux/drum}
CMD=${E1_CMD:-/tmp/e1-drum.cmd}
STATE=${E1_DRUM_STATE:-/tmp/e1-drum-state.json}
LOG=${E1_LOG:-/tmp/padwolf-events.log}
# Log ceiling (P0-2): this file gets one line per pad hit, which during a live
# jam is the fastest-growing log on the board, and /tmp is a 245 MB tmpfs shared
# with the audio engines.  Same budget and same truncate-in-place rule as
# ftpctl.sh / shufflectl.sh; every request is a CGI, so the trim runs on entry.
# Only log files are trimmed -- /tmp/e1-drum-state.json ($STATE) is the launcher
# idle keep-alive source and is never touched from here.
PW_LOG_MAX=${E1_LOG_MAX:-262144}
PW_LOG_KEEP=${E1_LOG_KEEP:-65536}
case "$PW_LOG_MAX" in ''|*[!0-9]*) PW_LOG_MAX=262144 ;; esac
case "$PW_LOG_KEEP" in ''|*[!0-9]*) PW_LOG_KEEP=65536 ;; esac
[ "$PW_LOG_KEEP" -lt "$PW_LOG_MAX" ] 2>/dev/null || PW_LOG_KEEP=$((PW_LOG_MAX / 4))
cap_log_now() {
    cnf=${1:-}
    [ -f "$cnf" ] || return 0
    cnz=$(wc -c <"$cnf" 2>/dev/null || echo 0)
    case "$cnz" in ''|*[!0-9]*) return 0 ;; esac
    [ "$cnz" -gt "$PW_LOG_MAX" ] || return 0
    cnt=/tmp/.e1pwclog.$$
    if tail -c "$PW_LOG_KEEP" "$cnf" >"$cnt" 2>/dev/null; then
        cat "$cnt" >"$cnf" 2>/dev/null || :
    fi
    rm -f "$cnt" 2>/dev/null || :
}
cap_log_now "$LOG"
EXPORTS=$ROOT/exports
PADS=$DRUM/drum.pads.conf
PADS_BAK=$DRUM/drum.pads.conf.pre-padwolf
PREVKIT=${E1_PREVKIT:-/tmp/padwolf-prev-kit}
PREVVOL=${E1_PREVVOL:-/tmp/padwolf-prev-vol}
PREVMASTER=${E1_PREVMASTER:-/tmp/padwolf-prev-master}
ACTIVE=${E1_ACTIVE:-/tmp/padwolf-active}
KIT=pw-trap1
# Test/output level: 50% (drumd vol range is 0..127).
PW_VOL=64
PW_MASTER=50
MAXUPLOAD=67108864
PIDOF=${E1_PIDOF:-pidof}
AMIXER=${E1_AMIXER:-amixer}
MD5SUM=${E1_MD5SUM:-md5sum}

PSTATE_DIR=${E1_PADWOLF_STATE_DIR:-$DRUM}
PSTATE=$PSTATE_DIR/drum.padwolf-state.json
STATE_PERSISTENT=1
if [ ! -d "$PSTATE_DIR" ] || [ ! -w "$PSTATE_DIR" ]; then
    PSTATE_DIR=$ROOT/.state
    PSTATE=$PSTATE_DIR/drum.padwolf-state.json
    STATE_PERSISTENT=0
fi
if [ ! -d "$PSTATE_DIR" ] || [ ! -w "$PSTATE_DIR" ]; then
    PSTATE_DIR=/tmp
    PSTATE=$PSTATE_DIR/drum.padwolf-state.json
    STATE_PERSISTENT=0
fi

umask 022
mkdir -p "$EXPORTS" 2>/dev/null || :

reply() { # code type body
    n=$(printf '%s' "$3" | wc -c)
    printf 'HTTP/1.1 %s\r\nContent-Type: %s\r\nContent-Length: %s\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nX-E1-Status: ok\r\nX-E1-Contract: 2\r\nConnection: close\r\n\r\n%s' \
        "$1" "$2" "$n" "$3"
}

reply_file() { # code type path
    [ -f "$3" ] || { reply 404 'text/plain' 'not found'; return; }
    n=$(wc -c < "$3" 2>/dev/null || echo 0)
    printf 'HTTP/1.1 %s\r\nContent-Type: %s\r\nContent-Length: %s\r\nCache-Control: no-store\r\nX-E1-Status: ok\r\nX-E1-Contract: 2\r\nConnection: close\r\n\r\n' \
        "$1" "$2" "$n"
    cat "$3"
}

urldecode() {
    # Portable decoder: dash's printf %b ignores \xHH, so convert each %HH
    # byte to a \0ooo octal escape that both dash and busybox accept.
    _s=$1
    _out=
    while [ -n "$_s" ]; do
        _c=${_s%"${_s#?}"}
        _s=${_s#?}
        case $_c in
            +) _out="$_out " ;;
            %)
                _h=${_s%"${_s#??}"}
                _s=${_s#??}
                case $_h in
                    [0-9A-Fa-f][0-9A-Fa-f])
                        _out="$_out$(printf "\\$(printf '%03o' "$((0x$_h))")")" ;;
                    *) _out="$_out%$_h" ;;
                esac ;;
            *) _out="$_out$_c" ;;
        esac
    done
    printf '%s' "$_out"
}

mime_of() {
    ext=$(printf '%s' "${1##*.}" | tr 'A-Z' 'a-z')
    case "$ext" in
        html|htm) printf 'text/html; charset=utf-8' ;;
        js|mjs)   printf 'application/javascript; charset=utf-8' ;;
        css)      printf 'text/css; charset=utf-8' ;;
        wasm)     printf 'application/wasm' ;;
        json)     printf 'application/json' ;;
        mp3)      printf 'audio/mpeg' ;;
        wav)      printf 'audio/wav' ;;
        ogg)      printf 'audio/ogg' ;;
        flac)     printf 'audio/flac' ;;
        png)      printf 'image/png' ;;
        jpg|jpeg) printf 'image/jpeg' ;;
        gif)      printf 'image/gif' ;;
        svg)      printf 'image/svg+xml' ;;
        ico)      printf 'image/x-icon' ;;
        woff2)    printf 'font/woff2' ;;
        woff)     printf 'font/woff' ;;
        ttf)      printf 'font/ttf' ;;
        webmanifest) printf 'application/manifest+json' ;;
        txt|md)   printf 'text/plain; charset=utf-8' ;;
        tar)      printf 'application/x-tar' ;;
        zip)      printf 'application/zip' ;;
        *)        printf 'application/octet-stream' ;;
    esac
}

digits() {
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
    return 0
}

# Idle marker: one epoch second per file, written atomically so a half-written
# value never reaches the reader.  api.sh folds this into /api/status; the
# launcher only resets its idle timer on the sources listed at the call site
# below, never on the page's 2 s /e1/status poll.
ACT_MARKER=${E1_ACTIVITY_PADWOLF:-/tmp/e1-act-padwolf}

mark_activity() {
    ma_tmp="$ACT_MARKER.tmp.$$"
    if date +%s > "$ma_tmp" 2>/dev/null; then
        mv -f "$ma_tmp" "$ACT_MARKER" 2>/dev/null || :
    fi
    rm -f "$ma_tmp" 2>/dev/null || :
}

json_get() { # file key
    sed -n 's/.*"'"$2"'":[[:space:]]*"\{0,1\}\([^",}]*\)"\{0,1\}.*/\1/p' "$1" 2>/dev/null | head -1
}

md5_of() {
    [ -f "$1" ] || return 1
    if "$MD5SUM" "$1" >/dev/null 2>&1; then
        "$MD5SUM" "$1" 2>/dev/null | awk '{print $1}'
    else
        cksum "$1" 2>/dev/null | awk '{print "cksum-" $1 "-" $2}'
    fi
}

boot_id() {
    if [ -n "$E1_BOOT_ID" ]; then printf '%s' "$E1_BOOT_ID"; return; fi
    cat /proc/sys/kernel/random/boot_id 2>/dev/null || printf 'unknown'
}

drum_pid() {
    "$PIDOF" drumd >/dev/null 2>&1
}

drum_up() {
    [ -p "$CMD" ] || return 1
    drum_pid || return 1
    return 0
}

amixer_master() {
    "$AMIXER" -c 0 cget numid=79 2>/dev/null | \
        sed -n 's/.*values=\([0-9][0-9]*\),.*/\1/p' | head -1
}

# A FIFO open blocks when drumd is not reading.  Keep the writer in the
# background and poll it for at most ~2 s, so a CGI never hangs inetd.
fifo_send() {
    drum_up || return 1
    ( printf '%s\n' "$1" > "$CMD" ) </dev/null >/dev/null 2>&1 &
    p=$!
    n=0
    while kill -0 "$p" 2>/dev/null; do
        n=$((n + 1))
        if [ "$n" -ge 20 ]; then
            kill -KILL "$p" 2>/dev/null
            wait "$p" 2>/dev/null
            return 1
        fi
        sleep 0.1
    done
    wait "$p" 2>/dev/null
    rc=$?
    [ "$rc" -eq 0 ]
}

# ---- request line + headers --------------------------------------------
req=
IFS= read -r req || exit 0
req=$(printf '%s' "$req" | tr -d '\r\n')
[ -n "$req" ] || exit 0
method=${req%% *}
rest=${req#* }
target=${rest%% *}
case "$method" in
    GET|HEAD|POST|OPTIONS) ;;
    *) reply 405 'text/plain' 'method not allowed'; exit 0 ;;
esac
[ -n "$target" ] || target=/

clen=0
host= origin= referer= xpadwolf= secfetchsite=
while IFS= read -r hdr; do
    hdr=$(printf '%s' "$hdr" | tr -d '\r\n')
    [ -z "$hdr" ] && break
    key=$(printf '%s' "${hdr%%:*}" | tr 'A-Z' 'a-z' | tr -d ' ')
    val=$(printf '%s' "${hdr#*:}" | sed 's/^[[:space:]]*//')
    case "$key" in
        content-length) digits "$val" && clen=$val ;;
        host) host=$val ;;
        origin) origin=$val ;;
        referer) referer=$val ;;
        x-padwolf) xpadwolf=$val ;;
        sec-fetch-site) secfetchsite=$val ;;
    esac
done

path=${target%%\?*}
query=
case "$target" in *\?*) query=${target#*\?} ;; esac

qp() { # query param, URL-decoded
    v=$(printf '%s' "$query" | tr '&' '\n' | sed -n "s/^$1=//p" | head -1)
    urldecode "$v"
}

host_allowed() {
    h=${host%:*}
    [ -n "$h" ] || return 1
    case "$h" in
        localhost|127.*|10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*|*.local) return 0 ;;
    esac
    case "$h" in
        *[!0-9.]*) return 1 ;;
    esac
    return 0
}

csrf_ok() {
    [ -n "$xpadwolf" ] || return 1
    case "$secfetchsite" in cross-site) return 1 ;; esac
    hl=$(printf '%s' "$host" | tr 'A-Z' 'a-z')
    if [ -n "$origin" ]; then
        ol=$(printf '%s' "$origin" | tr 'A-Z' 'a-z')
        case "$ol" in
            "http://$hl"|"https://$hl") ;;
            *) return 1 ;;
        esac
        host_allowed || return 1
    fi
    if [ -n "$referer" ]; then
        rl=$(printf '%s' "$referer" | tr 'A-Z' 'a-z')
        case "$rl" in
            "http://$hl/"*|"https://$hl/"*) ;;
            *) return 1 ;;
        esac
        host_allowed || return 1
    fi
    return 0
}

case "$path" in
    /e1/*)
        if [ "$method" = OPTIONS ]; then
            reply 403 'application/json' '{"ok":false,"error":"cors_refused"}'
            exit 0
        fi
        if [ "$method" = POST ]; then
            csrf_ok || { reply 403 'application/json' '{"ok":false,"error":"csrf"}'; exit 0; }
        fi
        ;;
esac

# ---- what counts as padwolf user activity -------------------------------
# Marked:  POST /e1/*  (pad hit, activate, restore, sample/bank, upload),
#          GET /e1/export?kind=kit (a click that builds a tar),
#          GET|HEAD / or /index.html or /exports/ (someone opened the page).
# Not marked: /e1/status, /e1/log, the export downloads and every static
# asset (js/css/txt/woff2/wav) the page fetches on its own.  The 2 s status
# poll therefore cannot keep the launcher awake forever.
case "$path" in
    /e1/status|/e1/log) ;;
    /e1/*)
        if [ "$method" = POST ]; then
            mark_activity
        elif [ "$method" = GET ] && [ "$path" = /e1/export ]; then
            mark_activity
        fi
        ;;
    /|/index.html|/exports/)
        if [ "$method" = GET ] || [ "$method" = HEAD ]; then
            mark_activity
        fi
        ;;
esac

if [ "$clen" -gt 0 ] 2>/dev/null; then
    [ "$clen" -le "$MAXUPLOAD" ] || { reply 413 'application/json' '{"ok":false,"error":"too_large"}'; exit 0; }
    bodyf=/tmp/pwbody.$$
    head -c "$clen" > "$bodyf" 2>/dev/null
else
    bodyf=
fi

cleanup() {
    [ -n "$bodyf" ] && rm -f "$bodyf" 2>/dev/null
}
trap cleanup EXIT 2>/dev/null || :

# ---- persistent activation state ---------------------------------------
ORIG_KIT= ORIG_VOL= ORIG_MASTER= ORIG_VALID=0 BACKUP_MD5= BACKUP_FILE=

load_state() {
    [ -f "$PSTATE" ] || return 1
    ORIG_KIT=$(json_get "$PSTATE" orig_kit)
    ORIG_VOL=$(json_get "$PSTATE" orig_vol)
    ORIG_MASTER=$(json_get "$PSTATE" orig_master)
    ORIG_VALID=$(json_get "$PSTATE" orig_valid)
    BACKUP_MD5=$(json_get "$PSTATE" backup_md5)
    BACKUP_FILE=$(json_get "$PSTATE" backup)
    [ -n "$ORIG_VALID" ] || ORIG_VALID=0
    return 0
}

write_state() { # active pending restored restart_required
    _now=$(date '+%Y-%m-%dT%H:%M:%S')
    _bid=$(boot_id)
    _acts=$(json_get "$PSTATE" activated_at)
    _rests=$(json_get "$PSTATE" restored_at)
    [ "$3" = 1 ] && _rests=$_now
    [ "$1" = 1 ] && _acts=$_now
    _tmp="$PSTATE.tmp.$$"
    printf '{"v":2,"active":%s,"pending":%s,"restored":%s,"restart_required":%s,"boot_id":"%s","activated_at":"%s","restored_at":"%s","orig_kit":"%s","orig_vol":"%s","orig_master":"%s","orig_valid":%s,"kit":"%s","vol":%s,"master":%s,"backup":"%s","backup_md5":"%s","persistent":%s}\n' \
        "$1" "$2" "$3" "$4" "$_bid" "$_acts" "$_rests" \
        "$ORIG_KIT" "$ORIG_VOL" "$ORIG_MASTER" "${ORIG_VALID:-0}" \
        "$KIT" "$PW_VOL" "$PW_MASTER" "$BACKUP_FILE" "$BACKUP_MD5" "$STATE_PERSISTENT" \
        > "$_tmp" 2>/dev/null && mv -f "$_tmp" "$PSTATE" 2>/dev/null
}

# Capture the pre-padwolf values.  Never accept a pw config as "original":
# a backup that already contains preset:pw-trap1/ makes the state invalid,
# and an unknown kit (no drumd state, no legacy file) also makes it invalid.
capture_original() {
    ORIG_KIT= ORIG_VOL= ORIG_MASTER= ORIG_VALID=0 BACKUP_MD5= BACKUP_FILE=
    if [ -f "$STATE" ]; then
        ORIG_KIT=$(json_get "$STATE" kit)
        ORIG_VOL=$(json_get "$STATE" vol)
    fi
    [ -n "$ORIG_KIT" ] || ORIG_KIT=$(cat "$PREVKIT" 2>/dev/null)
    [ -n "$ORIG_VOL" ] || ORIG_VOL=$(cat "$PREVVOL" 2>/dev/null)
    [ -n "$ORIG_MASTER" ] || ORIG_MASTER=$(cat "$PREVMASTER" 2>/dev/null)
    [ -n "$ORIG_MASTER" ] || ORIG_MASTER=$(amixer_master)

    if [ -f "$PADS_BAK" ]; then
        if grep -q 'preset:pw-trap1/' "$PADS_BAK" 2>/dev/null; then
            ORIG_VALID=0
        else
            ORIG_VALID=1
            BACKUP_FILE=${PADS_BAK##*/}
            BACKUP_MD5=$(md5_of "$PADS_BAK")
        fi
    elif [ -f "$PADS" ] && ! grep -q 'preset:pw-trap1/' "$PADS" 2>/dev/null; then
        cp -f "$PADS" "$PADS_BAK" 2>/dev/null || :
        if [ -f "$PADS_BAK" ]; then
            ORIG_VALID=1
            BACKUP_FILE=${PADS_BAK##*/}
            BACKUP_MD5=$(md5_of "$PADS_BAK")
        fi
    fi
    [ -n "$ORIG_KIT" ] || ORIG_VALID=0
}

state_active_now() {
    [ -f "$PSTATE" ] || return 1
    [ "$(json_get "$PSTATE" active)" = 1 ] || return 1
    [ "$(json_get "$PSTATE" boot_id)" = "$(boot_id)" ] || return 1
    return 0
}

verify_backup() {
    [ -n "$BACKUP_MD5" ] || return 1
    p=$PADS_BAK
    if [ -n "$BACKUP_FILE" ]; then
        case "$BACKUP_FILE" in */*) p=$BACKUP_FILE ;; *) p=$DRUM/$BACKUP_FILE ;; esac
    fi
    [ -f "$p" ] || return 1
    now=$(md5_of "$p")
    [ "$now" = "$BACKUP_MD5" ] || return 1
    return 0
}

# ---- API ----------------------------------------------------------------
case "$path" in
    /e1/hit)
        [ "$method" = POST ] || { reply 405 'text/plain' 'use POST'; exit 0; }
        pad=$(qp pad); vel=$(qp vel)
        digits "$pad" || { reply 400 'application/json' '{"ok":false,"error":"bad_pad"}'; exit 0; }
        [ "$pad" -ge 0 ] 2>/dev/null && [ "$pad" -le 15 ] || { reply 400 'application/json' '{"ok":false,"error":"bad_pad"}'; exit 0; }
        digits "$vel" || { reply 400 'application/json' '{"ok":false,"error":"bad_vel"}'; exit 0; }
        [ "$vel" -ge 1 ] 2>/dev/null && [ "$vel" -le 127 ] || { reply 400 'application/json' '{"ok":false,"error":"bad_vel"}'; exit 0; }
        if fifo_send "hit $pad $vel"; then
            printf '%s hit pad=%s vel=%s\n' "$(date '+%Y-%m-%dT%H:%M:%S')" "$pad" "$vel" >>"$LOG" 2>/dev/null || :
            reply 200 'application/json' "$(printf '{"ok":true,"pad":%s,"vel":%s}' "$pad" "$vel")"
        else
            reply 503 'application/json' '{"ok":false,"error":"drum_not_running"}'
        fi
        exit 0
        ;;
    /e1/stop|/e1/stopall)
        [ "$method" = POST ] || { reply 405 'text/plain' 'use POST'; exit 0; }
        reply 501 'application/json' '{"ok":false,"error":"unsupported","note":"drumd is one-shot; pads decay on their own"}'
        exit 0
        ;;
    /e1/bank)
        [ "$method" = POST ] || { reply 405 'text/plain' 'use POST'; exit 0; }
        name=$(qp name)
        case "$name" in
            ''|*[!a-zA-Z0-9_-]*) reply 400 'application/json' '{"ok":false,"error":"bad_name"}'; exit 0 ;;
            0|A|a) reply 200 'application/json' '{"ok":true,"bank":"A","mapped":16,"note":"A only in this build"}'; exit 0 ;;
            1|2|3|4|5|6|7|B|b|C|c|D|d|E|e|F|f|G|g|H|h)
                reply 409 'application/json' '{"ok":false,"error":"unsupported_bank","bank":"'"$name"'","note":"only bank A (16 pads) is mapped"}'
                exit 0 ;;
        esac
        reply 409 'application/json' '{"ok":false,"error":"kit_switch_disabled","note":"kit switching is disabled in this build"}'
        exit 0
        ;;
    /e1/sample)
        [ "$method" = POST ] || { reply 405 'text/plain' 'use POST'; exit 0; }
        pad=$(qp pad); file=$(qp file)
        digits "$pad" && [ "$pad" -ge 0 ] 2>/dev/null && [ "$pad" -le 15 ] 2>/dev/null || {
            reply 409 'application/json' '{"ok":false,"error":"sample_not_available","note":"only pads 0..15"}'; exit 0; }
        base=${file##*/}
        case "$base" in
            808\ C.mp3|808\ D#.mp3|808\ F.mp3|808\ C\ Slide.mp3|\
            Kick\ Punch\ —\ Beater.mp3|Kick\ Boom\ —\ Click.mp3|Snare.mp3|Clap.mp3|\
            Rim\ —\ Twin.mp3|Hat\ Closed.mp3|Hat\ Loose.mp3|Open\ Hat.mp3|\
            Shaker.mp3|Perc\ Low.mp3|Perc\ High.mp3|Cymbal\ —\ Modal.mp3|\
            [0-9].wav|[0-9][0-9].wav)
                reply 200 'application/json' "$(printf '{"ok":true,"pad":%s,"file":"%s","preinstalled":true,"sample_rate":44100}' "$pad" "$base")" ;;
            *)
                reply 409 'application/json' "$(printf '{"ok":false,"error":"sample_not_available","file":"%s","note":"this build only has the 16 trap WAVs"}' "$base")" ;;
        esac
        exit 0
        ;;
    /e1/activate)
        [ "$method" = POST ] || { reply 405 'text/plain' 'use POST'; exit 0; }
        if state_active_now; then
            load_state || :
            reply 200 'application/json' "$(printf '{"ok":true,"active":true,"kit":"%s","pads":16,"note":"already active on this boot"}' "$KIT")"
            exit 0
        fi
        drum_up || { reply 503 'application/json' '{"ok":false,"error":"drum_not_running"}'; exit 0; }
        [ -d "$DRUM/samples/$KIT" ] || { reply 500 'application/json' '{"ok":false,"error":"kit_missing"}'; exit 0; }

        if load_state; then
            # Re-activation after a reboot or a restore: the original values
            # come from the persistent file, never from the current state.
            if [ "$ORIG_VALID" = 1 ]; then
                verify_backup || { reply 409 'application/json' '{"ok":false,"error":"original_lost","note":"pads backup missing or md5 mismatch"}'; exit 0; }
            fi
        else
            capture_original
            if [ "$ORIG_VALID" != 1 ]; then
                reply 409 'application/json' '{"ok":false,"error":"original_unknown","note":"refusing to activate without a trustworthy pre-padwolf backup"}'
                exit 0
            fi
            write_state 0 1 0 0
        fi
        write_state 0 1 0 0

        i=0
        while [ "$i" -lt 16 ]; do
            fifo_send "snd $i preset:$KIT/$i" || break
            i=$((i + 1))
        done
        if [ "$i" -lt 16 ]; then
            reply 503 'application/json' '{"ok":false,"error":"pad_set_failed"}'
            exit 0
        fi
        fifo_send "kit $KIT" || { reply 503 'application/json' '{"ok":false,"error":"kit_set_failed"}'; exit 0; }
        fifo_send "vol $PW_VOL" || { reply 503 'application/json' '{"ok":false,"error":"vol_set_failed"}'; exit 0; }
        master_set=1
        "$AMIXER" -c 0 cset numid=79 "$PW_MASTER,$PW_MASTER" >/dev/null 2>&1 || master_set=0
        write_state 1 0 0 0
        rm -f "$ACTIVE" "$PREVKIT" "$PREVVOL" "$PREVMASTER" 2>/dev/null || :
        reply 200 'application/json' "$(printf '{"ok":true,"active":true,"kit":"%s","pads":16,"vol":%s,"master":%s,"master_set":%s,"persistent":%s,"state":"%s"}' \
            "$KIT" "$PW_VOL" "$PW_MASTER" "$master_set" "$STATE_PERSISTENT" "$PSTATE")"
        exit 0
        ;;
    /e1/restore)
        [ "$method" = POST ] || { reply 405 'text/plain' 'use POST'; exit 0; }
        [ -f "$PSTATE" ] || { reply 409 'application/json' '{"ok":false,"error":"not_active"}'; exit 0; }
        load_state || :
        [ "$(json_get "$PSTATE" active)" = 1 ] || { reply 409 'application/json' '{"ok":false,"error":"not_active"}'; exit 0; }
        if [ "$ORIG_VALID" = 1 ]; then
            verify_backup || { reply 409 'application/json' '{"ok":false,"error":"backup_mismatch","note":"pads.conf backup changed; restore refused"}'; exit 0; }
        fi
        same_boot=0
        [ "$(json_get "$PSTATE" boot_id)" = "$(boot_id)" ] && same_boot=1

        restored_file=0
        if [ -f "$PADS_BAK" ]; then
            if cp -f "$PADS_BAK" "$PADS.tmp.$$" 2>/dev/null; then
                mv -f "$PADS.tmp.$$" "$PADS" 2>/dev/null && restored_file=1
            fi
            rm -f "$PADS.tmp.$$" 2>/dev/null || :
        fi

        # Live audio: vol/master take effect immediately.  Pad sources live in
        # drumd memory, so on the same boot only a drumd restart reloads them.
        if [ -n "$ORIG_VOL" ]; then fifo_send "vol $ORIG_VOL" 2>/dev/null || :; fi
        if [ -n "$ORIG_MASTER" ]; then
            "$AMIXER" -c 0 cset numid=79 "$ORIG_MASTER,$ORIG_MASTER" >/dev/null 2>&1 || :
        fi
        if [ "$same_boot" = 1 ] && [ -n "$ORIG_KIT" ]; then
            fifo_send "kit $ORIG_KIT" 2>/dev/null || :
        fi
        write_state 0 0 1 0
        # The next activate / restore reads restart_required from the file.
        if [ "$same_boot" = 1 ]; then
            _tmp="$PSTATE.tmp.$$"
            sed 's/"restart_required":0/"restart_required":1/' "$PSTATE" > "$_tmp" 2>/dev/null && mv -f "$_tmp" "$PSTATE" 2>/dev/null
        fi
        rm -f "$ACTIVE" "$PREVKIT" "$PREVVOL" "$PREVMASTER" 2>/dev/null || :
        if [ "$same_boot" = 1 ]; then
            reply 200 'application/json' "$(printf '{"ok":true,"restored":true,"restored_file":%s,"restored_kit":"%s","restored_vol":"%s","restored_master":"%s","original_valid":%s,"restart_required":true,"audio_reload":"drumd_restart_required","note":"pads.conf is back; restart drumd to reload pad sources"}' \
                "$restored_file" "$ORIG_KIT" "$ORIG_VOL" "$ORIG_MASTER" "$ORIG_VALID")"
        else
            reply 200 'application/json' "$(printf '{"ok":true,"restored":true,"restored_file":%s,"restored_kit":"%s","restored_vol":"%s","restored_master":"%s","original_valid":%s,"restart_required":false,"audio_reload":"already_reloaded_by_boot","note":"drumd rebooted since activation; pads are already original"}' \
                "$restored_file" "$ORIG_KIT" "$ORIG_VOL" "$ORIG_MASTER" "$ORIG_VALID")"
        fi
        exit 0
        ;;
    /e1/export)
        if [ "$method" = GET ]; then
            kind=$(qp kind)
            if [ "$kind" = kit ]; then
                ts=$(date '+%Y%m%d-%H%M%S')
                name="padwolf-kit-$KIT-$ts.tar"
                if [ -d "$DRUM/samples/$KIT" ] && tar cf "$EXPORTS/$name" -C "$DRUM/samples" "$KIT" 2>/dev/null; then
                    reply 200 'application/json' "$(printf '{"ok":true,"file":"%s","url":"/exports/%s"}' "$name" "$name")"
                else
                    reply 500 'application/json' '{"ok":false,"error":"tar_failed"}'
                fi
                exit 0
            fi
            reply 400 'application/json' '{"ok":false,"error":"bad_kind"}'
            exit 0
        fi
        [ "$method" = POST ] || { reply 405 'text/plain' 'use GET or POST'; exit 0; }
        [ -n "$bodyf" ] || { reply 400 'application/json' '{"ok":false,"error":"empty_body"}'; exit 0; }
        free_kb=$(df -k "$EXPORTS" 2>/dev/null | awk 'NR==2{print $4}')
        need_kb=$((clen / 1024 + 16384))
        if [ -n "$free_kb" ] && [ "$free_kb" -lt "$need_kb" ] 2>/dev/null; then
            reply 507 'application/json' '{"ok":false,"error":"no_space"}'
            exit 0
        fi
        name=$(qp name)
        case "$name" in
            ''|*[!a-zA-Z0-9._-]*) name="bounce-$(date '+%Y%m%d-%H%M%S').wav" ;;
        esac
        case "$name" in *.wav|*.WAV) ;; *) name="$name.wav" ;; esac
        tmp="$EXPORTS/.$name.$$"
        mv -f "$bodyf" "$tmp" 2>/dev/null || { reply 500 'application/json' '{"ok":false,"error":"write_failed"}'; exit 0; }
        bodyf=
        size=$(wc -c < "$tmp" 2>/dev/null || echo 0)
        chmod 644 "$tmp" 2>/dev/null || :
        mv -f "$tmp" "$EXPORTS/$name" 2>/dev/null || { reply 500 'application/json' '{"ok":false,"error":"rename_failed"}'; exit 0; }
        printf '%s export %s %s bytes\n' "$(date '+%Y-%m-%dT%H:%M:%S')" "$name" "$size" >>"$LOG" 2>/dev/null || :
        reply 200 'application/json' "$(printf '{"ok":true,"file":"%s","size":%s,"url":"/exports/%s"}' "$name" "$size" "$name")"
        exit 0
        ;;
    /e1/status)
        act=0
        state_active_now && act=1
        running=0
        drum_pid && running=1
        kit= vol=
        if [ -f "$STATE" ]; then
            kit=$(json_get "$STATE" kit)
            vol=$(json_get "$STATE" vol)
            st=$(cat "$STATE" 2>/dev/null || printf '{"running":0}')
        else
            st='{"running":0}'
        fi
        mst=$(amixer_master)
        [ -n "$mst" ] || mst=0
        ov=0; rr=0
        if load_state; then
            [ "$ORIG_VALID" = 1 ] && ov=1
            [ "$(json_get "$PSTATE" restart_required)" = 1 ] && rr=1
        fi
        reply 200 'application/json' "$(printf '{"ok":true,"active":%s,"drum_running":%s,"drum_pid":%s,"kit":"%s","vol":"%s","master":%s,"original_valid":%s,"restart_required":%s,"state_persistent":%s,"state":"%s","contract":2,"drum":%s}' \
            "$act" "$running" "$(drum_pid && printf 1 || printf 0)" "$kit" "$vol" "$mst" "$ov" "$rr" "$STATE_PERSISTENT" "$PSTATE" "$st")"
        exit 0
        ;;
    /e1/log)
        [ -f "$LOG" ] || : > "$LOG"
        body=$(tail -n 40 "$LOG" 2>/dev/null || :)
        reply 200 'text/plain; charset=utf-8' "$body"
        exit 0
        ;;
    /exports/)
        [ "$method" = GET ] || { reply 405 'text/plain' 'use GET'; exit 0; }
        body='<!doctype html><meta charset="utf-8"><title>padwolf exports</title>
<style>body{font:15px system-ui;margin:2em}td{padding:.2em .8em}a{color:#08c}</style>
<h1>padwolf exports</h1><p><a href="/">back to padwolf</a></p><table><tr><th>file</th><th>size</th></tr>'
        for f in "$EXPORTS"/*; do
            [ -f "$f" ] || continue
            bn=${f##*/}
            sz=$(wc -c < "$f" 2>/dev/null || echo 0)
            body="$body<tr><td><a href=\"/exports/$bn\">$bn</a></td><td>$sz</td></tr>"
        done
        body="$body</table>"
        reply 200 'text/html; charset=utf-8' "$body"
        exit 0
        ;;
    /e1/*)
        reply 404 'application/json' '{"ok":false,"error":"no_route"}'
        exit 0
        ;;
esac

# ---- static -------------------------------------------------------------
[ "$method" = POST ] && { reply 405 'text/plain' 'use GET'; exit 0; }
[ "$method" = OPTIONS ] && { reply 403 'application/json' '{"ok":false,"error":"cors_refused"}'; exit 0; }

sp=$(urldecode "$path")
case "$sp" in
    *..*|*'\'*) reply 400 'text/plain' 'bad path'; exit 0 ;;
esac
sp=$(printf '%s' "$sp" | sed 's://*:/:g')
[ -n "$sp" ] || sp=/
case "$sp" in /*) ;; *) sp="/$sp" ;; esac
f="$ROOT$sp"
[ -d "$f" ] && f="${f%/}/index.html"
[ -f "$f" ] || { reply 404 'text/plain' 'not found'; exit 0; }

ct=$(mime_of "$f")
if [ "$method" = HEAD ]; then
    n=$(wc -c < "$f" 2>/dev/null || echo 0)
    printf 'HTTP/1.1 200 OK\r\nContent-Type: %s\r\nContent-Length: %s\r\nCache-Control: no-store\r\nX-E1-Status: ok\r\nX-E1-Contract: 2\r\nConnection: close\r\n\r\n' "$ct" "$n"
    exit 0
fi
reply_file 200 "$ct" "$f"
exit 0
