#!/bin/sh
# Post-deploy self check for the E1 launcher / e1web / e1rs stack.
#
#   sh selfcheck.sh [--json]
#
# Read-only by contract: starts nothing, stops nothing, never mints into the
# production ticket file, never prints the token or a ticket code.  One
# PASS/FAIL/SKIP line per numbered item, with an "advice:" line on failure.
# Exit 0 when no item failed, 1 on any FAIL, 2 when the check itself cannot
# run (missing base dir).
#
#   S01 e1rs_process        S11 launcher_idle_conf
#   S02 port_18090          S12 bluetooth
#   S03 api_ping            S13 ftp_root_deny
#   S04 api_ticket_mint     S14 token_perm
#   S05 port_18080          S15 disk_budget
#   S06 api_status          S16 log_budget
#   S07 drum_state          S17 backup_budget
#   S08 drum_pads_conf      S18 pwa_files
#   S09 midi_map_0_15       S19 webroot
#   S10 launcher_running
#   S20 drift_stack
#   S21 ap_wiring
set -u
PATH=/usr/sbin:/sbin:/usr/bin:/bin:${PATH:-}
export PATH

BASE=${E1WEB_BASE:-/mnt/sdcard/e1-linux/e1web}
ROOT=${E1_SHUFFLE_ROOT:-/mnt/sdcard/e1-linux/shuffle/webroot}
DRUM_DIR=${E1_DRUM_DIR:-/mnt/sdcard/e1-linux/drum}
LAUNCHER_DIR=${E1_LAUNCHER_DIR:-/userdata/system/launcher}
LAUNCHER_RT=${E1_LAUNCHER_RT:-/tmp/e1launcher}
PORT_WEB=${E1_WEB_PORT:-18080}
PORT_RS=${E1_SHUFFLE_PORT:-18090}
MIN_USERDATA=${E1_MIN_USERDATA_KB:-2048}
MIN_SDCARD=${E1_MIN_SDCARD_KB:-10240}
GOOD_USERDATA=${E1_GOOD_USERDATA_KB:-8192}
GOOD_SDCARD=${E1_GOOD_SDCARD_KB:-32768}
JSON=0
[ "${1:-}" = "--json" ] && JSON=1

[ -d "$BASE" ] || { echo "selfcheck: base not found: $BASE" >&2; exit 2; }

npass=0
nfail=0
nskip=0
json_items=
self_error=0

esc() {
    printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

add() { # add ID NAME STATE DETAIL ADVICE
    a_id=$1
    a_name=$2
    a_state=$3
    a_detail=$4
    a_advice=${5:-}
    case "$a_state" in
        pass) npass=$((npass + 1)); a_tag=PASS ;;
        fail) nfail=$((nfail + 1)); a_tag=FAIL ;;
        *)    nskip=$((nskip + 1)); a_tag=SKIP; a_state=skip ;;
    esac
    if [ "$JSON" = 1 ]; then
        [ -n "$json_items" ] && json_items="$json_items,"
        json_items="$json_items$(printf '{"id":"%s","name":"%s","state":"%s","detail":"%s","advice":"%s"}' \
            "$a_id" "$a_name" "$a_state" "$(esc "$a_detail")" "$(esc "$a_advice")")"
    else
        printf '%-4s %s %-20s %s\n' "$a_tag" "$a_id" "$a_name" "$a_detail"
        [ "$a_state" = fail ] && [ -n "$a_advice" ] \
            && printf '     advice: %s\n' "$a_advice"
    fi
}

ok()   { add "$1" "$2" pass "$3" "${4:-}"; }
bad()  { add "$1" "$2" fail "$3" "${4:-}"; }
skip() { add "$1" "$2" skip "$3" "${4:-}"; }

port_listening() {
    hx=$(printf '%04X' "$1" 2>/dev/null) || return 1
    grep -qiE ":$hx [0-9A-F]+:[0-9A-F]+ 0A " /proc/net/tcp /proc/net/tcp6 2>/dev/null
}

want_headers() { # want_headers FILE PATTERN
    grep -qi "$2" "$1" 2>/dev/null
}

# ---- S01 e1rs process ------------------------------------------------------
sout=$(E1_SHUFFLE_STATE=/tmp/e1-shuffle sh "$BASE/shufflectl.sh" status 2>/dev/null || :)
srun=$(printf '%s\n' "$sout" | sed -n 's/^running=//p' | head -1 | tr -d '\r')
spid=$(printf '%s\n' "$sout" | sed -n 's/^pid=//p' | head -1 | tr -d '\r')
case "$spid" in ''|*[!0-9]*) spid=0 ;; esac
if [ "$srun" = 1 ] && [ "$spid" -gt 0 ] && kill -0 "$spid" 2>/dev/null; then
    ok S01 e1rs_process "pid=$spid"
else
    bad S01 e1rs_process "not running (status=${srun:-none} pid=${spid:-0})" \
        "sh $BASE/shufflectl.sh start 后重跑；日志 /tmp/e1-shuffle/e1rs.log"
fi

# ---- S02 18090 listener ----------------------------------------------------
if port_listening "$PORT_RS"; then
    ok S02 port_18090 "LISTEN"
else
    bad S02 port_18090 "port not listening" \
        "sh $BASE/shufflectl.sh stop && sh $BASE/shufflectl.sh start；看 e1rs.log 是否 bind 失败"
fi

# ---- S03 api_ping (+ contract headers) ------------------------------------
ptmp=/tmp/e1-selfcheck-ping.$$.txt
phtmp=/tmp/e1-selfcheck-ping.$$.hdr
wget -q -T 3 -S -O "$ptmp" "http://127.0.0.1:$PORT_RS/api/ping" >"$phtmp" 2>&1 || :
pbody=$(cat "$ptmp" 2>/dev/null || :)
if [ "$pbody" = "pong" ] && want_headers "$phtmp" 'x-e1-status: ok'; then
    if want_headers "$phtmp" 'x-e1-contract: 1'; then
        ok S03 api_ping "pong + status/contract headers"
    else
        bad S03 api_ping "pong but X-E1-Contract missing" \
            "e1rs 仍是旧二进制；重新部署 e1rs 后再试"
    fi
else
    bad S03 api_ping "no pong (body=${pbody:-empty})" \
        "wget 'http://127.0.0.1:$PORT_RS/api/ping' 手工确认；检查 e1rs 是否旧版"
fi
rm -f "$ptmp" "$phtmp"

# ---- S04 ticket mint (isolated temp file, --reuse) ------------------------
ttmp=/tmp/e1-selfcheck-ticket.$$
trap 'rm -f "$ttmp" "$ttmp.prev" "$ttmp.tmp."* 2>/dev/null; rm -rf "$ttmp.lock" 2>/dev/null' 0 1 2 3 15
t1out=$(E1_SHUFFLE_TICKET_FILE="$ttmp" sh "$BASE/shufflectl.sh" ticket --reuse 120 2>&1 || :)
t2out=$(E1_SHUFFLE_TICKET_FILE="$ttmp" sh "$BASE/shufflectl.sh" ticket --reuse 120 2>&1 || :)
tcode=$(printf '%s\n' "$t1out" | sed -n 's/^ticket=//p' | head -1 | tr -d '\r')
texp=$(printf '%s\n' "$t1out" | sed -n 's/^exp=//p' | head -1 | tr -d '\r')
tcode2=$(printf '%s\n' "$t2out" | sed -n 's/^ticket=//p' | head -1 | tr -d '\r')
tnow=$(date +%s)
tperm=
[ -f "$ttmp" ] && tperm=$(ls -l "$ttmp" 2>/dev/null | awk '{print $1}')
tleft=0
case "$texp" in ''|*[!0-9]*) ;; *) tleft=$((texp - tnow)) ;; esac
tlock=no
[ -d "$ttmp.lock" ] && tlock=yes
ttmpfile=$(find /tmp -maxdepth 1 -name "e1-selfcheck-ticket.$$.tmp.*" 2>/dev/null | head -1)
tstat=fail
tdetail=""
case "$tcode" in
    ''|*[!0-9a-fA-F]*) tdetail="ticket empty/non-hex" ;;
    *) [ ${#tcode} -eq 48 ] && tstat=shape; tdetail="code=48hex" ;;
esac
if [ "$tstat" = shape ]; then
    case "$tperm" in -rw-------) tstat=perm; tdetail="$tdetail mode=600" ;;
        *) tdetail="$tdetail mode=${tperm:-missing}" ;;
    esac
fi
if [ "$tstat" = perm ]; then
    if [ "$tleft" -gt 0 ] && [ "$tleft" -le 120 ]; then
        tstat=exp
        tdetail="$tdetail ttl_left=$tleft"
    else
        tdetail="$tdetail ttl_left=$tleft"
    fi
fi
if [ "$tstat" = exp ]; then
    if [ -n "$tcode2" ] && [ "$tcode2" = "$tcode" ] && [ "$tlock" = no ] && [ -z "$ttmpfile" ]; then
        tstat=ok
        tdetail="$tdetail reuse=same lock=clean"
    else
        [ "$tcode2" = "$tcode" ] || tdetail="$tdetail reuse=different"
        [ "$tlock" = no ] || tdetail="$tdetail lock=left"
        [ -z "$ttmpfile" ] || tdetail="$tdetail tmp=left"
    fi
fi
if [ "$tstat" = ok ]; then
    ok S04 api_ticket_mint "$tdetail"
else
    bad S04 api_ticket_mint "$tdetail" \
        "sh $BASE/shufflectl.sh ticket --reuse 120 手工跑；检查 /tmp 可写、urandom、sha256sum"
fi
rm -f "$ttmp" "$ttmp.prev" 2>/dev/null
rm -rf "$ttmp.lock" 2>/dev/null
trap - 0 1 2 3 15

# ---- S05 18080 listener ----------------------------------------------------
if port_listening "$PORT_WEB"; then
    ok S05 port_18080 "LISTEN"
else
    bad S05 port_18080 "port not listening" \
        "inetd 未拉起 18080；看 /tmp/e1launcher.log 的 'e1web started' 与 ps 的 inetd"
fi

# ---- S06 api_status via X-E1-Token header ---------------------------------
TOKEN=$(cat "$BASE/token" 2>/dev/null || :)
stmp=/tmp/e1-selfcheck-status.$$.json
shdr=/tmp/e1-selfcheck-status.$$.hdr
wget -q -T 5 -S --header "X-E1-Token: $TOKEN" -O "$stmp" \
    "http://127.0.0.1:$PORT_WEB/api/status" >"$shdr" 2>&1 || :
sbody=$(cat "$stmp" 2>/dev/null || :)
if [ -z "$TOKEN" ]; then
    bad S06 api_status "token file empty" \
        "确认 $BASE/token 存在且非空；不要在此命令里回显 token"
elif printf '%s' "$sbody" | grep -q '"inetd_pid"'; then
    if want_headers "$shdr" 'x-e1-contract: 1'; then
        ok S06 api_status "json keys + X-E1-Contract"
    else
        bad S06 api_status "json ok but X-E1-Contract missing" \
            "api.sh 未更新到批次 0；重新部署 api.sh"
    fi
else
    bad S06 api_status "X-E1-Token not accepted or bad json" \
        "确认 api.sh 支持 X-E1-Token 头；wget --header 'X-E1-Token: <token>' .../api/status 手工试"
fi
rm -f "$stmp" "$shdr"

# ---- S07 drum state -------------------------------------------------------
dpid=$(pidof drumd 2>/dev/null | awk '{print $1}')
dstate=${E1_DRUM_STATE_FILE:-/tmp/e1-drum-state.json}
if [ -n "$dpid" ] && kill -0 "$dpid" 2>/dev/null; then
    if [ -s "$dstate" ]; then
        dbytes=$(wc -c <"$dstate" | tr -d ' ')
        ok S07 drum_state "running pid=$dpid state=${dbytes}B"
    else
        bad S07 drum_state "running pid=$dpid but $dstate missing" \
            "重启 drumd（启动器 /drum 页或 /api/launch mode=drum start）；看 $BASE/drumd.log"
    fi
else
    ok S07 drum_state "idle (drumd not running)"
fi

# ---- S08 drum pads conf ---------------------------------------------------
padsf="$DRUM_DIR/drum.pads.conf"
if [ -f "$padsf" ]; then
    plines=$(wc -l <"$padsf" | tr -d ' ')
    pempty=$(awk 'NF==0 {n++} END {print n+0}' "$padsf" 2>/dev/null)
    if [ "$plines" -eq 16 ] && [ "$pempty" -eq 0 ]; then
        ok S08 drum_pads_conf "16 lines"
    else
        bad S08 drum_pads_conf "lines=$plines empty=$pempty" \
            "编辑 $padsf 恢复 16 行，或在 /drum 页逐个回填 pad 后保存"
    fi
else
    bad S08 drum_pads_conf "missing $padsf" \
        "从上一代 .bak 恢复，或在 /drum 页保存一次生成默认配置"
fi

# ---- S09 MIDI map 52..67 --------------------------------------------------
mapf="$DRUM_DIR/drum.map.conf"
if [ -f "$mapf" ]; then
    mok=$(awk -F= '
        /^pad[0-9]+=/ {
            p = substr($1, 4) + 0
            if ($2 ~ /^note:/) {
                n = substr($2, 6) + 0
                if (p >= 0 && p <= 15 && n == 52 + p && !(p in seen)) { seen[p] = 1; ok++ }
            }
        }
        END { print ok + 0 }
    ' "$mapf" 2>/dev/null)
    if [ "$mok" -eq 16 ]; then
        ok S09 midi_map_0_15 "pads 0-15 -> notes 52-67"
    else
        bad S09 midi_map_0_15 "mapped=$mok/16" \
            "恢复 $mapf（pad0=note:52 … pad15=note:67），或在 /drum 页重置映射"
    fi
else
    bad S09 midi_map_0_15 "missing $mapf" \
        "从 .bak 恢复 drum.map.conf；缺失时 drumd 会回落到默认映射但仍建议补齐"
fi

# ---- S10 launcher ---------------------------------------------------------
lpid=
for p in $(pidof qmlscene 2>/dev/null); do
    if tr '\0' ' ' <"/proc/$p/cmdline" 2>/dev/null | grep -q 'main.qml'; then
        lpid=$p
        break
    fi
done
if [ -n "$lpid" ]; then
    ok S10 launcher_running "pid=$lpid qmlscene main.qml"
else
    npid=$(pidof SogouE1 2>/dev/null | awk '{print $1}')
    if [ -n "$npid" ]; then
        ok S10 launcher_running "native SogouE1 pid=$npid (idle exit)"
    else
        bad S10 launcher_running "neither qmlscene main.qml nor SogouE1" \
            "看 /tmp/e1launcher.log；从钩子重启启动器或等下一次 SogouLunch"
    fi
fi

# ---- S11 launcher idle conf ----------------------------------------------
tj="$LAUNCHER_RT/token.js"
if [ -s "$tj" ]; then
    idle=$(sed -n 's/^var IDLE = \([0-9][0-9]*\);.*/\1/p' "$tj" 2>/dev/null | head -1)
    tjmode=$(ls -l "$tj" 2>/dev/null | awk '{print $1}')
    case "$idle" in
        ''|*[!0-9]*) bad S11 launcher_idle_conf "token.js without numeric IDLE" \
            "重写 $LAUNCHER_DIR/run.sh 的 IDLE 行后重跑启动器" ;;
        *) if [ "$idle" -ge 1 ] && [ "$idle" -le 300 ]; then
               ok S11 launcher_idle_conf "IDLE=${idle}s mode=${tjmode:-?}"
           else
               bad S11 launcher_idle_conf "IDLE=$idle out of 1..300" \
                   "设置 E1_LAUNCHER_IDLE 为 1..300（默认 300）后重启启动器"
           fi ;;
    esac
else
    # token.js lives on tmpfs and is removed when the launcher exits (idle
    # return to native), so its absence is only a failure while the UI runs.
    rdef=$(sed -n 's/^IDLE=${E1_LAUNCHER_IDLE:-\([0-9][0-9]*\)}.*/\1/p' \
        "$LAUNCHER_DIR/run.sh" 2>/dev/null | head -1)
    if [ -z "$lpid" ] && [ -n "$rdef" ] && [ "$rdef" -ge 1 ] && [ "$rdef" -le 300 ]; then
        skip S11 launcher_idle_conf "launcher idle; run.sh default=${rdef}s"
    else
        bad S11 launcher_idle_conf "missing $tj" \
            "启动器未跑过或 /tmp 被清；启动一次启动器生成 token.js"
    fi
fi

# ---- S12 Bluetooth --------------------------------------------------------
if [ -e /sys/class/bluetooth/hci0 ]; then
    ok S12 bluetooth "hci0 present"
elif pidof bluetoothd >/dev/null 2>&1; then
    ok S12 bluetooth "bluetoothd present"
else
    bad S12 bluetooth "no hci0 and no bluetoothd" \
        "看 /tmp/e1launcher.log 的 rtk_hciattach 段；必要时重跑 bt-up.sh"
fi

# ---- S13 FTP root + deny --------------------------------------------------
fout=$(E1_FTP_STATE=/tmp/e1-ftp sh "$BASE/ftpctl.sh" status 2>/dev/null || :)
frun=$(printf '%s\n' "$fout" | sed -n 's/^running=//p' | head -1 | tr -d '\r')
fport=$(printf '%s\n' "$fout" | sed -n 's/^port=//p' | head -1 | tr -d '\r')
froot=$(printf '%s\n' "$fout" | sed -n 's/^root=//p' | head -1 | tr -d '\r')
case "$fport" in ''|*[!0-9]*) fport=2121 ;; esac
if [ "$frun" != 1 ]; then
    skip S13 ftp_root_deny "ftp stopped (root=$froot)"
else
    ftmp=/tmp/e1-selfcheck-ftp.$$.txt
    wget -q -T 5 -O "$ftmp" "ftp://127.0.0.1:$fport/" 2>/dev/null || :
    flist=$(cat "$ftmp" 2>/dev/null || :)
    rm -f "$ftmp"
    deny=unknown
    if wget -q -T 5 -O /dev/null "ftp://127.0.0.1:$fport/e1-linux/e1web/" 2>/dev/null; then
        deny=open
    else
        deny=denied
    fi
    case "$flist" in
        *e1-linux*)
            if [ "$froot" = "/mnt/sdcard" ] && [ "$deny" = denied ]; then
                ok S13 ftp_root_deny "root=$froot e1-linux/e1web denied"
            elif [ "$deny" = open ]; then
                bad S13 ftp_root_deny "root=$froot but e1-linux/e1web is listable" \
                    "e1ftpd 拒绝规则丢失；恢复上一版二进制后重启 FTP"
            else
                bad S13 ftp_root_deny "root=$froot (expected /mnt/sdcard)" \
                    "以默认 E1_FTP_ROOT=/mnt/sdcard 重启 FTP"
            fi
            ;;
        *)
            skip S13 ftp_root_deny "running but listing unavailable (wget ftp)" \
                "用手机 FTP 客户端人工确认 PWD 与 e1-linux/e1web 550"
            ;;
    esac
fi

# ---- S14 token permissions ------------------------------------------------
tperm=$(ls -l "$BASE/token" 2>/dev/null | awk '{print $1}')
tempty=$([ -s "$BASE/token" ] && echo no || echo yes)
dperm=$(ls -l "$BASE/token.drum" 2>/dev/null | awk '{print $1}')
if [ "$tperm" = "-rw-------" ] && [ "$tempty" = no ]; then
    case "$dperm" in
        ''|-rw-------) ok S14 token_perm "token 600${dperm:+ drum 600}" ;;
        *) bad S14 token_perm "token.drum mode=$dperm" \
               "chmod 600 $BASE/token.drum；该文件由 start-drum.sh 写入" ;;
    esac
else
    bad S14 token_perm "token mode=${tperm:-missing} empty=$tempty" \
        "chmod 600 $BASE/token；空 token 用 start.sh 重新生成"
fi

# ---- S15 disk budget ------------------------------------------------------
uav=$(df -Pk /userdata 2>/dev/null | awk 'NR==2 {print $4}')
sav=$(df -Pk /mnt/sdcard 2>/dev/null | awk 'NR==2 {print $4}')
case "$uav" in ''|*[!0-9]*) uav=0 ;; esac
case "$sav" in ''|*[!0-9]*) sav=0 ;; esac
dks=ok
[ "$uav" -lt "$MIN_USERDATA" ] && dks=fail
[ "$sav" -lt "$MIN_SDCARD" ] && dks=fail
if [ "$dks" = ok ] && { [ "$uav" -lt "$GOOD_USERDATA" ] || [ "$sav" -lt "$GOOD_SDCARD" ]; }; then
    dks=warn
fi
case "$dks" in
    ok) ok S15 disk_budget "userdata=${uav}KB sdcard=${sav}KB" ;;
    warn) ok S15 disk_budget "userdata=${uav}KB sdcard=${sav}KB; warn: below good headroom (${GOOD_USERDATA}/${GOOD_SDCARD}KB)" \
             "清理 /tmp 与 .bak，或安装前先腾出空间" ;;
    *) bad S15 disk_budget "userdata=${uav}KB(<${MIN_USERDATA}) sdcard=${sav}KB(<${MIN_SDCARD})" \
           "立即清理 $BASE/*.bak 与 $DRUM_DIR/*.bak*，再部署" ;;
esac

# ---- S16 /tmp and log budget ---------------------------------------------
tused=$(df -Pk /tmp 2>/dev/null | awk 'NR==2 {print $3}')
case "$tused" in ''|*[!0-9]*) tused=0 ;; esac
biglogs=$(find /tmp "$BASE" -maxdepth 1 -type f -name '*.log' -size +1024k 2>/dev/null | head -3)
lstate=ok
[ "$tused" -gt 8192 ] && lstate=warn
[ -n "$biglogs" ] && lstate=warn
if [ "$lstate" = ok ]; then
    ok S16 log_budget "/tmp used=${tused}KB; logs <1MB"
else
    ok S16 log_budget "/tmp used=${tused}KB; warn: large logs: $(echo $biglogs)" \
        "轮转或截断 >1MB 日志（BLE hex / drumd / status）"
fi

# ---- S17 backup budget ----------------------------------------------------
bcount=$(find "$BASE" "$DRUM_DIR" "$LAUNCHER_DIR" -maxdepth 2 -type f -name '*.bak*' 2>/dev/null | wc -l | tr -d ' ')
bsize=$(find "$BASE" "$DRUM_DIR" "$LAUNCHER_DIR" -maxdepth 2 -type f -name '*.bak*' 2>/dev/null \
    | xargs du -sk 2>/dev/null | awk '{s += $1} END {print s + 0}')
bgen=$(find "$BASE" "$DRUM_DIR" -maxdepth 2 -type f -name '*.bak*' 2>/dev/null \
    | sed 's/\.bak.*$//' | sort | uniq -c | awk '$1 > 2 {n++} END {print n + 0}')
bstate=ok
[ "$bsize" -gt 32768 ] && bstate=warn
[ "$bgen" -gt 0 ] && bstate=warn
if [ "$bstate" = ok ]; then
    ok S17 backup_budget "count=$bcount size=${bsize}KB"
else
    ok S17 backup_budget "count=$bcount size=${bsize}KB gen_gt2=$bgen; warn" \
        "删除最旧一代 .bak，保留当前与上一代（每文件 2 份）"
fi

# ---- S18 PWA files --------------------------------------------------------
natmp=/tmp/e1-selfcheck-man.$$.txt
mhdr=$(wget -q -T 3 -S -O "$natmp" "http://127.0.0.1:$PORT_RS/manifest.webmanifest" 2>&1 || :)
mbody=$(cat "$natmp" 2>/dev/null || :)
rm -f "$natmp"
snhdr=$(wget -q -T 3 -S -O /dev/null "http://127.0.0.1:$PORT_RS/sw.js" 2>&1 || :)
if printf '%s' "$mbody" | grep -q '"start_url"' \
   && printf '%s' "$mhdr" | grep -q 'HTTP/1.1 200' \
   && printf '%s' "$snhdr" | grep -q 'HTTP/1.1 200'; then
    ok S18 pwa_files "manifest+sw 200"
else
    bad S18 pwa_files "manifest/sw not served (e1rs static or PWA injection broken)" \
        "确认 e1rs web/ 资源完整；curl -D - .../manifest.webmanifest 与 /sw.js 应均 200"
fi

# ---- S19 webroot integrity ------------------------------------------------
if [ ! -d "$ROOT" ]; then
    bad S19 webroot "missing: $ROOT" \
        "sh $BASE/shufflectl.sh start 会重建目录，但内容需重新部署 webroot"
else
    nf=$(find "$ROOT" -type f 2>/dev/null | wc -l | tr -d ' ')
    # The fail line used to print the fixed label "missing index/shim/assets/main.js"
    # no matter which gate broke, so a single absent file read as four lost assets.
    # Every gate is named now, and the wiring counts as one of them: the shim file on
    # disk does not give the page its MIDI input, index.html has to reference it.
    miss=
    [ -s "$ROOT/index.html" ]      || miss="$miss index.html"
    [ -s "$ROOT/e1-midi-shim.js" ] || miss="$miss e1-midi-shim.js"
    [ -d "$ROOT/assets" ]          || miss="$miss assets/"
    [ -f "$ROOT/src/main.js" ]     || miss="$miss src/main.js"
    wire=no
    shim_tags=$(grep -cF '<script src="/e1-midi-shim.js"></script>' "$ROOT/index.html" 2>/dev/null || :)
    case "$shim_tags" in
        1) wire=yes ;;
        *) : ;;
    esac
    [ "$wire" = yes ]              || miss="$miss index_html_lacks_shim_tag"
    [ "$nf" -ge 100 ]              || miss="$miss files_below_100"
    if [ -z "$miss" ]; then
        ok S19 webroot "files=$nf index+shim+assets+main.js wire=$wire"
    else
        bad S19 webroot "files=$nf missing:$miss" \
            "从备份恢复 webroot；不要用单文件 index.html 覆盖整个目录；只补 shim 接线用 MODE=shim-only sh experiments/e1rs/deploy-webroot.sh"
    fi
fi

# ---- S20 drift stack ------------------------------------------------------
# Read-only integrity of the parallel Drift ambient mixer: binary, web UI,
# catalog, 31 upstream audio segments, control/API wiring and LAN read endpoint.
DRIFT_DIR=${E1_DRIFT_DIR:-/mnt/sdcard/e1-linux/drift}
DRIFT_WEB=${E1_DRIFT_WEB_DIR:-$DRIFT_DIR/web}
DRIFT_AUDIO=${E1_DRIFT_AUDIO_DIR:-$DRIFT_DIR/audio}
DRIFT_BIN=${E1_DRIFT_BIN:-$BASE/drift/driftd}
PORT_DRIFT=${E1_DRIFT_PORT:-18099}
miss=
[ -x "$DRIFT_BIN" ]                   || miss="$miss bin"
[ -s "$DRIFT_WEB/index.html" ]        || miss="$miss index.html"
[ -s "$DRIFT_WEB/catalog.json" ]      || miss="$miss catalog.json"
[ -x "$BASE/driftctl.sh" ]            || miss="$miss driftctl.sh"
if [ -s "$BASE/api.sh" ]; then
    grep -q '/api/drift)' "$BASE/api.sh" || miss="$miss api_drift"
else
    miss="$miss api.sh"
fi
na=$(find "$DRIFT_AUDIO" -name 'aud_*.mp3' 2>/dev/null | wc -l | tr -d ' ')
[ "$na" -ge 31 ]                      || miss="$miss audio_lt_31"
# LAN control must not reintroduce URL token stashing (no QR needed).
if [ -s "$DRIFT_WEB/index.html" ] && grep -q 'e1tok=' "$DRIFT_WEB/index.html"; then
    miss="$miss token_stash"
fi
dhdr=$(wget -q -T 3 -S -O /dev/null "http://127.0.0.1:$PORT_DRIFT/status" 2>&1 || :)
printf '%s' "$dhdr" | grep -q 'HTTP/1.1 200' || miss="$miss http_status"
if [ -z "$miss" ]; then
    ok S20 drift_stack "bin+web+ctl+api+audio=$na+lan200"
else
    bad S20 drift_stack "missing:$miss" \
        "sh $BASE/driftctl.sh start；从 CI e1-drift-package 重部署 driftd/web/audio"
fi

# ---- S21 ap wiring (read-only; no AP start) -------------------------------
# Verifies the standalone AP control path is installed and wired; does not
# touch p2p0 or start hostapd/dnsmasq (selfcheck is read-only by contract).
amiss=
[ -x "$BASE/apctl.sh" ]             || amiss="$amiss apctl.sh"
[ -x "$BASE/tools/ap-start.sh" ]    || amiss="$amiss ap-start.sh"
[ -x "$BASE/tools/ap-stop.sh" ]     || amiss="$amiss ap-stop.sh"
[ -s "$BASE/api.sh" ] && grep -q '/api/ap)' "$BASE/api.sh" || amiss="$amiss api_ap"
[ -s "$LAUNCHER_DIR/qml/main.qml" ] && grep -q 'toolKey: "ap"' "$LAUNCHER_DIR/qml/main.qml" \
    || amiss="$amiss qml_ap"
if [ -z "$amiss" ]; then
    ok S21 ap_wiring "apctl+ap-start/ap-stop+api/ap+qml_ap"
else
    bad S21 ap_wiring "missing:$amiss" \
        "从 launcher/install/targets.conf 重部署 apctl.sh 与 main.qml；勿手工改 /etc/hostapd.conf"
fi

# ---- summary --------------------------------------------------------------
if [ "$JSON" = 1 ]; then
    printf '{"schema":1,"ts":%s,"summary":{"pass":%s,"warn":0,"fail":%s,"skip":%s},"checks":[%s]}\n' \
        "$(date +%s)" "$npass" "$nfail" "$nskip" "$json_items"
else
    printf 'SUMMARY pass=%s fail=%s skip=%s\n' "$npass" "$nfail" "$nskip"
fi
[ "$nfail" -eq 0 ]
