/* padwolf-e1.js - bridge padwolf's native-shell engine to the E1 drumd.
 *
 * padwolf's engine bootstrap (initWorkletBackend) returns immediately when
 * window.sendMessageToBackend is a function, exactly as it would inside the
 * Android/native shell.  On LAN http:// there is no secure context, so the
 * AudioWorklet path cannot start anyway; this bridge is the only working mode.
 *
 * Contract v2 (P0):
 *   - passive by default: nothing is activated until the user clicks the
 *     badge (or chose "on" earlier in this browser session);
 *   - article pages (anything except /) are read-only: no activate, no hits;
 *   - the badge separates offline / engine-down / ready / active / error;
 *   - bank B-H and the kit browser are disabled instead of silently faked;
 *   - a sample load is acked only after the E1 accepted it;
 *   - short landscape viewports get a compact 8x2 pad grid on one screen.
 *
 * Every mutating request sends X-Padwolf: 1; the CGI refuses cross-site
 * requests without it (a custom header cannot be sent by a form or by
 * fetch(..., {mode:'no-cors'})).
 */
(function () {
  'use strict';
  if (window.__padwolfE1) return;
  window.__padwolfE1 = true;

  var READONLY = location.pathname !== '/' && location.pathname !== '/index.html';
  var hits = 0, errors = 0, unsupported = 0;
  var uiState = 'init', lastErr = '', active = false;
  var drumRunning = null, kitName = '', restartRequired = false;
  var noting = {};

  function store(k, v) {
    try {
      if (v === null) sessionStorage.removeItem(k); else sessionStorage.setItem(k, v);
    } catch (e) { /* private mode */ }
  }
  function stored(k) {
    try { return sessionStorage.getItem(k); } catch (e) { return null; }
  }
  var autoOn = stored('padwolf:e1') === 'on';

  function api(path, params) {
    var qs = new URLSearchParams();
    for (var k in params) if (params[k] !== undefined && params[k] !== null) qs.set(k, String(params[k]));
    var s = qs.toString();
    var url = s ? path + (path.indexOf('?') >= 0 ? '&' : '?') + s : path;
    return fetch(url, {
      method: 'POST',
      cache: 'no-store',
      keepalive: true,
      headers: { 'X-Padwolf': '1' }
    }).then(function (r) {
      return r.json().catch(function () { return {}; }).then(function (j) {
        j = j || {};
        if (!r.ok) { j.http = r.status; j.ok = false; }
        return j;
      });
    }).catch(function (e) {
      lastErr = String(e && e.message || e);
      return null;
    });
  }

  // padwolf pad volume is dB relative to full scale.  Its default pad gain is
  // about -14 dB; treat that as unity so a normal pad tap lands at full
  // velocity and the E1's 50% master stays audible.
  function velocity(db) {
    if (typeof db !== 'number' || !isFinite(db)) db = -14;
    var v = Math.round(127 * Math.pow(10, (db + 14) / 20));
    if (v < 1) v = 1;
    if (v > 127) v = 127;
    return v;
  }

  function note(msg) { /* once per browser session, quiet */
    if (noting[msg]) return;
    noting[msg] = true;
    toast(msg);
  }

  function hit(msg) {
    if (READONLY) return;
    var idx = msg.padIndex;
    if (!(idx >= 0 && idx < 16)) {
      unsupported++;
      note('本版只映射 A 组 16 pad；B–H 组未支持');
      badge();
      return;
    }
    hits++;
    api('/e1/hit', { pad: idx, vel: velocity(msg.volumeDb) }).then(function (r) {
      if (!r) { errors++; lastErr = lastErr || 'network'; uiState = 'offline'; }
      else if (!r.ok) {
        errors++;
        lastErr = r.error || ('http ' + (r.http || '?'));
        if (r.error === 'drum_not_running') uiState = 'engine';
        else uiState = 'error';
      }
      if (hits === 1 || hits % 8 === 0 || errors < 4) badge();
    });
  }

  // In the native shell the engine only stores samples after the shell acks
  // each load.  Ack only what the E1 actually accepts, otherwise the kit
  // stays in its loading state instead of pretending to succeed.
  function ackLoad(msg) {
    setTimeout(function () {
      if (typeof window.MessageReceived !== 'function') return;
      try {
        window.MessageReceived({
          message: 'beatmakerSampleLoaded',
          padIndex: msg.padIndex,
          fileName: msg.fileName || ('pw-trap1/' + msg.padIndex + '.wav'),
          sourceSampleRate: 44100
        });
      } catch (e) { /* ignore */ }
    }, 60);
  }

  function loadSample(msg) {
    if (READONLY) return;
    var idx = msg.padIndex;
    if (!(idx >= 0 && idx < 16)) return;
    api('/e1/sample', { pad: idx, file: msg.fileName || '' }).then(function (r) {
      if (r && r.ok) {
        ackLoad(msg);
      } else {
        unsupported++;
        lastErr = (r && r.error) || 'sample_not_available';
        note('该 kit 的采样未预装到 E1；只支持默认 16 个 trap 采样');
        uiState = 'error';
        badge();
      }
    });
  }

  window.sendMessageToBackend = function (msg) {
    if (!msg || typeof msg.message !== 'string') return;
    if (READONLY) return; // 808 article page is read-only
    switch (msg.message) {
      case 'beatmakerTriggerPad':
        hit(msg);
        break;
      case 'beatmakerStopPad':
      case 'beatmakerStopAll':
        // drumd is one-shot; stop is not supported.  Do not pretend.
        break;
      case 'beatmakerSetBank':
        if (msg.bank !== 0 && msg.bank !== 'A') {
          unsupported++;
          note('B–H 组未支持；本版固定 A 组 16 pad');
          badge();
        }
        break;
      case 'beatmakerLoadSample':
        loadSample(msg);
        break;
      default:
        break;
    }
  };

  function status() {
    return fetch('/e1/status', { cache: 'no-store' })
      .then(function (r) {
        if (!r.ok) throw new Error('http ' + r.status);
        return r.json();
      })
      .then(function (j) {
        drumRunning = !!j.drum_running;
        active = !!j.active;
        kitName = j.kit || '';
        restartRequired = !!j.restart_required;
        if (j.state_persistent === false) note('激活状态回退到 /tmp，设备重启后需重新启用');
        if (!drumRunning) uiState = 'engine';
        else if (active) uiState = 'active';
        else uiState = 'ready';
        lastErr = '';
        badge();
        return j;
      })
      .catch(function (e) {
        drumRunning = null;
        uiState = 'offline';
        lastErr = String(e && e.message || e);
        badge();
        return null;
      });
  }

  function activate() {
    if (READONLY) return;
    uiState = 'activating';
    badge();
    api('/e1/activate', {}).then(function (r) {
      if (r && r.ok) {
        active = true;
        uiState = 'active';
        kitName = r.kit || kitName;
        restartRequired = false;
        store('padwolf:e1', 'on');
        toast('E1 输出已启用（A 组 16 pad，输出 50%）');
        status();
      } else {
        active = false;
        uiState = (r && r.error === 'drum_not_running') ? 'engine' : 'error';
        lastErr = (r && (r.error || r.note)) || lastErr || 'activate_failed';
        toast('启用失败：' + lastErr);
        badge();
      }
    });
  }

  function restore() {
    if (READONLY) return;
    if (!window.confirm('恢复 E1 到原始鼓组？正在演奏的鼓手会受影响。')) return;
    uiState = 'restoring';
    badge();
    api('/e1/restore', {}).then(function (r) {
      if (r && r.ok) {
        active = false;
        store('padwolf:e1', null);
        restartRequired = !!r.restart_required;
        uiState = restartRequired ? 'ready' : 'ready';
        toast(restartRequired
          ? '文件已回滚；音频需重启 drumd 才完全恢复'
          : '已恢复原始鼓组');
        status();
      } else {
        uiState = 'error';
        lastErr = (r && (r.error || r.note)) || 'restore_failed';
        toast('恢复失败：' + lastErr);
        badge();
      }
    });
  }

  /* ---------- compact short-viewport layout (P0 F-2) ---------- */
  function compact() {
    var app = document.querySelector('main.tail-app');
    var pad = document.querySelector('[role=button][aria-label^="Pad A1"]') ||
              document.querySelector('[aria-label^="Pad A1"]');
    var on = !!app && !!pad && window.innerHeight <= 820;
    document.documentElement.classList.toggle('pw-compact', on);
    if (!on) return;

    var hdr = document.querySelector('header.MuiAppBar-root');
    if (hdr) hdr.style.display = 'none';

    var grid = pad;
    while (grid && String(grid.className).indexOf('MuiGrid-container') < 0) grid = grid.parentElement;
    if (!grid) return;

    // Hide everything above the grid except the KIT bar: marketing hero,
    // bank/BPM/Export row, FX panel, tabs and the select-a-pad placeholder.
    var cur = grid;
    while (cur && cur !== document.body) {
      var p = cur.parentElement;
      if (!p) break;
      for (var i = 0; i < p.children.length; i++) {
        var k = p.children[i];
        if (k === cur || k.contains(cur)) continue;
        if (!(k.compareDocumentPosition(cur) & Node.DOCUMENT_POSITION_FOLLOWING)) continue;
        var t = (k.innerText || '').replace(/\s+/g, ' ').trim();
        if (!/^KIT\b/.test(t)) k.style.display = 'none';
      }
      cur = p;
    }

    var cont = app.closest('.MuiContainer-root') || app.querySelector('.MuiContainer-root');
    if (cont) {
      cont.style.maxWidth = 'none';
      cont.style.paddingLeft = '8px';
      cont.style.paddingRight = '8px';
    }

    grid.classList.add('pw-grid');
    var pads = document.querySelectorAll('[role=button][aria-label^="Pad "]');
    for (var j = 0; j < pads.length; j++) pads[j].classList.add('pw-pad');

    var st = document.getElementById('pw-css');
    if (!st) {
      st = document.createElement('style');
      st.id = 'pw-css';
      document.head.appendChild(st);
    }
    st.textContent =
      '.pw-compact .pw-grid{display:grid!important;grid-template-columns:repeat(8,1fr)!important;' +
      'gap:6px!important;margin:0!important;padding:0!important;align-content:start!important;' +
      'height:auto!important;flex:0 0 auto!important}' +
      '.pw-compact .pw-grid>*{width:auto!important;max-width:none!important;padding:0!important;' +
      'margin:0!important;height:auto!important;min-height:0!important}' +
      '.pw-compact .pw-pad{height:var(--pw-h,96px)!important;min-height:0!important;width:100%!important}' +
      '.pw-compact #e1-badge{font-size:11px!important;padding:2px 6px!important;bottom:2px!important;right:6px!important}';

    var gw = grid.getBoundingClientRect().width || window.innerWidth;
    var top = Math.max(0, Math.round(grid.getBoundingClientRect().top));
    var avail = window.innerHeight - top - 8;
    var h = Math.max(40, Math.min(
      Math.floor((avail - 6) / 2),
      Math.floor((gw - 7 * 6) / 8 * 1.25),
      220
    ));
    document.documentElement.style.setProperty('--pw-h', h + 'px');
  }

  /* ---------- badge / toast ---------- */
  function toast(msg) {
    var el = document.getElementById('e1-toast');
    if (!el) {
      el = document.createElement('div');
      el.id = 'e1-toast';
      el.style.cssText = 'position:fixed;left:50%;top:12px;transform:translateX(-50%);z-index:2147483647;' +
        'font:13px/1.5 system-ui,sans-serif;color:#fff;background:rgba(160,40,40,.94);' +
        'border-radius:8px;padding:8px 12px;max-width:80vw;box-shadow:0 2px 12px rgba(0,0,0,.45);' +
        'pointer-events:none;opacity:0;transition:opacity .2s';
      (document.body || document.documentElement).appendChild(el);
    }
    el.textContent = msg;
    el.style.opacity = '1';
    clearTimeout(el._t);
    el._t = setTimeout(function () { el.style.opacity = '0'; }, 3200);
  }

  function label() {
    if (READONLY) return 'E1 只读 · 文章页';
    switch (uiState) {
      case 'init': return 'E1 · 检查中…';
      case 'offline': return 'E1 未连接 · 点击重试';
      case 'engine': return 'E1 已连接 · 引擎未启动' + (lastErr ? ' · ' + lastErr : '');
      case 'ready': return 'E1 已连接 · 输出未启用 · 点击启用';
      case 'activating': return 'E1 · 启用中…';
      case 'restoring': return 'E1 · 恢复中…';
      case 'active': return 'E1 输出 · A组' + (restartRequired ? ' · 待重启' : '') + ' · hits ' + hits + (errors ? ' · err ' + errors : '');
      case 'error': return 'E1 故障 · ' + (lastErr || '错误') + ' · 点击重试';
      default: return 'E1 · ' + uiState;
    }
  }

  function badge() {
    var el = document.getElementById('e1-badge');
    if (!el) {
      el = document.createElement('div');
      el.id = 'e1-badge';
      el.style.cssText = 'position:fixed;right:10px;bottom:10px;z-index:2147483647;' +
        'font:12px/1.5 ui-monospace,monospace;color:#e8e8e8;background:rgba(20,20,20,.86);' +
        'border:1px solid #555;border-radius:8px;padding:6px 9px;max-width:280px;' +
        'box-shadow:0 2px 10px rgba(0,0,0,.4);cursor:pointer;user-select:none';
      el.title = '单击：启用或重试；长按：恢复原始鼓组';
      var timer = null, longpress = false;
      function down(ev) {
        if (ev) ev.stopPropagation();
        longpress = false;
        clearTimeout(timer);
        timer = setTimeout(function () {
          longpress = true;
          if (!READONLY && active) restore();
        }, 900);
      }
      function up(ev) {
        if (ev) ev.stopPropagation();
        clearTimeout(timer);
        if (longpress) return;
        if (READONLY) { status(); return; }
        if (active) { toast('长按徽标可恢复原始鼓组'); return; }
        if (uiState === 'offline' || uiState === 'error') {
          status().then(function (j) { if (j && uiState === 'ready') activate(); });
        } else if (uiState === 'ready') {
          activate();
        } else if (uiState === 'engine') {
          toast('鼓引擎 drumd 未运行；请先启动 drumd');
          status();
        }
      }
      el.addEventListener('pointerdown', down);
      el.addEventListener('pointerup', up);
      el.addEventListener('pointercancel', function () { clearTimeout(timer); });
      (document.body || document.documentElement).appendChild(el);
    }
    el.textContent = label();
    el.style.borderColor = (uiState === 'error' || uiState === 'offline') ? '#a33' :
      (uiState === 'active' ? '#3a7' : '#555');
  }

  /* Hide the parts this build cannot honour, so the UI cannot promise them. */
  function hideUnsupported() {
    var st = document.getElementById('pw-hide');
    if (st) return;
    st = document.createElement('style');
    st.id = 'pw-hide';
    var sel = [];
    ['B', 'C', 'D', 'E', 'F', 'G', 'H'].forEach(function (b) {
      sel.push('[aria-label="Bank ' + b + '"]');
    });
    sel.push('[aria-label="Previous kit"]');
    sel.push('[aria-label="Next kit"]');
    st.textContent = sel.join(',') + '{display:none!important}';
    document.head.appendChild(st);
  }

  function boot() {
    hideUnsupported();
    compact();
    badge();
    status().then(function (j) {
      if (!j || READONLY) return;
      if (!active && autoOn) activate();
      else if (j.restart_required) toast('上次恢复后尚未重启 drumd：pad 音频仍是旧采样');
      else if (!active) toast('点击右下角徽标启用 E1 输出（仅 A 组 16 pad）');
    });
    var t = 0;
    window.addEventListener('resize', function () {
      clearTimeout(t);
      t = setTimeout(compact, 120);
    });
    setInterval(function () { compact(); badge(); }, 2000);
    setInterval(function () {
      if (!document.hidden && !READONLY) status();
    }, 10000);
    document.addEventListener('visibilitychange', function () {
      if (!document.hidden) { compact(); status(); }
    });
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', boot);
  } else {
    boot();
  }
})();
