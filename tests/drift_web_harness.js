#!/usr/bin/env node
/* Behavioural checks for drift/web/index.html without a browser: the page
 * script runs against tiny DOM/fetch stubs and we assert on what it sends.
 * Run through tests/test_driftd.py (skipped when node is missing). */
'use strict';
const fs = require('fs');
const path = require('path');
const ROOT = path.resolve(__dirname, '..');
const html = fs.readFileSync(path.join(ROOT, 'drift/web/index.html'), 'utf8');
const script = html.match(/<script>([\s\S]*)<\/script>/)[1];

class El {
  constructor(tag) {
    this.tag = tag; this.children = []; this.dataset = {}; this.style = {};
    this.textContent = ''; this.value = ''; this.className = ''; this.title = '';
    this.classList = { toggle() {}, add() {}, remove() {} };
  }
  appendChild(c) { this.children.push(c); return c; }
  querySelectorAll() { return []; }
  querySelector(sel) {                       // only what render() asks for
    if (sel === '.toggle' || sel === 'input') {
      this._q = this._q || {}; this._q[sel] = this._q[sel] || new El(sel === 'input' ? 'input' : 'button');
      return this._q[sel];
    }
    return null;
  }
  setAttribute(k, v) { this[k] = v; }
}
const ids = {};
const el = i => ids[i] || (ids[i] = new El('div'));
const document = {
  getElementById: el,
  createElement: t => new El(t),
  querySelectorAll: () => [],
  documentElement: new El('html'),
};
const sent = [];                                   // every fetch (url, init)
let status = { layers: [], playing: 0, v: 1, muted: 0, output: 'speaker', eq: { low: 4, mid: 0, high: -3 } };
const uploads = {                                  // name -> [status, body]
  good: [200, { ok: true, id: 'user:good' }],
  full: [409, { ok: false, error: 'sound_limit_reached' }],
  rate: [415, { ok: false, error: 'unsupported_sample_rate' }],
};
const reply = (ok, status, body, raw) => Promise.resolve({
  ok, status, json: () => (raw ? Promise.reject(new Error('not json')) : Promise.resolve(body)),
});
const fetch = (url, init) => {
  sent.push([url, init || {}]);
  if (url === '/catalog.json') return fs.promises.readFile(path.join(ROOT, 'drift/web/catalog.json'), 'utf8')
    .then(t => reply(true, 200, JSON.parse(t)));
  if (url === '/status') return reply(true, 200, status);
  if (url.startsWith('/user_sounds.json')) return reply(true, 200, { sounds: [] });
  if (url.startsWith('/user_presets.json')) return reply(true, 200, { presets: [] });
  if (url.startsWith('/upload?name=')) {
    const name = decodeURIComponent(url.split('=')[1]);
    const r = uploads[name] || [200, { ok: true, id: 'user:' + name }];
    return reply(r[0] === 200, r[0], r[1]);
  }
  if (url === '/event') {
    const body = String(init.body || '');
    if (body.startsWith('preset_save=')) return reply(true, 200, { ok: true, evicted: 'OldMix' });
    if (body.startsWith('add=fire')) return reply(false, 503, { ok: false, error: 'audio_unavailable' });
    if (body.startsWith('add=forbid')) return reply(false, 403, null, true);   // text/plain
    return reply(true, 200, { ok: true });
  }
  return reply(false, 404, null, true);
};
const localStorage = { getItem: () => null, setItem() {} };
const timers = [];
const sandbox = { document, fetch, localStorage, setInterval: (f) => { timers.push(f); return 0; },
  setTimeout, clearTimeout, console, Promise, Math, JSON, Object, Array, Number, String };
const api = new Function(...Object.keys(sandbox),
  script + ';return {post, trimOf, userVol, render, linToDb, userVols, get cards(){return cards;}, get slots(){return slots;}};')(...Object.values(sandbox));
const { post, trimOf, userVol, render, linToDb } = api;

let fail = 0;
const check = (c, m) => { if (!c) { fail++; console.error('FAIL: ' + m); } };
const flush = () => new Promise(r => setTimeout(r, 30));

(async () => {
  await flush();                                     // catalog + lists load
  check(sent.some(s => s[0] === '/catalog.json'), 'catalog fetched');
  // ---- upload batch: one ok, one 409, one 415 -> every file is tried, failure named
  el('upfile').files = [{ name: 'good.mp3' }, { name: 'full.mp3' }, { name: 'rate.mp3' }];
  sent.length = 0;
  await el('upbtn').onclick();
  const ups = sent.filter(s => s[0].startsWith('/upload?name=')).map(s => s[0].split('=')[1]);
  check(JSON.stringify(ups) === JSON.stringify(['good', 'full', 'rate']), 'batch continues after a failed file: ' + ups);
  check(el('msg').textContent.includes('失败'), 'final toast reports failures: ' + el('msg').textContent);
  check(/12 个上限/.test(el('msg').textContent), '409 reason is readable: ' + el('msg').textContent);
  check(/44\.1/.test(el('msg').textContent), '415 reason is readable: ' + el('msg').textContent);
  check(el('upbtn').disabled === false, 'upload button re-enabled');
  // ---- post(): JSON errors resolved (never thrown) and toasted
  const r503 = await post('add=fire&vol=0.5');
  check(r503 && r503.ok === false && r503.error === 'audio_unavailable', 'post resolves {ok:false} on 503');
  check(/音频不可用/.test(el('msg').textContent), '503 reason toasted: ' + el('msg').textContent);
  const r403 = await post('add=forbid&vol=0.5');
  check(r403 && r403.ok === false && r403.error === 'http_403', 'non-JSON reply -> {ok:false,error:http_403}: ' + JSON.stringify(r403));
  // ---- preset save: eviction is told, failure is not reported as success
  el('pname').value = 'MyMix';
  el('msg').textContent = '';
  el('psave').onclick();
  await flush();
  check(/已保存 MyMix/.test(el('msg').textContent) && /OldMix/.test(el('msg').textContent),
        'evicted preset named in toast: ' + el('msg').textContent);
  // ---- volumes are user units: /status vol is effective (user * gainTrim)
  check(Math.abs(trimOf('rain') - 0.75) < 1e-9, 'gainTrim from catalog: ' + trimOf('rain'));
  check(Math.abs(userVol({ id: 'rain', vol: 0.375 }) - 0.5) < 1e-9, 'userVol divides by gainTrim');
  check(Math.abs(userVol({ id: 'user:x', vol: 0.3 }) - 0.3) < 1e-9, 'user sounds have trim 1');
  status = Object.assign({}, status, { layers: [{ id: 'rain', variant: 'openair', vol: 0.375, rms: 0 }] });
  render(status);
  const rainCard = api.cards["rain"];
  const plus = rainCard.children[0].children[2];
  check(plus.title === '音量 +', 'found the + button');
  sent.length = 0;
  plus.onclick();
  await flush();
  const v = sent.find(s => s[0] === '/event' && String(s[1].body).startsWith('vol=rain'));
  check(v && /v=0\.55$/.test(String(v[1].body)), '+ sends user units 0.5 -> 0.55: ' + (v && v[1].body));
  // ---- slider: -10 dB on rain -> user 0.316 (not effective)
  render(status);
  const slot = api.slots[0];
  const range = slot.children[1];
  check(range && range.value === String(linToDb(0.5)), 'slider shows user dB (-6): ' + (range && range.value));
  sent.length = 0;
  range.oninput(); range.value = '-10'; range.oninput();
  await new Promise(r => setTimeout(r, 400));
  const sv = sent.filter(s => String(s[1].body || '').startsWith('vol=rain')).map(s => s[1].body);
  check(sv.some(b => /v=0\.31/.test(b)), 'slider sends user units (0.316 for -10 dB): ' + sv);
  if (fail) { console.error('web ui harness: FAIL'); process.exit(1); }
  console.log('web ui harness: ok');
})().catch(e => { console.error(e); process.exit(2); });
