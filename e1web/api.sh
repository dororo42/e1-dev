#!/bin/sh
set -eu

BASE=${1:-/mnt/sdcard/e1-linux/e1web}
TOKEN=$(cat "$BASE/token" 2>/dev/null || :)
TONE_FILE=${E1_TONE_FILE:-/tmp/e1-tone.conf}
MAP_FILE=${E1_MAP_FILE:-/tmp/e1-map.conf}
STATE_FILE=${E1_STATE_FILE:-/tmp/e1-state.json}
CMD_FIFO=${E1_CMD_FIFO:-/tmp/e1-cmd.fifo}
PRESET_DIR=${E1_PRESET_DIR:-$BASE/presets}
BT_MAC=${E1_BT_MAC:-57:05:F9:DA:62:17}
cr=$(printf '\r')

default_map() {
    printf 'pad_base=52 pad_mode=0 track=0 cc_first=30\nknobcc1=30 knobcc2=31 knobcc3=32 knobcc4=33 knobcc5=34 knobcc6=35 knobcc7=36 knobcc8=37\nknob1=bpm knob2=cutoff knob3=resonance knob4=attack knob5=decay knob6=sustain knob7=fx_depth knob8=fx_speed\nbtn_cc_play=27 btn_cc_stop=28 btn_cc_mode=-1 btn_cc_track=-1 btn_cc_clear=-1\nbtn_play=-1 btn_stop=-1 btn_mode=-1 btn_track=-1 btn_clear=-1\npadtone1=-1 padtone2=-1 padtone3=-1 padtone4=-1 padtone5=-1 padtone6=-1 padtone7=-1 padtone8=-1\npadtone9=-1 padtone10=-1 padtone11=-1 padtone12=-1 padtone13=-1 padtone14=-1 padtone15=-1 padtone16=-1\n'
}

# Must match the engine defaults in patch_e1_midi.py (8-bit lead).
default_tone() {
    printf 'osc1=0 osc2=0 osc2_scale=12 attack=4 decay=30 sustain=110 release=24 cutoff=110 resonance=50 env_depth=96 lfo=0 trig_time=0 duration=96 vol=127 fx_depth=0 fx_speed=0\n'
}

safe_name() {
    case "$1" in
        ''|*[!A-Za-z0-9_-]*) return 1 ;;
        *) return 0 ;;
    esac
}

reply() {
    code=$1
    type=$2
    body=$3
    size=$(printf '%s' "$body" | wc -c)
    printf 'HTTP/1.1 %s\r\nContent-Type: %s\r\nContent-Length: %s\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n%s' \
        "$code" "$type" "$size" "$body"
}

json_escape() {
    printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

bt_get() {
    bluetoothctl info "$BT_MAC" 2>/dev/null | tr -d '\r'
}

bt_ctl() {
    action=$1
    ( printf '%s %s\nquit\n' "$action" "$BT_MAC" | bluetoothctl ) >"$BASE/bt.log" 2>&1 &
    p=$!
    ( sleep 8; kill -KILL "$p" 2>/dev/null || : ) </dev/null >/dev/null 2>&1 &
}

case "$TOKEN" in
    ''|*[!0-9a-fA-F]*) reply '503' 'text/plain' 'no_token'; exit 0 ;;
esac

has_query_token() {
    case "$1" in
        token=$TOKEN|token=$TOKEN\&*|*\&token=$TOKEN|*\&token=$TOKEN\&*) return 0 ;;
        *) return 1 ;;
    esac
}

has_csrf() {
    case "$1" in
        csrf=$TOKEN|csrf=$TOKEN\&*|*\&csrf=$TOKEN|*\&csrf=$TOKEN\&*) return 0 ;;
        *) return 1 ;;
    esac
}

# Session auth: ?token=... (legacy), e1tok cookie (set after first token-path
# visit) — so a single bookmark like http://<ip>:18080/<TOKEN> works from
# then on with no query string in any URL.
has_cookie() {
    case " $(printf '%s' "$cookie_hdr" | tr ';' ' ') " in
        *" e1tok=$TOKEN "*) return 0 ;;
        *) return 1 ;;
    esac
}

is_authed() {
    has_query_token "$1" && return 0
    has_cookie
}

cookie_hdr=

IFS= read -r -t 3 -n 1024 line || exit 0
line=${line%"$cr"}
method=${line%% *}
tail=${line#* }
path=${tail%% *}
query=
case "$path" in *\?*) query=${path#*\?}; path=${path%%\?*} ;; esac

content_length=0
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
        cookie:*)
            cookie_hdr=$(printf '%s' "$header" | cut -d: -f2-)
            ;;
    esac
    count=$((count + 1))
done

[ "$content_length" -le 1024 ] || { reply '413' 'text/plain' 'body too large'; exit 0; }
body_in=
if [ "$content_length" -gt 0 ]; then
    body_in=$(dd bs=1 count="$content_length" 2>/dev/null || :)
fi

# Token-in-path entry: /<TOKEN> or /<TOKEN>/rest...  -> set session cookie,
# 302 to the clean path.  Bookmark once; no ?token= anywhere afterwards.
if [ -n "$TOKEN" ] && { [ "$path" = "/$TOKEN" ] || [ "${path#/$TOKEN/}" != "$path" ]; }; then
    subpath=${path#/$TOKEN}
    [ -n "$subpath" ] || subpath=/
    case "$subpath" in
        //*|*'\'*|*/../*|*/..|*' '*|*'"'*|*'<'*|*'>'*)
            reply '400' 'text/plain' 'bad token path'
            exit 0
            ;;
    esac
    printf 'HTTP/1.1 302 Found\r\nSet-Cookie: e1tok=%s; Path=/; Max-Age=2592000; SameSite=Lax\r\nLocation: %s\r\nConnection: close\r\n\r\n' "$TOKEN" "$subpath"
    exit 0
fi

# legacy ?token= entry on HTML pages: promote to a cookie session and drop
# the query.  /api/* keeps working with ?token= directly (curl-friendly).
if [ -n "$TOKEN" ] && ! has_cookie && has_query_token "$query"; then
    case "$path" in
        /|/tone|/map)
            printf 'HTTP/1.1 302 Found\r\nSet-Cookie: e1tok=%s; Path=/; Max-Age=2592000; SameSite=Lax\r\nLocation: %s\r\nConnection: close\r\n\r\n' "$TOKEN" "$path"
            exit 0
            ;;
    esac
fi

case "$path" in
    /style.css)
        [ "$method" = GET ] || { reply '405' 'text/plain' 'method not allowed'; exit 0; }
        ;;
    /|/api/status)
        [ "$method" = GET ] || { reply '405' 'text/plain' 'method not allowed'; exit 0; }
        is_authed "$query" || {
            body='<!doctype html><meta charset="utf-8"><title>E1 token</title><h1>E1 Audio Node</h1><form method="get" action="/">Token: <input name="token"><input type="submit"></form>'
            reply '200' 'text/html; charset=utf-8' "$body"
            exit 0
        }
        ;;
    /api/control)
        [ "$method" = POST ] || { reply '405' 'text/plain' 'use POST'; exit 0; }
        has_csrf "$body_in" || { reply '403' 'application/json; charset=utf-8' '{"error":"bad_csrf"}'; exit 0; }
        ;;
    /tone)
        [ "$method" = GET ] || { reply '405' 'text/plain' 'method not allowed'; exit 0; }
        is_authed "$query" || {
            body='<!doctype html><meta charset="utf-8"><title>E1 token</title><h1>E1 Audio Node</h1><form method="get" action="/tone">Token: <input name="token"><input type="submit"></form>'
            reply '200' 'text/html; charset=utf-8' "$body"
            exit 0
        }
        ;;
    /api/tone|/api/map)
        if [ "$method" = GET ]; then
            is_authed "$query" || { reply '401' 'application/json; charset=utf-8' '{"error":"bad_token"}'; exit 0; }
        elif [ "$method" = POST ]; then
            has_csrf "$query" || { reply '403' 'application/json; charset=utf-8' '{"error":"bad_csrf"}'; exit 0; }
        else
            reply '405' 'text/plain' 'method not allowed'
            exit 0
        fi
        ;;
    /api/state)
        [ "$method" = GET ] || { reply '405' 'text/plain' 'method not allowed'; exit 0; }
        is_authed "$query" || { reply '401' 'application/json; charset=utf-8' '{"error":"bad_token"}'; exit 0; }
        ;;
    /api/bt)
        if [ "$method" = GET ]; then
            is_authed "$query" || { reply '401' 'application/json; charset=utf-8' '{"error":"bad_token"}'; exit 0; }
        elif [ "$method" = POST ]; then
            has_csrf "$query" || { reply '403' 'application/json; charset=utf-8' '{"error":"bad_csrf"}'; exit 0; }
        else
            reply '405' 'text/plain' 'method not allowed'; exit 0
        fi
        ;;
    /api/presets)
        if [ "$method" = GET ]; then
            is_authed "$query" || { reply '401' 'application/json; charset=utf-8' '{"error":"bad_token"}'; exit 0; }
        elif [ "$method" = POST ]; then
            has_csrf "$query" || { reply '403' 'application/json; charset=utf-8' '{"error":"bad_csrf"}'; exit 0; }
        else
            reply '405' 'text/plain' 'method not allowed'; exit 0
        fi
        ;;
    /api/cmd)
        [ "$method" = POST ] || { reply '405' 'text/plain' 'use POST'; exit 0; }
        has_csrf "$query" || { reply '403' 'application/json; charset=utf-8' '{"error":"bad_csrf"}'; exit 0; }
        ;;
    /map)
        [ "$method" = GET ] || { reply '405' 'text/plain' 'method not allowed'; exit 0; }
        is_authed "$query" || {
            body='<!doctype html><meta charset="utf-8"><title>E1 token</title><h1>E1 Audio Node</h1><form method="get" action="/map">Token: <input name="token"><input type="submit"></form>'
            reply '200' 'text/html; charset=utf-8' "$body"
            exit 0
        }
        ;;
    *)
        reply '404' 'text/plain' 'not found'
        exit 0
        ;;
esac

case "$path" in
    /style.css)
        body=$(cat <<'CSSEOF'
:root,[data-theme=dark]{
 --bg:#0a0e12;--panel:#12181f;--deep:#0d1319;--line:#2a3b4c;--line2:#1d2a36;
 --txt:#e6f0f6;--dim:#5c7484;--acc:#35e07a;--acc2:#fbbf24;--ink:#0a0e12;
 --glow:none;--scan:none}
[data-theme=light]{
 --bg:#eef1f5;--panel:#ffffff;--deep:#e6ebf1;--line:#b9c6d3;--line2:#d5dee7;
 --txt:#17222e;--dim:#75869a;--acc:#0d9150;--acc2:#b26a00;--ink:#ffffff;
 --glow:none;--scan:none}
[data-theme=cyber]{
 --bg:#090016;--panel:#170a2f;--deep:#120726;--line:#4321a8;--line2:#2a1568;
 --txt:#eadeff;--dim:#9d86c9;--acc:#00e5ff;--acc2:#ff2ec4;--ink:#090016;
 --glow:0 0 8px var(--acc);--scan:linear-gradient(rgba(255,46,196,.05) 50%,rgba(0,229,255,.05) 50%)}
html{color-scheme:dark}
[data-theme=light]{color-scheme:light}
body{font-family:ui-monospace,'Cascadia Mono',Consolas,monospace;background:var(--bg);
 background-image:var(--scan);background-size:100% 4px;color:var(--txt);margin:0;padding:14px}
main{width:min(600px,100%)}
h1{font-size:15px;letter-spacing:4px;margin:0 0 12px;font-weight:700;display:flex;align-items:center;gap:8px}
h1 b{color:var(--acc)}
h2{font-size:10px;letter-spacing:3px;color:var(--dim);margin:16px 0 6px;border-bottom:1px solid var(--line2);padding-bottom:3px}
.st{font-size:11px;letter-spacing:2px;color:var(--dim)}
.st.on{color:var(--acc)}
button{font-family:inherit;background:var(--panel);color:var(--txt);border:2px solid var(--line);
 padding:7px 13px;font-size:12px;letter-spacing:1px;cursor:pointer}
button:hover{border-color:var(--acc)}
button:active{transform:translate(1px,1px)}
.row{display:flex;gap:10px;align-items:center;flex-wrap:wrap;margin:8px 0}
.sec{font-size:10px;letter-spacing:3px;color:var(--dim);margin:16px 0 6px;border-bottom:1px solid var(--line2);padding-bottom:3px}
.theme-last{display:flex;justify-content:flex-end;margin:12px 0 0}
#thm{font-size:10px;padding:4px 8px}
.bpm b{color:var(--acc2);font-size:15px}
input[type=range]{accent-color:var(--acc);width:140px}
.grid{display:grid;grid-template-columns:34px repeat(16,1fr);gap:4px;width:100%}
.lbl{color:var(--dim);font-size:10px;align-self:center;letter-spacing:1px}
.cell{aspect-ratio:1;background:var(--deep);border:2px solid var(--line2);padding:0}
.cell.on{background:var(--acc);border-color:var(--acc);box-shadow:var(--glow)}
.cell.play{border-color:var(--acc2)}
.pads{display:grid;grid-template-columns:repeat(4,1fr);gap:6px;width:100%}
.pad{height:56px;background:var(--panel);border:2px solid var(--line);display:flex;align-items:center;
 justify-content:center;font-size:12px;color:var(--dim);user-select:none;touch-action:none;cursor:pointer}
.pad.hit{background:var(--acc2);color:var(--ink);border-color:var(--acc2);box-shadow:var(--glow)}
.fxs{display:grid;grid-template-columns:repeat(2,1fr);gap:8px 30px;width:100%}
.fx{display:flex;align-items:center;gap:8px;font-size:12px}
.fx span{width:34px;color:var(--dim);letter-spacing:1px}
.fx b{width:28px;text-align:right;color:var(--acc2);font-weight:400}
.fx input{flex:1;min-width:80px;width:auto}
pre{background:var(--deep);border:2px solid var(--line2);padding:8px;overflow:auto;max-height:130px;
 font-size:11px;line-height:1.5;color:var(--acc);margin:0}
a{color:var(--acc);text-decoration:none;border-bottom:1px dotted var(--line);font-size:12px;letter-spacing:1px}
p{font-size:12px;color:var(--dim);line-height:1.7}
textarea{width:100%;max-width:600px;background:var(--deep);color:var(--acc);border:2px solid var(--line2);
 font-family:inherit;font-size:13px;padding:8px;box-sizing:border-box}
#msg{color:var(--acc2)}
.padgrid{display:grid;grid-template-columns:repeat(4,1fr);gap:6px;width:100%}
.padcell{display:flex;gap:4px;align-items:center;background:var(--deep);border:2px solid var(--line2);padding:4px 6px}
.padcell span{color:var(--dim);font-size:11px;min-width:24px;letter-spacing:1px}
.padcell input{width:54px;background:var(--panel);color:var(--txt);border:2px solid var(--line);padding:4px;font-family:inherit}
.padcell button{padding:2px 7px;font-size:12px}
.padcell select{width:74px;background:var(--panel);color:var(--txt);border:2px solid var(--line);padding:3px;font-family:inherit;font-size:11px}
.mapgrid{display:grid;grid-template-columns:34px 74px 74px 74px 1fr;gap:6px;width:100%;align-items:center}
.mapgrid>*{font-size:11px}
.learnbox{border:2px solid var(--acc2);padding:8px;background:var(--deep)}
.learnbox.on{border-color:var(--acc)}
select{background:var(--panel);color:var(--txt);border:2px solid var(--line);padding:5px;font-family:inherit}
CSSEOF
)
        reply '200' 'text/css; charset=utf-8' "$body"
        ;;
    /)
        body=$(cat <<EOF
<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>E1 Stage</title>
<link rel=stylesheet href=/style.css>
<script>(function(){var t=localStorage.e1theme||'dark';document.documentElement.dataset.theme=t})()</script>
<h1>E1<b>▮</b>STAGE <span id="hb" class="st">…</span></h1>
<main>
<div class="row">
<button id="play">▶</button>
<button id="stop">■</button>
<span class="bpm">BPM <b id="bpmt">–</b></span>
<input id="bpmr" type="range" min="20" max="500" step="1">
<button id="mode">LIVE</button>
<button id="trk">T1</button>
</div>
<div class="sec">SEQUENCER</div>
<div class="grid" id="grid"></div>
<div class="sec">PADS · hold = sustain</div>
<div class="pads" id="pads"></div>
<div class="sec">EFFECTS</div>
<div class="fxs" id="sliders"></div>
<div class="row">
<button id="clr">CLR</button>
<button id="reton">RETONIZE</button>
<a href="/tone">TONE</a><a href="/map">PADMAP</a><a href="/api/status">JSON</a>
</div>
<div class="sec">MIDI LEARN</div>
<pre id="midi">–</pre>
<div class="sec">BLUETOOTH</div>
<div class="row">
<span id="bts" class="st">…</span>
<button id="btc">CONNECT</button>
<button id="btd">DISCONNECT</button>
</div>
<div class="sec">ENGINE</div>
<div class="row">
<form method="post" action="/api/control" style="display:inline">
<input type="hidden" name="csrf" value="$TOKEN">
<button name="action" value="start">START</button>
<button name="action" value="stop">STOP</button>
<button name="action" value="restart">RESTART</button>
</form>
</div>
<div class="theme-last"><button id="thm">DARK</button></div>
</main>
<script>
var TOK='$TOKEN',S=null,tone={},slidersBox=document.getElementById('sliders');
function cmd(c){fetch('/api/cmd?csrf='+TOK,{method:'POST',body:c})}
var g=document.getElementById('grid'),cells=[];
for(var t=0;t<4;t++){
  var lab=document.createElement('div');lab.className='lbl';lab.textContent='T'+(t+1);g.appendChild(lab);
  cells[t]=[];
  for(var i=0;i<16;i++){
    var b=document.createElement('button');b.className='cell';
    b.dataset.t=t;b.dataset.i=i;
    g.appendChild(b);cells[t].push(b);
  }
}
g.addEventListener('click',function(e){
  var b=e.target;if(!b.classList.contains('cell'))return;
  var t=b.dataset.t,i=b.dataset.i,on=!b.classList.contains('on');
  b.classList.toggle('on',on);cmd('step '+t+' '+i+' '+(on?1:0));
});
var pads=document.getElementById('pads');
for(var i=0;i<16;i++){
  var d=document.createElement('div');d.className='pad';d.textContent=52+i;
  d.dataset.n=52+i;pads.appendChild(d);
}
pads.addEventListener('pointerdown',function(e){
  var d=e.target.closest('.pad');if(!d)return;e.preventDefault();
  d.classList.add('hit');cmd('trig 0 '+d.dataset.n+' on');
});
function padUp(e){
  var d=e.target.closest('.pad');if(!d)return;
  d.classList.remove('hit');cmd('trig 0 '+d.dataset.n+' off');
}
pads.addEventListener('pointerup',padUp);
pads.addEventListener('pointercancel',padUp);
pads.addEventListener('pointerleave',function(e){
  var d=e.target.closest('.pad');if(d)d.classList.remove('hit');
});
[['CTO','cutoff'],['RES','resonance'],['ATT','attack'],['DEC','decay'],
 ['SUS','sustain'],['REL','release'],['FDP','fx_depth'],['FSP','fx_speed'],['VOL','vol']].forEach(function(p){
  var d=document.createElement('div');d.className='fx';
  d.innerHTML='<span>'+p[0]+'</span><input type="range" min="0" max="127" data-k="'+p[1]+'" title="'+p[1]+'"><b>–</b>';
  slidersBox.appendChild(d);
});
var toneTimer=null;
slidersBox.addEventListener('input',function(e){
  var k=e.target.dataset.k;if(!k)return;
  tone[k]=e.target.value;
  e.target.parentNode.querySelector('b').textContent=e.target.value;
  clearTimeout(toneTimer);toneTimer=setTimeout(pushTone,500);
});
function pushTone(){
  var base=S&&S.tone?JSON.parse(JSON.stringify(S.tone)):{};
  for(var k in tone)base[k]=tone[k];
  var s=[];for(var k in base)s.push(k+'='+base[k]);
  fetch('/api/tone?csrf='+TOK,{method:'POST',body:s.join('\n')})
  .then(function(){cmd('retonize')});
}
document.getElementById('play').onclick=function(){cmd('play 1')};
document.getElementById('stop').onclick=function(){cmd('play 0')};
document.getElementById('mode').onclick=function(){cmd('mode '+((S&&S.mode)?0:1))};
document.getElementById('trk').onclick=function(){cmd('track '+(((S?S.track:0)+1)%4))};
document.getElementById('clr').onclick=function(){cmd('clr '+(S?S.track:0))};
document.getElementById('reton').onclick=function(){cmd('retonize')};
var bpmr=document.getElementById('bpmr');
bpmr.addEventListener('change',function(){cmd('bpm '+bpmr.value)});
function render(s){
  var hb=document.getElementById('hb');
  hb.textContent=s.playing?'● PLAYING':'○ STOPPED';
  hb.className='st'+(s.playing?' on':'');
  document.getElementById('bpmt').textContent=s.bpm;
  if(s.tone){
    var inps=slidersBox.querySelectorAll('input');
    for(var q=0;q<inps.length;q++){
      var k=inps[q].dataset.k;
      if(s.tone[k]!=null&&document.activeElement!==inps[q]){
        inps[q].value=s.tone[k];
        inps[q].parentNode.querySelector('b').textContent=s.tone[k];
      }
    }
  }
  if(document.activeElement!==bpmr)bpmr.value=s.bpm;
  document.getElementById('mode').textContent=s.mode?'GRID':'LIVE';
  document.getElementById('trk').textContent='T'+(s.track+1);
  for(var t=0;t<Math.min(4,s.tracks.length);t++){
    var tr=s.tracks[t];
    for(var i=0;i<16;i++){
      cells[t][i].classList.toggle('on',(tr.cells||'')[i]==='1');
      cells[t][i].classList.toggle('play',i===tr.step);
    }
  }
  document.getElementById('midi').textContent=(s.midi||[]).join('\n')||'–';
}
function poll(){
  fetch('/api/state').then(function(r){return r.json()}).then(function(s){
    if(s.error){document.getElementById('hb').textContent='engine offline';return}
    S=s;render(s);
  }).catch(function(){document.getElementById('hb').textContent='engine offline'});
}
setInterval(poll,400);poll();
function btGet(){
  fetch('/api/bt').then(function(r){return r.json()}).then(function(b){
    var el=document.getElementById('bts');
    el.textContent=b.name+' '+b.connected+(b.rssi!=='unknown'?' '+b.rssi+'dBm':'');
    el.className='st'+(b.connected==='yes'?' on':'');
  }).catch(function(){});
}
function btAction(a){fetch('/api/bt?csrf='+TOK,{method:'POST',body:'action='+a}).then(btGet)}
document.getElementById('btc').onclick=function(){btAction('connect')};
document.getElementById('btd').onclick=function(){btAction('disconnect')};
setInterval(btGet,3000);btGet();
var th=document.getElementById('thm'),themes=['dark','light','cyber'];
th.textContent=(localStorage.e1theme||'dark').toUpperCase();
th.onclick=function(){var i=themes.indexOf(document.documentElement.dataset.theme||'dark');
 var t=themes[(i+1)%themes.length];document.documentElement.dataset.theme=t;
 localStorage.e1theme=t;th.textContent=t.toUpperCase()};
</script>
EOF
)
        reply '200' 'text/html; charset=utf-8' "$body"
        ;;
    /api/bt)
        case "$body_in" in
            *action=connect*) bt_action=connect ;;
            *action=disconnect*) bt_action=disconnect ;;
            *action=trust*) bt_action=trust ;;
            *action=untrust*) bt_action=untrust ;;
            *) bt_action= ;;
        esac
        if [ -n "$bt_action" ]; then
            case "$bt_action" in
                connect|disconnect|trust|untrust) bt_ctl "$bt_action" ;;
            esac
            reply '200' 'application/json; charset=utf-8' "$(printf '{"ok":true,"action":"%s"}' "$bt_action")"
        else
            info=$(bt_get)
            connected=$(printf '%s\n' "$info" | sed -n 's/^[[:space:]]*Connected:[[:space:]]*//p' | head -1 || :)
            paired=$(printf '%s\n' "$info" | sed -n 's/^[[:space:]]*Paired:[[:space:]]*//p' | head -1 || :)
            trusted=$(printf '%s\n' "$info" | sed -n 's/^[[:space:]]*Trusted:[[:space:]]*//p' | head -1 || :)
            name=$(printf '%s\n' "$info" | sed -n 's/^[[:space:]]*Name:[[:space:]]*//p' | head -1 || :)
            rssi=$(printf '%s\n' "$info" | sed -n 's/^[[:space:]]*RSSI:[[:space:]]*//p' | head -1 || :)
            [ -n "$connected" ] || connected=no
            [ -n "$paired" ] || paired=no
            [ -n "$trusted" ] || trusted=no
            [ -n "$name" ] || name=unknown
            [ -n "$rssi" ] || rssi=unknown
            reply '200' 'application/json; charset=utf-8' \
                "$(printf '{"mac":"%s","connected":"%s","paired":"%s","trusted":"%s","name":"%s","rssi":"%s"}' \
                    "$BT_MAC" "$(json_escape "$connected")" "$(json_escape "$paired")" \
                    "$(json_escape "$trusted")" "$(json_escape "$name")" "$(json_escape "$rssi")")"
        fi
        ;;
    /api/presets)
        if [ "$method" = GET ]; then
            slot=$(printf '%s' "$query" | tr '&' '\n' | sed -n 's/^slot=//p' | head -1 || :)
            if [ -n "$slot" ]; then
                case "$slot" in
                    [0-7])
                        f="$BASE/presets/preset$slot.conf"
                        if [ -f "$f" ]; then
                            reply '200' 'text/plain; charset=utf-8' "$(cat "$f")"
                        else
                            reply '404' 'text/plain' 'no preset'
                        fi
                        ;;
                    *) reply '400' 'text/plain' 'bad slot' ;;
                esac
            else
                body='['
                first=1
                for f in "$PRESET_DIR"/*.conf; do
                    [ -f "$f" ] || continue
                    base=${f##*/}
                    case "$base" in preset[0-7].conf) ;; *) continue ;; esac
                    slot=${base#preset}
                    slot=${slot%.conf}
                    pname=$(sed -n 's/^#[[:space:]]*name=//p' "$f" | head -1 || :)
                    [ -n "$pname" ] || pname=$base
                    [ "$first" -eq 1 ] || body="$body,"
                    body="$body$(printf '{"slot":%s,"name":"%s"}' "$slot" "$(json_escape "$pname")")"
                    first=0
                done
                body="$body]"
                reply '200' 'application/json; charset=utf-8' "$body"
            fi
        else
            slot=$(printf '%s' "$query" | tr '&' '\n' | sed -n 's/^slot=//p' | head -1 || :)
            pname=$(printf '%s' "$query" | tr '&' '\n' | sed -n 's/^name=//p' | head -1 || :)
            case "$slot" in [0-7]) ;; *) reply '400' 'application/json' '{"error":"bad_slot"}'; exit 0 ;; esac
            safe_name "$pname" || { reply '400' 'application/json' '{"error":"bad_name"}'; exit 0; }
            src="$PRESET_DIR/$pname.conf"
            [ -f "$src" ] || { reply '404' 'application/json' '{"error":"no_preset"}'; exit 0; }
            mkdir -p "$BASE/presets"
            tmp="$BASE/presets/preset$slot.conf.$$"
            cp "$src" "$tmp"
            mv "$tmp" "$BASE/presets/preset$slot.conf"
            cp "$BASE/presets/preset$slot.conf" "/tmp/e1-preset$slot.conf"
            reply '200' 'application/json; charset=utf-8' \
                "$(printf '{"ok":true,"slot":%s,"name":"%s"}' "$slot" "$(json_escape "$pname")")"
        fi
        ;;
    /api/state)
        if [ -f "$STATE_FILE" ]; then
            reply '200' 'application/json; charset=utf-8' "$(cat "$STATE_FILE")"
        else
            reply '200' 'application/json; charset=utf-8' '{"error":"no_state"}'
        fi
        ;;
    /api/cmd)
        cmd_line=$(printf '%s' "$body_in" | tr -d '\r' | head -c 200)
        # busybox dd lacks nonblock; use an isolated background writer so a
        # stopped engine cannot hold the inetd socket or leave unbounded orphans.
        ( printf '%s\n' "$cmd_line" > "$CMD_FIFO" ) </dev/null >/dev/null 2>&1 &
        cmd_writer=$!
        ( sleep 2; kill -KILL "$cmd_writer" 2>/dev/null || : ) </dev/null >/dev/null 2>&1 &
        reply '200' 'application/json; charset=utf-8' '{"ok":true}'
        ;;
    /api/status)
        TMP="$BASE/status.tmp.$$"
        sh "$BASE/status.sh" > "$TMP"
        body=$(awk '
            BEGIN { printf "{" }
            {
                eq = index($0, "=")
                k = substr($0, 1, eq - 1)
                v = substr($0, eq + 1)
                gsub(/[\\"]/, "", v)
                if (NR > 1) printf ","
                printf "\"%s\":\"%s\"", k, v
            }
            END { printf "}" }
        ' "$TMP")
        rm -f "$TMP"
        reply '200' 'application/json; charset=utf-8' "$body"
        ;;
    /api/control)
        case "$body_in" in
            *action=start*) action=start ;;
            *action=stop*) action=stop ;;
            *action=restart*) action=restart ;;
            *) action= ;;
        esac
        case "$action" in
            start|stop|restart)
                result=$(sh "$BASE/control.sh" "$action" 2>&1 | tr '\n' ' ')
                body=$(printf '{"action":"%s","result":"%s"}' "$action" "$(json_escape "$result")")
                reply '200' 'application/json; charset=utf-8' "$body"
                ;;
            *)
                reply '400' 'application/json; charset=utf-8' '{"error":"bad_action"}'
                ;;
        esac
        ;;
    /tone)
        if [ -f "$TONE_FILE" ]; then
            tone=$(cat "$TONE_FILE")
        else
            tone=$(default_tone)
        fi
        tone=$(printf '%s' "$tone" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/')
        body=$(cat <<EOF
<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>E1 TONE</title>
<link rel=stylesheet href=/style.css>
<script>(function(){var t=localStorage.e1theme||'dark';document.documentElement.dataset.theme=t})()</script>
<h1>E1<b>▮</b>TONE</h1>
<main>
<div class="row">
<select id="pl"><option value="">LOAD E1 PRESET…</option></select>
<button id="lb">LOAD</button>
</div>
<form id="f">
<textarea id="t" rows="8" cols="60">$tone</textarea>
<p><button type="submit">APPLY</button> <span id="msg"></span></p>
</form>
<p>keys (0-127): osc1 osc2 osc2_scale attack decay sustain release cutoff resonance env_depth lfo trig_time duration vol fx_depth fx_speed<br>
osc: 0=square 1=triangle 2=saw &middot; trig_time=0 sustains while the pad key is held</p>
<p><a href="/">◂ STAGE</a></p>
<div class="theme-last"><button id="thm">DARK</button></div>
</main>
<script>
fetch('/api/presets').then(function(r){return r.json()}).then(function(a){
  var s=document.getElementById('pl');
  a.forEach(function(p){var o=document.createElement('option');o.value=p.slot;o.textContent=p.name;s.appendChild(o)});
});
document.getElementById('lb').onclick=function(){
  var slot=document.getElementById('pl').value;if(slot==='')return;
  fetch('/api/presets?slot='+slot).then(function(r){return r.text()}).then(function(t){
    document.getElementById('t').value=t;document.getElementById('msg').textContent='loaded slot '+slot;
  });
};
var th=document.getElementById('thm'),themes=['dark','light','cyber'];
th.textContent=(localStorage.e1theme||'dark').toUpperCase();
th.onclick=function(){var i=themes.indexOf(document.documentElement.dataset.theme||'dark');
 var t=themes[(i+1)%themes.length];document.documentElement.dataset.theme=t;
 localStorage.e1theme=t;th.textContent=t.toUpperCase()};
document.getElementById('f').onsubmit=function(e){
  e.preventDefault();
  fetch('/api/tone?csrf=$TOKEN',{method:'POST',headers:{'Content-Type':'text/plain'},
    body:document.getElementById('t').value})
  .then(function(r){return r.json()})
  .then(function(j){document.getElementById('msg').textContent=j.ok?'saved':'error: '+(j.error||'?')})
  .catch(function(){document.getElementById('msg').textContent='fetch failed'});
};
</script>
EOF
)
        reply '200' 'text/html; charset=utf-8' "$body"
        ;;
    /api/tone)
        if [ "$method" = GET ]; then
            if [ -f "$TONE_FILE" ]; then
                reply '200' 'text/plain; charset=utf-8' "$(cat "$TONE_FILE")"
            else
                reply '200' 'text/plain; charset=utf-8' "$(default_tone)"
            fi
        else
            tmp="$TONE_FILE.$$"
            printf '%s\n' "$body_in" > "$tmp"
            mv "$tmp" "$TONE_FILE"
            cp "$TONE_FILE" "$BASE/tone.conf" 2>/dev/null || :
            reply '200' 'application/json; charset=utf-8' '{"ok":true}'
        fi
        ;;
    /map)
        if [ -f "$MAP_FILE" ]; then
            map=$(cat "$MAP_FILE")
        else
            map=$(default_map)
        fi
        map=$(printf '%s' "$map" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/')
        body=$(cat <<EOF
<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>E1 PADMAP</title>
<link rel=stylesheet href=/style.css>
<script>(function(){var t=localStorage.e1theme||'dark';document.documentElement.dataset.theme=t})()</script>
<h1>E1<b>▮</b>PADMAP <span style="font-size:10px;color:var(--dim)">/tmp/e1-map.conf</span></h1>
<main>
<h2>MIDI LEARN</h2>
<div id="learn" class="learnbox">IDLE</div>
<div class="row">
<button id="lend">END LEARN</button><button id="lall">CLEAR MAP</button>
</div>
<h2>Pad notes / tone</h2>
<div id="pads" class="padgrid"></div>
<h2>Knob → parameter map</h2>
<div id="knobs" class="mapgrid"></div>
<h2>Function buttons</h2>
<div id="btns" class="mapgrid"></div>
<h2>Full config</h2>
<form id="f">
<textarea id="t" rows="12">$map</textarea>
<p><button type="submit">Apply</button> <span id="msg"></span></p>
</form>
<pre id="midi">loading…</pre>
<p><a href="/">◂ STAGE</a></p>
<div class="theme-last"><button id="thm">DARK</button></div>
</main>
<script>
var TOK='$TOKEN',S=null,learn=null,learnSeq=0,presets=[];
var th=document.getElementById('thm'),themes=['dark','light','cyber'];
th.textContent=(localStorage.e1theme||'dark').toUpperCase();
th.onclick=function(){var i=themes.indexOf(document.documentElement.dataset.theme||'dark');
 var t=themes[(i+1)%themes.length];document.documentElement.dataset.theme=t;
 localStorage.e1theme=t;th.textContent=t.toUpperCase()};
var ta=document.getElementById('t'),msg=document.getElementById('msg'),learnBox=document.getElementById('learn');
function parse(){var o={};ta.value.split(/\s+/).forEach(function(kv){
  if(kv.charAt(0)==='#')return;var i=kv.indexOf('=');if(i>0)o[kv.slice(0,i)]=kv.slice(i+1)});return o}
function serialize(o){
  var l1=[],l2=[],l3=[],l4=[],l5=[];
  ['pad_base','pad_mode','track','cc_first'].forEach(function(k){if(o[k]!=null)l1.push(k+'='+o[k])});
  for(var i=1;i<=8;i++)if(o['knobcc'+i]!=null)l2.push('knobcc'+i+'='+o['knobcc'+i]);
  for(i=1;i<=8;i++)if(o['knob'+i]!=null)l2.push('knob'+i+'='+o['knob'+i]);
  ['btn_cc_play','btn_cc_stop','btn_cc_mode','btn_cc_track','btn_cc_clear','btn_play','btn_stop','btn_mode','btn_track','btn_clear'].forEach(function(k){if(o[k]!=null)l3.push(k+'='+o[k])});
  for(i=1;i<=16;i++)if(o['pad'+i]!=null)l4.push('pad'+i+'='+o['pad'+i]);
  for(i=1;i<=16;i++)if(o['padtone'+i]!=null)l5.push('padtone'+i+'='+o['padtone'+i]);
  return [l1.join(' '),l2.join(' '),l3.join(' '),l4.join(' '),l5.join(' ')].filter(function(x){return x}).join('\n');
}
function setKey(k,v){var o=parse();o[k]=String(v);ta.value=serialize(o);saveMap()}
function saveMap(){return fetch('/api/map?csrf='+TOK,{method:'POST',headers:{'Content-Type':'text/plain'},body:ta.value})
  .then(function(r){return r.json()}).then(function(j){msg.textContent=j.ok?'saved':'error'})}
function startLearn(target){learn=target;learnSeq=S&&S.midi_seq?S.midi_seq:0;
  learnBox.className='learnbox on';learnBox.textContent='LEARN '+target+' — press the pad / button / knob now'}
function endLearn(){learn=null;learnBox.className='learnbox';learnBox.textContent='IDLE'}
function capture(ev){
  if(!learn||!ev)return;
  var seq=ev.match(/^(\d+):/),raw=ev.replace(/^\d+:/,'');
  if(seq&&learnSeq&&+seq[1]<=learnSeq)return;
  var m=raw.match(/^note (\d+) /),c=raw.match(/^cc (\d+) /),k,v=null;
  if(learn.indexOf('pad')===0&&m){k=learn;v=m[1]}
  else if(learn.indexOf('btn_cc_')===0&&c){k=learn;v=c[1]}
  else if(learn.indexOf('knobcc')===0&&c){k=learn;v=c[1]}
  else if(learn.indexOf('btn_')===0&&m){k=learn;v=m[1]}
  if(k&&v!==null){setKey(k,v);msg.textContent='captured '+raw;endLearn()}
}
function toneOptions(sel,cur){
  var o=document.createElement('option');o.value='-1';o.textContent='GLOBAL';sel.appendChild(o);
  presets.forEach(function(p){var q=document.createElement('option');q.value=p.slot;q.textContent=p.name;
    if(String(cur)===String(p.slot))q.selected=true;sel.appendChild(q)});
  sel.value=String(cur==null?-1:cur);
}
function renderPads(){
  var o=parse(),base=o.pad_base!=null?+o.pad_base:52,box=document.getElementById('pads');box.innerHTML='';
  for(var i=1;i<=16;i++){
    var w=document.createElement('div');w.className='padcell';
    var lab=document.createElement('span');lab.textContent='P'+i;
    var inp=document.createElement('input');inp.type='number';inp.min=0;inp.max=127;
    inp.value=o['pad'+i]!=null?o['pad'+i]:base+i-1;
    inp.onchange=function(){setKey('pad'+this.parentElement.dataset.i,this.value)};
    var sel=document.createElement('select');toneOptions(sel,o['padtone'+i]);
    sel.onchange=function(){setKey('padtone'+this.parentElement.dataset.i,this.value)};
    var b=document.createElement('button');b.textContent='LEARN';b.onclick=function(){startLearn('pad'+this.parentElement.dataset.i)};
    w.dataset.i=i;w.appendChild(lab);w.appendChild(inp);w.appendChild(sel);w.appendChild(b);box.appendChild(w);
  }
}
var params=['bpm','vol','cutoff','resonance','attack','decay','sustain','release','lfo','env_depth','osc1','osc2','osc2_scale','fx_depth','fx_speed'];
function renderKnobs(){
  var o=parse(),box=document.getElementById('knobs');box.innerHTML='';
  for(var i=1;i<=8;i++){
    var l=document.createElement('span');l.textContent='K'+i;box.appendChild(l);
    var cc=document.createElement('input');cc.type='number';cc.min=0;cc.max=127;cc.value=o['knobcc'+i]!=null?o['knobcc'+i]:29+i;
    cc.onchange=function(){setKey('knobcc'+this.dataset.i,this.value)};cc.dataset.i=i;box.appendChild(cc);
    var sel=document.createElement('select');params.forEach(function(p){var q=document.createElement('option');q.value=p;q.textContent=p;sel.appendChild(q)});
    sel.value=o['knob'+i]||'bpm';sel.dataset.i=i;sel.onchange=function(){setKey('knob'+this.dataset.i,this.value)};box.appendChild(sel);
    var fx=document.createElement('button');fx.textContent='FXD';fx.onclick=function(){setKey('knob'+this.dataset.i,'fx_depth')};fx.dataset.i=i;box.appendChild(fx);
    var sp=document.createElement('button');sp.textContent='FXS';sp.onclick=function(){setKey('knob'+this.dataset.i,'fx_speed')};sp.dataset.i=i;box.appendChild(sp);
    var b=document.createElement('button');b.textContent='LEARN';b.onclick=function(){startLearn('knobcc'+this.dataset.i)};b.dataset.i=i;box.appendChild(b);
  }
}
function renderBtns(){
  var o=parse(),box=document.getElementById('btns');box.innerHTML='';
  ['play','stop','mode','track','clear'].forEach(function(n){
    var l=document.createElement('span');l.textContent=n.toUpperCase();box.appendChild(l);
    var cc=document.createElement('input');cc.type='number';cc.min=-1;cc.max=127;cc.value=o['btn_cc_'+n]!=null?o['btn_cc_'+n]:-1;
    cc.onchange=function(){setKey('btn_cc_'+this.dataset.n,this.value)};cc.dataset.n=n;box.appendChild(cc);
    var note=document.createElement('input');note.type='number';note.min=-1;note.max=127;note.value=o['btn_'+n]!=null?o['btn_'+n]:-1;
    note.onchange=function(){setKey('btn_'+this.dataset.n,this.value)};note.dataset.n=n;box.appendChild(note);
    var b=document.createElement('button');b.textContent='LEARN';b.onclick=function(){startLearn('btn_cc_'+this.dataset.n)};b.dataset.n=n;box.appendChild(b);
  });
}
function renderAll(){renderPads();renderKnobs();renderBtns()}
document.getElementById('lend').onclick=endLearn;
document.getElementById('lall').onclick=function(){ta.value='';saveMap().then(renderAll)};
ta.addEventListener('input',renderAll);
document.getElementById('f').onsubmit=function(e){e.preventDefault();saveMap().then(renderAll)};
function poll(){
  fetch('/api/state').then(function(r){return r.json()}).then(function(s){
    S=s;document.getElementById('midi').textContent=(s.midi||['no events yet']).join('\n');
    if(learn&&s.midi_seq!=null&&s.midi_seq>learnSeq&&s.midi&&s.midi.length){
      for(var q=s.midi.length-1;q>=0;q--){capture(s.midi[q]);if(!learn)break}
    }
  }).catch(function(){});
}
setInterval(poll,400);poll();
fetch('/api/presets').then(function(r){return r.json()}).then(function(a){presets=a;renderAll()}).catch(renderAll);
renderAll();
</script>
EOF
)
        reply '200' 'text/html; charset=utf-8' "$body"
        ;;
    /api/map)
        if [ "$method" = GET ]; then
            if [ -f "$MAP_FILE" ]; then
                reply '200' 'text/plain; charset=utf-8' "$(cat "$MAP_FILE")"
            else
                reply '200' 'text/plain; charset=utf-8' "$(default_map)"
            fi
        else
            tmp="$MAP_FILE.$$"
            printf '%s\n' "$body_in" > "$tmp"
            mv "$tmp" "$MAP_FILE"
            cp "$MAP_FILE" "$BASE/map.conf" 2>/dev/null || :
            reply '200' 'application/json; charset=utf-8' '{"ok":true}'
        fi
        ;;
esac
