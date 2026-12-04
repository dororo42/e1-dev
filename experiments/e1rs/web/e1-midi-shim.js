// E1 Web MIDI shim — feeds the Shuffle Drummer UI from e1rs (FIFO -> WS).
// Loaded before the app's modules; replaces navigator.requestMIDIAccess with a
// single synthetic input whose messages come from ws://<host>/ws
// ({"type":"midi","status":..,"d1":..,"d2":..}).  The app's own code is not
// modified: it sees a normal MIDIAccess with one connected input.
(function () {
  "use strict";
  if (window.__e1MidiShim) return;
  window.__e1MidiShim = true;

  var listeners = [];
  var port = {
    id: "e1-ble-midi",
    name: "E1 BLE MIDI",
    manufacturer: "Sogou E1",
    version: "1.0",
    type: "input",
    state: "connected",
    connection: "open",
    onmidimessage: null,
    open: function () { return Promise.resolve(port); },
    close: function () { return Promise.resolve(port); }
  };
  var inputs = new Map([["e1-ble-midi", port]]);
  var access = {
    inputs: inputs,
    outputs: new Map(),
    sysexEnabled: false,
    onstatechange: null,
    addEventListener: function (type, fn) {
      if (type === "statechange" && typeof fn === "function") listeners.push(fn);
    },
    removeEventListener: function (type, fn) {
      if (type !== "statechange") return;
      var i = listeners.indexOf(fn);
      if (i >= 0) listeners.splice(i, 1);
    }
  };

  function fireState() {
    var ev = { type: "statechange", port: port, target: access, currentTarget: access };
    try { if (typeof access.onstatechange === "function") access.onstatechange(ev); } catch (e) {}
    listeners.slice().forEach(function (fn) { try { fn(ev); } catch (e) {} });
  }

  function deliver(status, d1, d2) {
    status &= 0xff;
    d1 &= 0x7f;
    d2 &= 0x7f;
    var hi = status & 0xf0;
    var data = (hi === 0xc0 || hi === 0xd0)
      ? new Uint8Array([status, d1])
      : new Uint8Array([status, d1, d2]);
    var ev = {
      type: "midimessage",
      data: data,
      timeStamp: (window.performance && performance.now()) || Date.now(),
      target: port,
      currentTarget: port,
      srcElement: port
    };
    try { if (typeof port.onmidimessage === "function") port.onmidimessage(ev); } catch (e) {}
  }

  var ws = null;
  var retry = 0;
  function connect() {
    if (ws && (ws.readyState === 0 || ws.readyState === 1)) return;
    var proto = location.protocol === "https:" ? "wss:" : "ws:";
    try { ws = new WebSocket(proto + "//" + location.host + "/ws"); } catch (e) { return; }
    ws.onopen = function () {
      retry = 0;
      if (port.state !== "connected") { port.state = "connected"; fireState(); }
    };
    ws.onmessage = function (msg) {
      var m;
      try { m = JSON.parse(msg.data); } catch (e) { return; }
      if (!m || m.type !== "midi") return;
      deliver(m.status | 0, m.d1 | 0, m.d2 | 0);
    };
    ws.onclose = function () {
      ws = null;
      var wait = Math.min(10000, 500 * Math.pow(2, retry++));
      setTimeout(connect, wait);
    };
    ws.onerror = function () { try { ws.close(); } catch (e) {} };
  }

  navigator.requestMIDIAccess = function () {
    connect();
    return Promise.resolve(access);
  };
  if (navigator.requestMIDIAccess) connect();
})();
