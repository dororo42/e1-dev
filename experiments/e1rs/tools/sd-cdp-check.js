// Drive the deployed ShuffleDrummer page through CDP: console/exception
// capture, phone-size screenshot, and an end-to-end MIDI check through the
// e1-midi-shim (WS -> /api FIFO reader -> synthetic MIDI port).
//
//   adb forward tcp:18091 tcp:18090
//   chrome --headless=new --no-proxy-server --remote-debugging-port=9222 about:blank &
//   node tools/sd-cdp-check.js
//
// Node 22+ (global fetch/WebSocket).  Prints one JSON summary on stdout.
const { execFileSync } = require('child_process');
const fs = require('fs');

const ADB = 'adb';
const SERIAL = process.env.SERIAL || '9bf85236432e9459';
const TARGET = process.env.TARGET || 'http://127.0.0.1:18091/';
const SHOT = process.env.SHOT || '/tmp/sd-cdp-phone.png';
const WAIT_MS = Number(process.env.WAIT_MS || 12000);

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function main() {
  const list = await (await fetch('http://127.0.0.1:9222/json/list')).json();
  const page = list.find((t) => t.type === 'page');
  if (!page) throw new Error('no CDP page target');

  const ws = new WebSocket(page.webSocketDebuggerUrl);
  let id = 0;
  const pending = new Map();
  const events = [];
  ws.addEventListener('message', (ev) => {
    const m = JSON.parse(ev.data);
    if (m.id && pending.has(m.id)) {
      pending.get(m.id)(m);
      pending.delete(m.id);
    } else if (m.method) {
      events.push(m);
    }
  });
  await new Promise((res, rej) => {
    ws.addEventListener('open', res);
    ws.addEventListener('error', rej);
  });
  const send = (method, params = {}) =>
    new Promise((res) => {
      const i = ++id;
      pending.set(i, res);
      ws.send(JSON.stringify({ id: i, method, params }));
    });

  await send('Page.enable');
  await send('Runtime.enable');
  await send('Log.enable');
  await send('Network.enable');
  await send('Emulation.setDeviceMetricsOverride', {
    width: 360,
    height: 720,
    deviceScaleFactor: 1,
    mobile: true,
  });
  await send('Emulation.setTouchEmulationEnabled', { enabled: true });
  await send('Page.navigate', { url: TARGET });
  await sleep(WAIT_MS);

  const evalp = async (expression) => {
    const r = await send('Runtime.evaluate', {
      expression,
      awaitPromise: true,
      returnByValue: true,
    });
    if (r.result && r.result.exceptionDetails) {
      return 'EXC:' + r.result.exceptionDetails.text;
    }
    return r.result && r.result.result ? r.result.result.value : r.result;
  };

  const title = await evalp('document.title');
  const gate = await evalp(
    'document.title === "Unauthorized copy" || !!document.querySelector("body[style*=flex]")'
  );
  const midi = await evalp(
    'navigator.requestMIDIAccess().then(a=>({size:a.inputs.size,ids:Array.from(a.inputs.keys())})).catch(e=>"ERR:"+e)'
  );
  const hooked = await evalp(`navigator.requestMIDIAccess().then(a=>{
    const p=a.inputs.get('e1-ble-midi'); if(!p) return 'noport';
    window.__midiProbe=[]; const old=p.onmidimessage;
    p.onmidimessage=(e)=>{ window.__midiProbe.push(Array.from(e.data)); if(old) old.call(p,e); };
    return 'hooked';
  }).catch(e=>'ERR:'+e)`);

  let midiWrite = '';
  try {
    midiWrite = execFileSync(
      ADB,
      [
        '-s', SERIAL, 'shell',
        // 90 3C 64 (noteOn 60), 3E 50 (running status noteOn 62 vel 80),
        // 80 3C 00 (noteOff 60)
        "printf '\\220\\074\\144\\076\\120\\200\\074\\000' >> /tmp/e1-picoloop-midi.fifo && echo written",
      ],
      { encoding: 'utf8', timeout: 10000 }
    ).trim();
  } catch (e) {
    midiWrite = 'ERR ' + e.message;
  }
  await sleep(3000);
  const probe = await evalp('window.__midiProbe||null');

  const shot = await send('Page.captureScreenshot', { format: 'png' });
  fs.writeFileSync(SHOT, Buffer.from(shot.result.data, 'base64'));

  const val = (a) => a.value !== undefined ? a.value : a.description;
  const consoleErrs = events
    .filter((e) => e.method === 'Runtime.consoleAPICalled' && ['error', 'warning'].includes(e.params.type))
    .map((e) => ({ type: e.params.type, args: (e.params.args || []).map(val).slice(0, 3) }));
  const exceptions = events
    .filter((e) => e.method === 'Runtime.exceptionThrown')
    .map((e) => (e.params.exceptionDetails.text || '') + ': ' +
      ((e.params.exceptionDetails.exception && e.params.exceptionDetails.exception.description) || ''));
  const logErrs = events
    .filter((e) => e.method === 'Log.entryAdded' && ['error', 'warning'].includes(e.params.entry.level))
    .map((e) => e.params.entry.text);
  const reqUrl = new Map();
  events.forEach((e) => {
    if (e.method === 'Network.requestWillBeSent') reqUrl.set(e.params.requestId, e.params.request.url);
  });
  const badReqs = events
    .filter((e) => e.method === 'Network.responseReceived' && e.params.response.status >= 400)
    .map((e) => ({ status: e.params.response.status, url: e.params.response.url }));
  const failedReqs = events
    .filter((e) => e.method === 'Network.loadingFailed')
    .map((e) => ({ err: e.params.errorText, url: reqUrl.get(e.params.requestId) || '' }));
  const wsEvents = events
    .filter((e) => e.method === 'Network.webSocketCreated' || e.method === 'Network.webSocketFrameReceived')
    .slice(0, 8)
    .map((e) => ({ m: e.method, url: e.params.url || '',
      frame: (e.params.response && e.params.response.payloadData || '').slice(0, 120) }));

  console.log(JSON.stringify({
    title, gate, midi, hooked, midiWrite, probe,
    consoleErrs: consoleErrs.slice(0, 20),
    exceptions: exceptions.slice(0, 10),
    logErrs: logErrs.slice(0, 10),
    badReqs,
    failedReqs,
    wsEvents,
    shot: SHOT,
    shotBytes: fs.statSync(SHOT).size,
  }, null, 1));
  ws.close();
}

main().catch((e) => { console.error('FATAL', e); process.exit(1); });
