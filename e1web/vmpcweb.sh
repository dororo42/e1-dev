#!/bin/sh
set -eu
# Independent VMPC web service (own port, default 18097), spawned by inetd per
# connection exactly like api.sh on 18080.  VMPC is a headless local ALSA engine
# with no frontend of its own; this serves a full MPC2000XL-style control page
# (16 pads, LCD, data wheel, transport, banks, function/menu keys) that really
# drives vmpc-headless through vmpcctl.sh.  NOT the shared 18080 (PicoLoop).
# Never touches drumd/picoloop.  stdin/stdout are the inetd socket.
#
# Control surface (see vmpcctl.sh):
#   start/stop/volup/voldown/volume N : engine + master gain (ctl FIFO)
#   hit NOTE VEL                      : trigger a pad/sampler note (ctl FIFO)
#   panic                             : all-sound-off (ctl FIFO)
#   detail                            : running + engine status (program/voices)
#   midi ST D1 D2                     : BLE-framed MIDI note/CC (engine MIDI FIFO)
# Pads/banks/volume/stop/start/LCD are preset-independent (always live).  The
# sequencer transport + screen-navigation keys have no headless ctl command;
# they are sent as MIDI-control messages and only act if a matching preset is
# active, so the page gates them behind an explicit "MIDI control" toggle.
PATH=/usr/sbin:/sbin:/usr/bin:/bin:${PATH:-}
export PATH
BASE=${1:-/mnt/sdcard/e1-linux/e1web}
VMPC_PORT=${E1_VMPC_PORT:-18097}
cr=$(printf '\r')

reply() {
    code=$1; type=$2; body=$3
    size=$(printf '%s' "$body" | wc -c)
    printf 'HTTP/1.1 %s\r\nContent-Type: %s\r\nContent-Length: %s\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n%s' \
        "$code" "$type" "$size" "$body"
}

# ---- request line + headers (mirrors api.sh inetd contract) ----
IFS= read -r -t 3 -n 1024 line || exit 0
line=${line%"$cr"}
method=${line%% *}
tail=${line#* }
path=${tail%% *}
query=
case "$path" in *\?*) query=${path#*\?}; path=${path%%\?*} ;; esac

content_length=0
request_hdr=
count=0
while [ "$count" -lt 24 ]; do
    IFS= read -r -t 1 -n 2048 header || break
    header=${header%"$cr"}
    [ -n "$header" ] || break
    lname=$(printf '%s' "$header" | tr 'A-Z' 'a-z')
    case "$lname" in
        content-length:*)
            value=$(printf '%s' "$header" | cut -d: -f2 | tr -d ' ')
            case "$value" in ''|*[!0-9]*) content_length=0 ;; *) content_length=$value ;; esac
            ;;
        x-e1-request:*) request_hdr=$(printf '%s' "$header" | cut -d: -f2- | tr -d ' \r') ;;
    esac
    count=$((count + 1))
done
[ "$content_length" -le 8192 ] || { reply '413' 'text/plain' 'body too large'; exit 0; }
body_in=
if [ "$content_length" -gt 0 ]; then
    body_in=$(dd bs=1 count="$content_length" 2>/dev/null || :)
fi

# ---- vmpcctl bridge: run an action, map every key=value line to JSON ----
# Generic mapper: numeric values -> JSON numbers, running -> bool, the rest ->
# escaped strings.  ok reflects the vmpcctl exit status; a fallback error is
# added when the action failed without printing one.  The key pattern allows
# digits (d1/d2) -- /^[a-z]+=/ silently dropped every key that was not pure
# letters, so a midi reply came back without its data bytes.
emit_json() {
    act=$1; a2=${2:-}; a3=${3:-}; a4=${4:-}
    vstat=0
    case "$act" in
        start)
            mkdir -p "$CGI_TMP" 2>/dev/null || :
            ej_f="$CGI_TMP/start.$$"
            [ -d "$CGI_TMP" ] || ej_f="/tmp/e1-vmpc-start.$$"
            run_detached "$ej_f" start
            if [ -f "$ej_f.done" ]; then
                vout=$(cat "$ej_f" 2>/dev/null || :)
                vstat=$(cat "$ej_f.done" 2>/dev/null || echo 1)
                case "$vstat" in ''|*[!0-9]*) vstat=1 ;; esac
            else
                # Never saw the child finish.  Report what is actually true via
                # the non-detaching status path instead of guessing, so the page
                # shows the engine up (it usually is) rather than a false error.
                vout=$(sh "$BASE/vmpcctl.sh" status 2>&1) || :
                if printf '%s\n' "$vout" | grep -q '^running=1$'; then vstat=0; else vstat=1; fi
                printf '%s\n' '[vmpcweb] start_done_marker_timeout' >>"$CGI_TMP/note.log" 2>/dev/null || :
            fi
            rm -f "$ej_f" "$ej_f.done" 2>/dev/null || :
            ;;
        volume) vout=$(sh "$BASE/vmpcctl.sh" volume "$a2" 2>&1) || vstat=$? ;;
        hit)    vout=$(sh "$BASE/vmpcctl.sh" hit "$a2" "$a3" 2>&1) || vstat=$? ;;
        midi)   vout=$(sh "$BASE/vmpcctl.sh" midi "$a2" "$a3" "$a4" 2>&1) || vstat=$? ;;
        *)      vout=$(sh "$BASE/vmpcctl.sh" "$act" 2>&1) || vstat=$? ;;
    esac
    vok=true; [ "$vstat" -ne 0 ] && vok=false
    printf '%s\n' "$vout" | awk -v ok="$vok" -v port="$VMPC_PORT" '
        function esc(s,  i,c,o){ o=""; for(i=1;i<=length(s);i++){ c=substr(s,i,1);
            if(c=="\\") o=o "\\\\"; else if(c=="\"") o=o "\\\""; else if(c!="\r") o=o c } return o }
        BEGIN{ printf "{\"ok\":%s,\"port\":%s", ok, port; seenerr=0 }
        /^[a-z][a-z0-9_]*=/ {
            k=$0; sub(/=.*/,"",k); v=$0; sub(/^[^=]*=/,"",v); gsub(/\r/,"",v);
            if(k=="running"){ printf ",\"running\":%s", (v=="1"?"true":"false"); next }
            if(k=="error"){ seenerr=1; printf ",\"error\":\"%s\"", esc(v); next }
            if(v ~ /^[0-9]+$/){ sub(/^0+/,"",v); if(v=="")v="0"; printf ",\"%s\":%s", k, v; next }
            printf ",\"%s\":\"%s\"", k, esc(v)
        }
        END{ if(ok=="false" && !seenerr) printf ",\"error\":\"vmpc_failed\""; print "}" }
    '
}

# Cold-start-safe runner for actions that leave detached children behind.
# `start` spawns the engine (setsid) and the log capper, and a command
# substitution around them only terminates when EVERY holder of the pipe's write
# end closes it.  On device that never happened: both cold starts on 2026-12-09
# left `sh .../vmpcctl.sh start` subshells attached to the CGI substitution pipe
# (pipe:[200869], fds 0/1 and 10/11) and POST action=start hung until the client
# gave up at 20 s while the engine itself came up fine.  So start's output goes
# to a FILE and the CGI polls a done marker -- the response never depends on a
# pipe reaching EOF.  The detached child still closes fds 3..15 (vmpcctl.sh does
# the same for its own children) so nothing downstream can inherit the socket.
CGI_TMP=${E1_VMPC_CGI_TMP:-/tmp/e1-vmpc-cgi}
run_detached() {  # run_detached OUTFILE -- vmpcctl.sh ARGUMENTS
    rd_out=$1; shift
    rm -f "$rd_out" "$rd_out.done" 2>/dev/null || :
    # fd 0/1/2 of the detached group are redirected BEFORE the fork matters, so
    # the subshell itself never keeps the CGI substitution pipe (which is what
    # busybox ash leaves on fd 1 and a high fd) open behind the response.
    ( sh "$BASE/vmpcctl.sh" "$@"; printf '%s\n' "$?" >"$rd_out.done" ) \
        </dev/null >"$rd_out" 2>&1 \
        3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- 10>&- 11>&- 12>&- 13>&- 14>&- 15>&- &
    rd_n=0
    # vmpcctl start is ~1.2 s (sleep 1 + pid check); 12 s is a generous cap.
    while [ "$rd_n" -lt 48 ] && [ ! -f "$rd_out.done" ]; do sleep 0.25; rd_n=$((rd_n + 1)); done
}

# pull one urlencoded field from body+query
field() { printf '%s' "$body_in&$query" | tr '&' '\n' | sed -n "s/^$1=//p" | head -1 | tr -d '\r'; }
num() { case "$1" in ''|*[!0-9]*) printf '%s' "$2" ;; *) printf '%s' "$1" ;; esac; }

# ---- idle marker (read by api.sh on 18080, see activity_now there) ------
# Written atomically with one epoch second.  Marked: a state-changing
# POST /control (start/stop/hit/volume/volup/voldown/panic/midi) and GET /,
# i.e. someone opened or played with the page.  Never marked: GET /detail --
# the page polls it every 1.5 s -- and GET /status, nor the read-only
# POST action=status|detail variants, so polling cannot keep the launcher awake.
ACT_MARKER=${E1_ACTIVITY_VMPC:-/tmp/e1-act-vmpc}

mark_activity() {
    ma_tmp="$ACT_MARKER.tmp.$$"
    if date +%s > "$ma_tmp" 2>/dev/null; then
        mv -f "$ma_tmp" "$ACT_MARKER" 2>/dev/null || :
    fi
    rm -f "$ma_tmp" 2>/dev/null || :
}

case "$path" in
    /status)
        [ "$method" = GET ] || { reply '405' 'text/plain' 'method not allowed'; exit 0; }
        reply '200' 'application/json; charset=utf-8' "$(emit_json status)"
        ;;
    /detail)
        [ "$method" = GET ] || { reply '405' 'text/plain' 'method not allowed'; exit 0; }
        reply '200' 'application/json; charset=utf-8' "$(emit_json detail)"
        ;;
    /control)
        # LAN page is token-free (like PicoLoop/Drummer), but state-changing POSTs
        # require the custom X-E1-Request header so a cross-site form cannot drive
        # the engine (simple forms cannot set it without a CORS preflight).
        [ "$method" = POST ] || { reply '405' 'text/plain' 'use POST'; exit 0; }
        [ "$request_hdr" = 1 ] || { reply '403' 'application/json; charset=utf-8' '{"ok":false,"error":"bad_csrf"}'; exit 0; }
        act=$(field action)
        case "$act" in
            ''|status|detail) ;;
            *) mark_activity ;;
        esac
        case "$act" in
            start|stop|volup|voldown|panic|detail|status)
                reply '200' 'application/json; charset=utf-8' "$(emit_json "$act")" ;;
            volume)
                v=$(num "$(field val)" 100)
                reply '200' 'application/json; charset=utf-8' "$(emit_json volume "$v")" ;;
            hit)
                n=$(num "$(field note)" 36); v=$(num "$(field vel)" 100)
                reply '200' 'application/json; charset=utf-8' "$(emit_json hit "$n" "$v")" ;;
            midi)
                s=$(num "$(field st)" 144); d1=$(num "$(field d1)" 0); d2=$(num "$(field d2)" 0)
                reply '200' 'application/json; charset=utf-8' "$(emit_json midi "$s" "$d1" "$d2")" ;;
            *)
                reply '200' 'application/json; charset=utf-8' "$(emit_json status)" ;;
        esac
        ;;
    /)
        [ "$method" = GET ] || { reply '405' 'text/plain' 'method not allowed'; exit 0; }
        mark_activity
        body=$(cat <<'HTMLEOF'
<!doctype html>
<html lang="zh"><head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no">
<meta name="theme-color" content="#1b1d20">
<title>E1 VMPC2000XL</title>
<style>
:root{
  --chassis:#23262a; --panel:#2e3237; --panel2:#383d43; --edge:#15171a;
  --ink:#c9d1d9; --dim:#7d8791; --line:#454b52;
  --lcd-bg:#16241a; --lcd:#8ef0a6; --lcd-dim:#3f7a52;
  --acc:#f0a92e; --acc2:#49b675; --red:#e0533d; --blue:#4a90d9;
  --pad:#3a3f45; --pad-hit:#f0a92e;
}
*{box-sizing:border-box;-webkit-tap-highlight-color:transparent}
html,body{margin:0}
body{background:#0d0f11;color:var(--ink);font-family:ui-monospace,"SF Mono",Consolas,"Liberation Mono",monospace;
  padding:10px;display:flex;justify-content:center;min-height:100vh}
.wrap{width:100%;max-width:1080px}
.chassis{background:linear-gradient(180deg,#2b2f34,#1e2125);border:1px solid #0a0b0d;border-radius:14px;
  padding:14px;box-shadow:0 10px 40px rgba(0,0,0,.6),inset 0 1px 0 rgba(255,255,255,.05)}
/* top bar */
.top{display:flex;align-items:center;gap:12px;flex-wrap:wrap;margin-bottom:12px}
.brand{font-size:18px;font-weight:700;letter-spacing:2px;color:#e8edf2}
.brand b{color:var(--acc)}
.brand small{display:block;font-size:9px;letter-spacing:3px;color:var(--dim);font-weight:400}
.led{display:flex;align-items:center;gap:6px;font-size:11px;letter-spacing:1px;color:var(--dim)}
.dot{width:9px;height:9px;border-radius:50%;background:#4a4f55;box-shadow:0 0 0 1px #0006}
.dot.on{background:var(--acc2);box-shadow:0 0 8px var(--acc2)}
.spacer{flex:1}
.btn{font-family:inherit;background:linear-gradient(180deg,var(--panel2),var(--panel));color:var(--ink);
  border:1px solid var(--edge);border-radius:6px;padding:8px 12px;font-size:12px;letter-spacing:1px;cursor:pointer;
  box-shadow:0 2px 0 #14161a,inset 0 1px 0 rgba(255,255,255,.06);user-select:none;touch-action:manipulation}
.btn:active{transform:translateY(1px);box-shadow:0 1px 0 #14161a}
.btn.on{color:#0d0f11;background:linear-gradient(180deg,#6ee7a0,#37a866);border-color:#1c5c37}
.btn.warn{color:#ffd9cf;border-color:#5c2419}
.btn.warn:active{background:#5c2419}
.btn.sm{padding:6px 9px;font-size:11px}
/* upper panel: lcd + right cluster */
.upper{display:grid;grid-template-columns:1fr 300px;gap:12px}
.lcdcol{display:flex;flex-direction:column;gap:8px;min-width:0}
.lcd{background:var(--lcd-bg);border:3px solid #0c1410;border-radius:6px;padding:10px 12px;
  box-shadow:inset 0 0 24px #0a1a10,0 0 0 1px #3a4a3e;font-size:13px;line-height:1.55;color:var(--lcd);
  text-shadow:0 0 6px #4fdf8a66;min-height:132px;position:relative;overflow:hidden}
.lcd .scr{color:var(--lcd-dim);font-size:10px;letter-spacing:2px}
.lcd .big{font-size:16px;letter-spacing:1px}
.lcd .row{display:flex;justify-content:space-between;gap:8px}
.lcd .dim{color:var(--lcd-dim)}
.lcd .bar{height:7px;background:#0c1a11;border:1px solid #2c4636;border-radius:3px;margin-top:6px;overflow:hidden}
.lcd .bar i{display:block;height:100%;background:linear-gradient(90deg,#37a866,#8ef0a6);width:0%}
/* pid line: own flow row, right-aligned.  It used to be position:absolute;
   bottom:8px, which landed on top of the NOTE/BANK row (the LCD content is
   taller than min-height, so the last row already sits at the box bottom). */
.lcd .cursor{display:block;text-align:right;margin-top:4px;color:var(--lcd-dim);font-size:10px}
.softkeys{display:grid;grid-template-columns:repeat(6,1fr);gap:6px}
.softkeys .btn{padding:7px 2px;font-size:10px;text-align:center}
/* right cluster */
.cluster{display:flex;flex-direction:column;gap:10px}
.wheelrow{display:flex;align-items:center;gap:12px;background:var(--panel);border:1px solid var(--edge);border-radius:8px;padding:10px}
.wheel{width:84px;height:84px;border-radius:50%;flex:none;cursor:ns-resize;touch-action:none;position:relative;
  background:radial-gradient(circle at 50% 38%,#4a5058,#22262b 70%);border:2px solid #101215;
  box-shadow:0 3px 8px #0008,inset 0 2px 3px rgba(255,255,255,.08)}
.wheel .mark{position:absolute;left:50%;top:7px;width:4px;height:20px;margin-left:-2px;border-radius:2px;background:var(--acc);transform-origin:50% 35px}
.wheel .cap{position:absolute;inset:26px;border-radius:50%;background:radial-gradient(circle at 50% 40%,#3a4048,#1c2025);border:1px solid #0d0f11}
.wheelinfo{flex:1;min-width:0}
.wheelinfo .lab{font-size:10px;letter-spacing:2px;color:var(--dim)}
.wheelinfo .val{font-size:24px;color:var(--acc);font-weight:700}
.wheelbtns{display:flex;gap:6px;margin-top:6px}
.navgrid{display:grid;grid-template-columns:repeat(3,1fr);gap:6px}
.navgrid .btn{padding:9px 2px;font-size:11px;text-align:center}
.numgrid{display:grid;grid-template-columns:repeat(5,1fr);gap:6px}
.numgrid .btn{padding:9px 2px;font-size:12px;text-align:center}
/* transport */
.transport{display:flex;gap:6px;flex-wrap:wrap;align-items:center;margin:12px 0;padding:10px;
  background:var(--panel);border:1px solid var(--edge);border-radius:8px}
.transport .btn{flex:1;min-width:62px;text-align:center}
.tlabel{font-size:9px;letter-spacing:2px;color:var(--dim);width:100%;margin-bottom:2px}
.btn.rec.on{background:linear-gradient(180deg,#f0705a,#c0392b);color:#fff;border-color:#7c2418}
/* lower panel: controls + pads */
.lower{display:grid;grid-template-columns:210px 1fr;gap:12px}
.ctrlcol{display:flex;flex-direction:column;gap:10px}
.group{background:var(--panel);border:1px solid var(--edge);border-radius:8px;padding:10px}
.group .glab{font-size:9px;letter-spacing:2px;color:var(--dim);margin-bottom:7px}
.bankrow{display:grid;grid-template-columns:repeat(4,1fr);gap:6px}
.bankrow .btn{padding:9px 2px;text-align:center;font-weight:700}
.bankrow .btn.on{background:linear-gradient(180deg,#f0c14e,#d99a20);color:#1a1408;border-color:#8a6512}
.togglerow{display:grid;grid-template-columns:1fr 1fr;gap:6px}
.slider{width:100%;margin:6px 0;accent-color:var(--acc);height:22px}
.slrow{display:flex;justify-content:space-between;font-size:10px;color:var(--dim);letter-spacing:1px}
.slrow b{color:var(--acc)}
/* pads */
.padwrap{background:var(--panel);border:1px solid var(--edge);border-radius:8px;padding:12px}
.padhead{display:flex;justify-content:space-between;align-items:center;margin-bottom:10px}
.padhead .glab{font-size:9px;letter-spacing:2px;color:var(--dim)}
.pads{display:grid;grid-template-columns:repeat(4,1fr);gap:10px}
.pad{aspect-ratio:1/1;border-radius:8px;border:1px solid #14161a;cursor:pointer;position:relative;
  background:linear-gradient(180deg,#454b52,#2c3137);box-shadow:0 3px 0 #191c20,inset 0 1px 0 rgba(255,255,255,.07);
  display:flex;flex-direction:column;align-items:center;justify-content:center;gap:2px;touch-action:none;user-select:none;
  transition:background .04s,box-shadow .04s}
.pad .pn{font-size:15px;font-weight:700;color:#aeb6bd}
.pad .nn{font-size:9px;color:var(--dim);letter-spacing:1px}
.pad.hit{background:linear-gradient(180deg,#f6c453,#e09a1e);box-shadow:0 0 16px #f0a92e88,0 1px 0 #8a6512}
.pad.hit .pn,.pad.hit .nn{color:#231a06}
.pad:active{transform:translateY(1px)}
/* legend */
.legend{margin-top:12px;font-size:10px;color:var(--dim);line-height:1.7;display:flex;gap:16px;flex-wrap:wrap;align-items:center}
.legend .k{display:inline-flex;align-items:center;gap:5px}
.tag{font-size:8px;padding:1px 4px;border-radius:3px;letter-spacing:1px}
.tag.live{background:#1c5c37;color:#9ff0bb}
.tag.midi{background:#5c4a12;color:#f0d68a}
.midi-off .midictl{opacity:.45}
.note{font-size:10px;color:var(--dim);line-height:1.6;margin-top:8px}
/* status banner + idle pads + panic hold */
.banner{display:none;margin:0 0 10px;padding:8px 12px;border-radius:6px;font-size:12px;letter-spacing:1px;border:1px solid transparent}
.banner.show{display:block}
.banner.info{background:#16283a;border-color:#2c4a6a;color:#9cc4e8}
.banner.warn{background:#33280f;border-color:#6a5220;color:#f0c878}
.banner.err{background:#331915;border-color:#6a2c22;color:#f0a898}
.pads.idle .pad{opacity:.5}
.btn.holding{background:linear-gradient(180deg,#f0705a,#c0392b);color:#fff;border-color:#7c2418}
.btn:disabled{opacity:.6;cursor:default}
/* responsive */
@media(max-width:820px){
  .btn{min-height:40px}.btn.sm{min-height:36px}
  .upper{grid-template-columns:1fr}
  .cluster{flex-direction:row;flex-wrap:wrap}
  .wheelrow{flex:1;min-width:200px}
  .navgrid{flex:1;min-width:150px}
  .numgrid{flex:1;min-width:150px;grid-template-columns:repeat(5,1fr)}
  .lower{grid-template-columns:1fr}
  .ctrlcol{flex-direction:row;flex-wrap:wrap}
  .ctrlcol .group{flex:1;min-width:150px}
  .padwrap{order:-1}
}
@media(max-width:480px){
  body{padding:6px}
  .btn{min-height:42px}.btn.sm{min-height:38px}
  .chassis{padding:10px;border-radius:10px}
  .brand{font-size:15px}
  .pads{gap:7px}
  .pad .pn{font-size:13px}
  .transport .btn{min-width:52px;font-size:11px;padding:8px 4px}
  .lcd{font-size:12px;min-height:120px}
}
</style></head>
<body><div class="wrap"><div class="chassis" id="chassis">

  <div class="top">
    <div class="brand">VMPC<b>2000XL</b><small>E1 SAMPLER &middot; PORT <span id="port">18097</span></small></div>
    <div class="led"><span class="dot" id="led"></span><span id="state">未启动</span></div>
    <div class="spacer"></div>
    <button class="btn" id="engine">启动引擎</button>
    <button class="btn warn sm" id="panic">PANIC</button>
  </div>

  <div class="banner" id="banner"></div>

  <div class="upper">
    <div class="lcdcol">
      <div class="lcd">
        <div class="scr" id="lcd-scr">MAIN &middot; STATUS</div>
        <div class="row big"><span id="lcd-prog">PROGRAM &ndash;</span><span id="lcd-run" class="dim">STOP</span></div>
        <div class="row"><span>ACTIVE <b id="lcd-active">0</b></span><span>SOUNDS <b id="lcd-sounds">0</b></span></div>
        <div class="row"><span>XRUN <b id="lcd-xrun">0</b></span><span>GAIN <b id="lcd-gain">100%</b></span></div>
        <div class="bar"><i id="lcd-bar"></i></div>
        <div class="row dim" style="margin-top:6px;font-size:11px"><span id="lcd-note">NOTE &ndash;</span><span id="lcd-bank">BANK A</span></div>
        <div class="cursor" id="lcd-pid">pid &ndash;</div>
      </div>
      <div class="softkeys">
        <button class="btn sm midictl" data-midi="13">F1</button>
        <button class="btn sm midictl" data-midi="14">F2</button>
        <button class="btn sm midictl" data-midi="50">F3</button>
        <button class="btn sm midictl" data-midi="42">F4</button>
        <button class="btn sm midictl" data-midi="33">F5</button>
        <button class="btn sm midictl" data-midi="34">F6</button>
      </div>
    </div>

    <div class="cluster">
      <div class="wheelrow">
        <div class="wheel" id="wheel"><div class="mark" id="wheelmark"></div><div class="cap"></div></div>
        <div class="wheelinfo">
          <div class="lab">DATA WHEEL &middot; MASTER GAIN</div>
          <div class="val"><span id="gainval">100</span>%</div>
          <div class="wheelbtns">
            <button class="btn sm" id="vdn">&minus;</button>
            <button class="btn sm" id="vup">+</button>
          </div>
        </div>
      </div>
      <div class="navgrid">
        <button class="btn sm midictl" data-midi="52">MAIN</button>
        <button class="btn sm midictl" data-midi="54">&#9650;</button>
        <button class="btn sm midictl" data-midi="111">ENTER</button>
        <button class="btn sm midictl" data-midi="12">&#9664;</button>
        <button class="btn sm midictl" data-midi="55">&#9660;</button>
        <button class="btn sm midictl" data-midi="66">&#9654;</button>
      </div>
      <div class="numgrid">
        <button class="btn sm numkey">1</button><button class="btn sm numkey">2</button>
        <button class="btn sm numkey">3</button><button class="btn sm numkey">4</button>
        <button class="btn sm numkey">5</button><button class="btn sm numkey">6</button>
        <button class="btn sm numkey">7</button><button class="btn sm numkey">8</button>
        <button class="btn sm numkey">9</button><button class="btn sm numkey">0</button>
      </div>
    </div>
  </div>

  <div class="transport">
    <div class="tlabel">TRANSPORT &middot; LOCATE</div>
    <button class="btn rec midictl" data-midi="73">REC</button>
    <button class="btn midictl" data-midi="80">OVERDUB</button>
    <button class="btn" id="tstop">STOP</button>
    <button class="btn midictl" data-midi="82">PLAY</button>
    <button class="btn midictl" data-midi="83">PLAY&#9654;</button>
    <button class="btn sm midictl" data-midi="71">&#9664;&#9664;</button>
    <button class="btn sm midictl" data-midi="72">&#9654;&#9654;</button>
    <button class="btn sm midictl" data-midi="70">GO TO</button>
    <button class="btn sm midictl" data-midi="53">TAP</button>
  </div>

  <div class="lower">
    <div class="ctrlcol">
      <div class="group">
        <div class="glab">PAD BANK</div>
        <div class="bankrow">
          <button class="btn on" data-bank="0">A</button>
          <button class="btn" data-bank="1">B</button>
          <button class="btn" data-bank="2">C</button>
          <button class="btn" data-bank="3">D</button>
        </div>
      </div>
      <div class="group">
        <div class="glab">LEVEL</div>
        <div class="togglerow">
          <button class="btn sm" id="fulllevel">FULL</button>
          <button class="btn sm" id="sixteen">16 LVL</button>
        </div>
        <div class="slrow"><span>VELOCITY</span><b id="velval">100</b></div>
        <input class="slider" id="vel" type="range" min="1" max="127" value="100">
      </div>
      <div class="group">
        <div class="glab">MASTER VOLUME</div>
        <div class="slrow"><span>GAIN</span><b id="volval">100%</b></div>
        <input class="slider" id="vol" type="range" min="0" max="100" value="100">
      </div>
    </div>

    <div class="padwrap">
      <div class="padhead">
        <span class="glab">PADS &middot; <span id="padbank">BANK A</span> &middot; NOTE <span id="padrange">36&ndash;51</span></span>
        <span class="glab" id="padmode">VEL 100</span>
      </div>
      <div class="pads" id="pads"></div>
    </div>
  </div>

  <div class="legend">
    <span class="k"><span class="tag live">LIVE</span> pad / bank / gain / stop / engine / LCD</span>
    <span class="k"><span class="tag midi">MIDI</span> transport / F1-F6 / cursor (preset-dependent)</span>
    <span class="k"><button class="btn sm" id="miditoggle">MIDI 控制: 关</button></span>
  </div>
  <div class="note" id="note">
    本机采样引擎控制台。Pad 直接触发采样音色，与 MIDI 预设无关；换 Bank 即换一组 Pad 音区。
    传输/功能/光标键按上游 MPC Studio 映射发送，仅在引擎激活对应 MIDI 控制预设时生效；默认关闭以免误触。
  </div>

</div></div>
<script>
(function(){
"use strict";
var running=false, gain=100, bank=0, fullLevel=false, sixteen=false, baseVel=100, midiOn=false;
var BANK_BASE=[36,52,68,84], BANK_NAME=["A","B","C","D"];
var NOTES=["C","C#","D","D#","E","F","F#","G","G#","A","A#","B"];
function noteName(n){ return NOTES[n%12]+(Math.floor(n/12)-1); }
function $(id){ return document.getElementById(id); }
function post(act,extra){
  var b="action="+act; if(extra){ for(var k in extra){ b+="&"+k+"="+extra[k]; } }
  return fetch("/control",{method:"POST",headers:{"X-E1-Request":"1","Content-Type":"application/x-www-form-urlencoded"},body:b,cache:"no-store"})
    .then(function(r){return r.json();}).catch(function(){return {ok:false,offline:true};});
}
/* ---- status banner (disconnect / not-started / transient hints) ---- */
var bannerTimer=null;
function banner(msg,kind,sticky){
  var el=$("banner"); if(!el) return;
  el.textContent=msg||""; el.className="banner"+(kind?" "+kind:"")+(msg?" show":"");
  el.dataset.sticky=(msg&&sticky)?"1":"0";
  if(bannerTimer){clearTimeout(bannerTimer);bannerTimer=null;}
  if(msg&&!sticky){bannerTimer=setTimeout(function(){el.className="banner";el.dataset.sticky="0";},2600);}
}
function setOffline(){ $("led").className="dot"; setTxt("state","连接断开"); banner("连接断开 · 正在重试…","err",true); }
/* ---- pads (multi-touch: one pointerdown per finger; per-pad flash timer) ---- */
var padsEl=$("pads"), padEls=[], padTimers=[];
function buildPads(){
  padsEl.innerHTML=""; padEls=[]; padTimers=[];
  for(var i=0;i<16;i++){
    var n=BANK_BASE[bank]+i;
    var d=document.createElement("div");
    d.className="pad"; d.setAttribute("data-i",i); d.setAttribute("role","button");
    d.setAttribute("aria-label","Pad "+(i+1)+" "+noteName(n));
    d.innerHTML='<span class="pn">'+(i+1)+'</span><span class="nn">'+noteName(n)+'</span>';
    (function(idx,el){
      el.addEventListener("pointerdown",function(e){ e.preventDefault(); hitPad(idx,el); });
    })(i,d);
    padsEl.appendChild(d); padEls.push(d); padTimers.push(null);
  }
  $("padbank").textContent="BANK "+BANK_NAME[bank];
  $("padrange").textContent=BANK_BASE[bank]+"–"+(BANK_BASE[bank]+15);
  $("lcd-bank").textContent="BANK "+BANK_NAME[bank];
}
function padVel(i){
  if(fullLevel) return 127;
  if(sixteen) return Math.max(1,Math.round(127*(i+1)/16));
  return baseVel;
}
function hitPad(i,el){
  if(!running){ flashNeedStart(); banner("引擎未启动 · 先点「启动引擎」","warn"); return; }
  var n=BANK_BASE[bank]+i, v=padVel(i);
  if(padTimers[i]) clearTimeout(padTimers[i]);
  el.classList.add("hit");
  padTimers[i]=setTimeout(function(){ el.classList.remove("hit"); padTimers[i]=null; },110);
  $("lcd-note").textContent="NOTE "+n+" "+noteName(n)+" VEL "+v;
  post("hit",{note:n,vel:v}).then(function(j){
    if(j&&j.offline){ setOffline(); }
    else if(j&&j.ok===false&&j.error==="not_running"){ running=false; reflectRun(); flashNeedStart(); }
  });
}
function flashNeedStart(){ var e=$("engine"); e.classList.add("warn"); setTimeout(function(){e.classList.remove("warn");},600); }
/* ---- render status (diff-throttled DOM writes) ---- */
var last={};
function setTxt(id,v){ if(last[id]!==v){ last[id]=v; var e=$(id); if(e)e.textContent=v; } }
function reflectRun(){
  $("led").className="dot"+(running?" on":"");
  setTxt("state",running?"运行中":"未启动");
  var e=$("engine"); e.textContent=running?"停止引擎":"启动引擎"; e.className="btn"+(running?" on":"");
  setTxt("lcd-run",running?"RUN":"STOP");
  padsEl.classList.toggle("idle",!running);
}
function render(j){
  if(!j) return;
  if(j.offline){ setOffline(); return; }
  if(typeof j.port==="number") setTxt("port",j.port);
  running=!!j.running; reflectRun();
  if(typeof j.gain==="number"){ gain=j.gain; syncGain(); }
  setTxt("lcd-pid","pid "+(j.pid||"–"));
  if(typeof j.program==="number") setTxt("lcd-prog","PROGRAM "+(j.program||0)+(j.program===0?" · DEMO KIT":""));
  if(typeof j.active==="number"){ setTxt("lcd-active",j.active); $("lcd-bar").style.width=Math.min(100,j.active*3)+"%"; }
  if(typeof j.sounds==="number") setTxt("lcd-sounds",j.sounds);
  if(typeof j.xruns==="number") setTxt("lcd-xrun",j.xruns);
  if(!running) banner("引擎未启动 · 点「启动引擎」开始","info",true);
  else { var b=$("banner"); if(b&&b.dataset.sticky==="1") banner(""); }
}
function syncGain(){
  setTxt("gainval",gain); setTxt("volval",gain+"%"); setTxt("lcd-gain",gain+"%");
  $("vol").value=gain; $("wheelmark").style.transform="rotate("+(gain*2.7-135)+"deg)";
}
var pollTimer=null;
function poll(){ fetch("/detail",{cache:"no-store"}).then(function(r){return r.json();}).then(render).catch(function(){setOffline();}); }
function startPoll(){ if(!pollTimer) pollTimer=setInterval(poll,1500); }
function stopPoll(){ if(pollTimer){clearInterval(pollTimer);pollTimer=null;} }
document.addEventListener("visibilitychange",function(){ if(document.hidden){stopPoll();} else {poll();startPoll();} });
/* ---- engine / panic / stop ---- */
$("engine").onclick=function(){
  var e=$("engine"); e.disabled=true; e.textContent=running?"停止中…":"启动中…";
  post(running?"stop":"start").then(function(j){
    e.disabled=false;
    if(j&&j.offline){ setOffline(); reflectRun(); return; }
    render(j); setTimeout(poll,400);
  });
};
function doPanic(){
  post("panic").then(function(j){ if(j&&j.offline){setOffline();return;} render(j); });
  $("lcd-note").textContent="ALL SOUND OFF"; banner("ALL SOUND OFF","warn");
}
/* PANIC mis-touch guard: press-and-hold 350ms to fire; early release cancels */
(function(){
  var p=$("panic"), ht=null, fired=false;
  function down(e){ e.preventDefault(); fired=false; p.classList.add("holding");
    ht=setTimeout(function(){ fired=true; p.classList.remove("holding"); doPanic(); },350); }
  function up(){ if(ht){clearTimeout(ht);ht=null;} p.classList.remove("holding");
    if(!fired) banner("PANIC 需按住 0.35 秒","info"); }
  p.addEventListener("pointerdown",down);
  p.addEventListener("pointerup",up);
  p.addEventListener("pointerleave",up);
  p.addEventListener("pointercancel",up);
})();
$("tstop").onclick=function(){ doPanic(); };
/* ---- gain: wheel / buttons / slider (UI immediate, post debounced 120ms) ---- */
var gainTimer=null, gainPending=null;
function flushGain(){
  if(gainPending===null) return; var g=gainPending; gainPending=null;
  post("volume",{val:g}).then(function(j){ if(j&&j.offline){setOffline();return;} if(j&&typeof j.gain==="number"){gain=j.gain;syncGain();} });
}
function setGain(g){ g=Math.max(0,Math.min(100,Math.round(g))); gain=g; syncGain(); gainPending=g;
  if(gainTimer)clearTimeout(gainTimer); gainTimer=setTimeout(flushGain,120); }
$("vup").onclick=function(){ setGain(gain+5); };
$("vdn").onclick=function(){ setGain(gain-5); };
$("vol").oninput=function(){ setGain(+this.value); };
$("vol").onchange=function(){ if(gainTimer)clearTimeout(gainTimer); flushGain(); };
var wheel=$("wheel"), wdrag=false, wy=0, wg=0;
wheel.addEventListener("pointerdown",function(e){ wdrag=true; wy=e.clientY; wg=gain; wheel.setPointerCapture(e.pointerId); e.preventDefault(); });
wheel.addEventListener("pointermove",function(e){ if(!wdrag)return; setGain(wg+(wy-e.clientY)*0.6); });
wheel.addEventListener("pointerup",function(){ wdrag=false; if(gainTimer)clearTimeout(gainTimer); flushGain(); });
wheel.addEventListener("pointercancel",function(){ wdrag=false; });
wheel.addEventListener("wheel",function(e){ e.preventDefault(); setGain(gain+(e.deltaY<0?2:-2)); },{passive:false});
/* ---- bank / level ---- */
var bankBtns=document.querySelectorAll("[data-bank]");
bankBtns.forEach(function(b){ b.onclick=function(){ bank=+this.getAttribute("data-bank");
  bankBtns.forEach(function(x){x.classList.remove("on");}); this.classList.add("on"); buildPads(); }; });
$("fulllevel").onclick=function(){ fullLevel=!fullLevel; if(fullLevel)sixteen=false; syncLevel(); };
$("sixteen").onclick=function(){ sixteen=!sixteen; if(sixteen)fullLevel=false; syncLevel(); };
$("vel").oninput=function(){ baseVel=+this.value; $("velval").textContent=baseVel; syncLevel(); };
function syncLevel(){
  $("fulllevel").className="btn sm"+(fullLevel?" on":"");
  $("sixteen").className="btn sm"+(sixteen?" on":"");
  $("vel").disabled=fullLevel||sixteen;
  $("padmode").textContent=fullLevel?"FULL 127":(sixteen?"16 LEVELS":"VEL "+baseVel);
}
/* ---- MIDI-control keys (preset-dependent, gated) ---- */
$("miditoggle").onclick=function(){ midiOn=!midiOn; this.textContent="MIDI 控制: "+(midiOn?"开":"关");
  this.className="btn sm"+(midiOn?" on":""); $("chassis").classList.toggle("midi-off",!midiOn); };
document.querySelectorAll("[data-midi]").forEach(function(b){
  b.onclick=function(){ if(!midiOn){ flashMidiHint(); return; }
    var note=+this.getAttribute("data-midi");
    post("midi",{st:144,d1:note,d2:100});
    var self=this; self.classList.add("on"); setTimeout(function(){self.classList.remove("on");},120);
    $("lcd-note").textContent="MIDI NOTE "+note+" (ctl)";
    setTimeout(function(){ post("midi",{st:128,d1:note,d2:0}); },140);
  };
});
function flashMidiHint(){ var t=$("miditoggle"); t.classList.add("warn"); setTimeout(function(){t.classList.remove("warn");},500);
  $("lcd-note").textContent="开启 MIDI 控制后可发送"; }
document.querySelectorAll(".numkey").forEach(function(b){ b.onclick=function(){
  $("lcd-note").textContent="数字键 "+this.textContent+" · 本机无此功能"; }; });
/* ---- init ---- */
$("chassis").classList.add("midi-off");
buildPads(); syncLevel(); syncGain(); reflectRun(); poll(); startPoll();
})();
</script>
</body></html>
HTMLEOF
)
        reply '200' 'text/html; charset=utf-8' "$body"
        ;;
    *)
        reply '404' 'text/plain' 'not found'
        ;;
esac
exit 0