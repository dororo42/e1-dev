import QtQuick 2.9
import QtQuick.Window 2.2
import "token.js" as T
import "api-gen.js" as ApiGen
import "pages"
import "components"

// E1 320x320 launcher.
//   page 1 - 启动器: [Drummer] / [VMPC] / [ShuffleDrummer] / [Padwolf] (four rows) / hint + status
//   page 2 - 工具:   [E1 原生系统] + FTP + WebDAV + ReaderServer + PicoLoop (scrollable list)
// Swipe right on 启动器 to enter 工具; swipe left on 工具 to return.  The page
// order in the Flickable is therefore 工具 (x=0) then home (x=320), and the
// initial contentX is 320.  Launches stay on the pages: drum/shuffle links are
// token-free LAN addresses shown on the row itself, so no QR view is generated.
Window {
    id: win
    width: 320
    height: 320
    visible: true
    color: "#0a0e12"
    flags: Qt.FramelessWindowHint

    property int page: 0              // 0 = 启动器, 1 = 工具（FTP / PicoLoop）
    property string mode: ""          // engine state: drum | synth | idle
    property int navigationEpoch: 0
    property bool touchHeld: false
    property bool exitRequested: false
    readonly property bool pageSettled: !fl.moving && !snapAnim.running
    property string status: "状态：就绪"
    property string statusKind: "idle" // idle | busy | ok | err
    property string urlHost: ""
    property string urlPath: ""
    property bool busy: false

    // ---- idle auto-return to native ----
    // 300 s without any *use* returns to the native UI via Qt.exit(42)
    // (same one-shot semantics as the button).  Use means either a touch/key
    // on the device (lastTouch, every page calls resetIdle()) or a *user
    // operation* on one of the projects (lastNet = the activity epoch that
    // api.sh aggregates: LAN drum/PicoLoop request, padwolf 18091 action,
    // vmpc 18097 action, drumd pad hit including BLE MIDI).  The newest of the
    // two wins.  The epoch is the moment of the operation, not the moment of
    // the poll, so a page that only keeps polling can never hold the launcher
    // on screen; the timeout still fires.
    // The limit can be shortened for tests through token.js (IDLE, written by
    // run.sh from E1_LAUNCHER_IDLE).
    property int idleLimit: (typeof T.IDLE === "number" && T.IDLE > 0) ? T.IDLE : 300
    property int idleLeft: 300
    property bool idleOn: true
    property double lastTouch: 0      // epoch seconds, local touch/key
    property double lastNet: 0        // epoch seconds, last LAN-side request
    property double lastClock: 0      // last wall-clock sample for jump detection
    property double lastUptime: 0     // last /proc/uptime sample (monotonic-ish)
    property double wallAtUptime: 0   // wall clock at the last uptime sample
    property int idleConfirm: 0       // consecutive seconds past the idle limit
    property alias volRepeating: volRepeat.running
    property alias confirmOpen: toolsPage.confirmOpen

    // ---- FTP state (page 2) ----
    property bool ftpRunning: false
    property bool ftpBusy: false
    property bool ftpGetting: false   // an 8 s status poll is in flight
    property bool ftpReadwrite: true
    property string ftpHost: ""
    property int ftpPort: 0
    property string ftpUrl: ""
    property string ftpRoot: ""
    property string ftpErr: ""
    // ---- AP state (page 2, same delegate as FTP) ----
    property bool apRunning: false
    property bool apBusy: false
    property bool apGetting: false
    property bool apWaiting: false
    property string apSsid: ""
    property string apIp: ""
    property int apPort: 18080
    property int apClients: 0
    property string apUrl: ""
    property string apErr: ""
    // The launcher is on screen long before wlan0 is up after a boot
    // (~90 s here), so a tap can precede the address.  Rather than dead-end
    // with "no LAN address", wait and retry; the action runs by itself as
    // soon as an address appears.
    property bool netWaiting: false
    property int netTries: 0
    property bool ftpWaiting: false
    property int ftpTries: 0

    // ---- ShuffleDrummer state (home page) ----
    // e1rs, a LAN web server on a fixed port.  Same retry-on-no-IP rule as
    // FTP; the button toggles start/stop and the row shows the LAN address.
    property bool shuffleRunning: false
    property bool shuffleBusy: false
    property bool shuffleGetting: false
    property string shuffleHost: ""
    property int shufflePort: 0
    property string shuffleUrl: ""
    property string shuffleRoot: ""
    property string shuffleErr: ""
    property bool shuffleWaiting: false
    property int shuffleTries: 0

    // ---- ReaderServer state (page 2, row below FTP) ----
    // A separate e1rs instance on :18095 serving the epub+md book library
    // (LAN-open read-only).  Same retry-on-no-IP rule as FTP; the button
    // toggles start/stop exactly like the FTP row.
    property bool readerRunning: false
    property bool readerBusy: false
    property bool readerGetting: false
    property string readerHost: ""
    property int readerPort: 0
    property string readerUrl: ""
    property string readerRoot: ""
    property string readerErr: ""
    property bool readerWaiting: false
    property int readerTries: 0

    // ---- WebDAV state (page 2, row below FTP) ----
    // e1webd, an anonymous read-write WebDAV server on a fixed port (18096).
    // Same retry-on-no-IP rule and toggle behaviour as the FTP row; no token
    // or password on the data plane, only this control route is gated.
    property bool webdavRunning: false
    property bool webdavBusy: false
    property bool webdavGetting: false
    property bool webdavReadwrite: true
    property string webdavHost: ""
    property int webdavPort: 0
    property string webdavUrl: ""
    property string webdavRoot: ""
    property string webdavErr: ""
    property bool webdavWaiting: false
    property int webdavTries: 0

    // ---- VMPC state (home page, row below Drummer) ----
    // vmpc-headless, a local ALSA audio engine (VMPC2000XL sampler core, no
    // GUI, no LAN port).  The row shows the audio device instead of a port.
    // No retry-on-no-IP: audio does not depend on the network.
    property bool vmpcRunning: false
    property bool vmpcBusy: false
    property bool vmpcGetting: false
    property string vmpcErr: ""
    property string vmpcAlsa: "hw:0,0"
    property int vmpcGain: 100      // VMPC own output gain %, from API readback
    property int vmpcVolDir: 0      // +1 / -1 while a volume key is held
    property bool vmpcVolBusy: false

    // ---- Padwolf state (home page, bottom row) ----
    // padwolf is the drum-machine web page + its own control CGI, served by a
    // private inetd listener on the fixed port 18091 (e1-padwolfctl.sh owns it;
    // the system 18080 listener is untouched).  The row shows the bare port
    // ":18091", exactly like ShuffleDrummer shows ":18090".  No retry-on-no-IP:
    // the launcher talks to 127.0.0.1 and the page is used from the LAN.
    property bool padwolfRunning: false
    property bool padwolfBusy: false
    property bool padwolfGetting: false
    property string padwolfErr: ""
    property int padwolfPort: 18091

    // ---- RemoteFM1 headless panel host (home row) ----
    // E1 runs e1-remotefm1 in the background; the LAN browser renders its
    // 240x240 panel from TILES over SSE and sends key/knob events back.
    property bool remoteFmRunning: false
    property bool remoteFmBusy: false
    property bool remoteFmGetting: false
    property string remoteFmErr: ""
    property string remoteFmUrl: ""
    property int remoteFmPort: 18098


    function remoteFmLabel() {
        if (win.remoteFmBusy) return win.remoteFmRunning ? "停止中…" : "启动中…";
        if (win.remoteFmRunning) return "运行中";
        return win.remoteFmErr !== "" ? "失败" : "未启动";
    }
    function remoteFmColor() {
        if (win.remoteFmBusy) return "#ffd60a";
        if (win.remoteFmRunning) return "#35e07a";
        if (win.remoteFmErr !== "") return "#ff8888";
        return "#8fa3b5";
    }
    function remoteFmAddr() {
        // Same port-only style as the other home rows; no LAN IP on screen.
        return ":" + win.remoteFmPort;
    }
    function remoteFmApply(j) {
        if (!ApiGen.stateSchema(j)) return;
        if (j.activity !== undefined) win.noteNet(j.activity);
        if (j.running !== undefined) win.remoteFmRunning = !!j.running;
        if (j.url !== undefined) win.remoteFmUrl = j.url || "";
        if (j.ok === false && j.error) win.remoteFmErr = j.error;
        else if (j.ok !== undefined) win.remoteFmErr = "";
    }
    function remoteFmGet() {
        if (win.remoteFmGetting) return;
        win.remoteFmGetting = true;
        var gen = ApiGen.getToken("remotefm");
        var x = new XMLHttpRequest();
        x.timeout = 8000;
        x.onreadystatechange = function () {
            if (x.readyState !== XMLHttpRequest.DONE) return;
            win.remoteFmGetting = false;
            if (!ApiGen.getFresh("remotefm", gen)) return;
            if (x.status !== 200) { win.remoteFmErr = "无法连接本机服务"; return; }
            var j;
            try { j = JSON.parse(x.responseText); } catch (e) { win.remoteFmErr = "响应格式错误"; return; }
            remoteFmApply(j);
        };
        x.open("GET", "http://127.0.0.1:18080/api/remotefm?token=" + T.TOK +
               "&t=" + Date.now(), true);
        x.send();
    }
    function remoteFmToggle() {
        win.resetIdle();
        if (win.remoteFmBusy || win.busy) return;
        win.remoteFmBusy = true;
        var guard = ApiGen.startPost("remotefm");
        win.remoteFmErr = "";
        var act = win.remoteFmRunning ? "stop" : "start";
        var x = new XMLHttpRequest();
        x.timeout = 25000;
        x.ontimeout = function () {
            win.remoteFmBusy = false;
            if (!guard.finish()) return;
            win.remoteFmErr = "控制口 25 秒未响应，再点一次即可确认";
            setStatus("状态：" + win.remoteFmErr, "busy");
        };
        x.onreadystatechange = function () {
            if (x.readyState !== XMLHttpRequest.DONE) return;
            if (!win) return;
            win.remoteFmBusy = false;
            if (!guard.finish()) return;
            var j;
            try { j = JSON.parse(x.responseText); } catch (e) { win.remoteFmErr = "响应格式错误"; return; }
            if (!ApiGen.stateSchema(j)) { win.remoteFmErr = "响应格式错误"; return; }
            remoteFmApply(j);
            if (!j.ok) {
                setStatus("状态：RemoteFM1 操作失败：" + (j.error || "unknown"), "err");
                return;
            }
            setStatus(win.remoteFmRunning ? "状态：RemoteFM1 运行中" : "状态：RemoteFM1 已停止",
                      win.remoteFmRunning ? "ok" : "idle");
        };
        x.open("POST", "http://127.0.0.1:18080/api/remotefm?csrf=" + T.TOK, true);
        x.setRequestHeader("Content-Type", "application/x-www-form-urlencoded");
        x.setRequestHeader("X-E1-Request", "1");
        x.send("action=" + act);
    }

    // ---- Drift ambient mixer (home row) ----
    // E1 runs driftd (18099) headless, mutually exclusive with RemoteFM1.
    property bool driftRunning: false
    property bool driftBusy: false
    property bool driftGetting: false
    // separate in-flight flag: /status polls must not be skipped just because
    // the 18080 /api/drift poll is in flight (the preset highlight went stale)
    property bool driftStatusGetting: false
    property string driftErr: ""
    property string driftUrl: ""
    property int driftPort: 18099
    property bool driftMenuOpen: false
    property string driftActivePreset: ""

    function driftLabel() {
        if (win.driftBusy) return win.driftRunning ? "停止中…" : "启动中…";
        if (win.driftRunning) return "运行中";
        return win.driftErr !== "" ? "失败" : "未启动";
    }
    function driftColor() {
        if (win.driftBusy) return "#ffd60a";
        if (win.driftRunning) return "#35e07a";
        if (win.driftErr !== "") return "#ff8888";
        return "#8fa3b5";
    }
    function driftAddr() { return ":" + win.driftPort; }
    function driftApply(j) {
        if (!ApiGen.stateSchema(j)) return;
        if (j.activity !== undefined) win.noteNet(j.activity);
        if (j.running !== undefined) {
            win.driftRunning = !!j.running;
            if (!win.driftRunning) win.driftActivePreset = "";   // stopped: nothing plays
        }
        if (j.url !== undefined) win.driftUrl = j.url || "";
        if (j.preset !== undefined) win.driftActivePreset = j.preset || "";
        if (j.ok === false && j.error) win.driftErr = j.error;
        else if (j.ok !== undefined) win.driftErr = "";
    }
    function driftGet() {
        if (win.driftGetting) return;
        win.driftGetting = true;
        var gen = ApiGen.getToken("drift");
        var x = new XMLHttpRequest();
        x.timeout = 8000;
        x.onreadystatechange = function () {
            if (x.readyState !== XMLHttpRequest.DONE) return;
            win.driftGetting = false;
            if (!ApiGen.getFresh("drift", gen)) return;
            if (x.status !== 200) { win.driftErr = "无法连接本机服务"; return; }
            var j;
            try { j = JSON.parse(x.responseText); } catch (e) { win.driftErr = "响应格式错误"; return; }
            driftApply(j);
        };
        x.open("GET", "http://127.0.0.1:18080/api/drift?token=" + T.TOK +
               "&t=" + Date.now(), true);
        x.send();
    }
    function driftStatusGet() {
        if (win.driftStatusGetting) return;
        win.driftStatusGetting = true;
        var x = new XMLHttpRequest();
        x.timeout = 4000;
        x.onreadystatechange = function () {
            if (x.readyState !== XMLHttpRequest.DONE) return;
            win.driftStatusGetting = false;
            if (!win) return;
            if (x.status !== 200) {
                // driftd gone: no preset can be playing, drop the stale ●
                win.driftActivePreset = "";
                return;
            }
            var j;
            try { j = JSON.parse(x.responseText); } catch (e) { return; }
            if (j.preset !== undefined) win.driftActivePreset = j.preset || "";
            if (j.playing === 0 && j.preset === undefined) win.driftActivePreset = "";
        };
        x.open("GET", "http://127.0.0.1:" + win.driftPort + "/status", true);
        x.send();
    }
    function driftToggle() {
        win.resetIdle();
        if (win.driftBusy || win.busy) return;
        win.driftBusy = true;
        var guard = ApiGen.startPost("drift");
        win.driftErr = "";
        var act = win.driftRunning ? "stop" : "start";
        var x = new XMLHttpRequest();
        x.timeout = 25000;
        x.ontimeout = function () {
            win.driftBusy = false;
            if (!guard.finish()) return;
            win.driftErr = "控制口 25 秒未响应，再点一次即可确认";
            setStatus("状态：" + win.driftErr, "busy");
        };
        x.onreadystatechange = function () {
            if (x.readyState !== XMLHttpRequest.DONE) return;
            if (!win) return;
            win.driftBusy = false;
            if (!guard.finish()) return;
            var j;
            try { j = JSON.parse(x.responseText); } catch (e) { win.driftErr = "响应格式错误"; return; }
            if (!ApiGen.stateSchema(j)) { win.driftErr = "响应格式错误"; return; }
            driftApply(j);
            if (!j.ok) {
                setStatus("状态：Drift 操作失败：" + (j.error || "unknown"), "err");
                return;
            }
            setStatus(win.driftRunning ? "状态：Drift 运行中" : "状态：Drift 已停止",
                      win.driftRunning ? "ok" : "idle");
        };
        x.open("POST", "http://127.0.0.1:18080/api/drift?csrf=" + T.TOK, true);
        x.setRequestHeader("Content-Type", "application/x-www-form-urlencoded");
        x.setRequestHeader("X-E1-Request", "1");
        x.send("action=" + act);
    }

    function driftSendPreset(name) {
        win.driftMenuOpen = false;
        win.resetIdle();
        var x = new XMLHttpRequest();
        x.timeout = 8000;
        x.ontimeout = function () {
            win.driftErr = "预设请求超时";
            setStatus("状态：Drift 预设超时", "err");
        };
        x.onreadystatechange = function () {
            if (x.readyState !== XMLHttpRequest.DONE) return;
            if (!win) return;
            if (x.status !== 200) {
                win.driftErr = "预设请求失败";
                setStatus("状态：Drift 预设失败", "err");
                return;
            }
            win.driftErr = "";
            win.driftActivePreset = name;
            setStatus("状态：Drift 预设 " + name, "ok");
        };
        x.open("POST", "http://127.0.0.1:" + win.driftPort + "/event", true);
        x.setRequestHeader("Content-Type", "application/x-www-form-urlencoded");
        x.setRequestHeader("X-E1-Request", "1");
        x.setRequestHeader("Origin", "http://127.0.0.1:" + win.driftPort);
        x.send("preset=" + encodeURIComponent(name));
    }
    function driftPlayPreset(name) {
        win.resetIdle();
        if (win.driftRunning) { win.driftSendPreset(name); return; }
        if (win.driftBusy || win.busy) return;
        win.driftBusy = true;
        var guard = ApiGen.startPost("drift");
        win.driftErr = "";
        var x = new XMLHttpRequest();
        x.timeout = 25000;
        x.ontimeout = function () {
            win.driftBusy = false;
            if (!guard.finish()) return;
            win.driftErr = "控制口 25 秒未响应，再点一次即可确认";
            setStatus("状态：" + win.driftErr, "err");
        };
        x.onreadystatechange = function () {
            if (x.readyState !== XMLHttpRequest.DONE) return;
            if (!win) return;
            win.driftBusy = false;
            if (!guard.finish()) return;
            var j;
            try { j = JSON.parse(x.responseText); } catch (e) { win.driftErr = "响应格式错误"; return; }
            if (!ApiGen.stateSchema(j)) { win.driftErr = "响应格式错误"; return; }
            driftApply(j);
            if (!j.ok) { setStatus("状态：Drift 启动失败：" + (j.error || "unknown"), "err"); return; }
            win.driftSendPreset(name);
        };
        x.open("POST", "http://127.0.0.1:18080/api/drift?csrf=" + T.TOK, true);
        x.setRequestHeader("Content-Type", "application/x-www-form-urlencoded");
        x.setRequestHeader("X-E1-Request", "1");
        x.send("action=start");
    }

    // ---- drum / synth launch state (home + tools rows) ----
    // launchAction/launchMode describe the request in flight so each row can
    // show its own 启动中/停止中 instead of a shared status line.  drumErr and
    // synthErr hold the last start/stop failure for that row.
    property string launchAction: ""
    property string launchMode: ""
    property string drumErr: ""
    property string synthErr: ""

    // ---- WiFi / Bluetooth flags (top-right) ----
    // /api/radio is polled every 3 s.  States come from the kernel/BlueZ
    // (never from a stored preference): connected | ready | starting | off |
    // absent | error.  Tapping a disabled one starts it through the same
    // wpa_supplicant/dhcpcd and bt-up.sh paths the tools already use.
    property string wifiState: "off"
    property string btState: "off"
    property string wifiSsid: ""
    property string wifiIp: ""
    property string btName: ""
    property bool radioGetting: false
    property bool radioBusy: false

    // Page-2 title comes from run.sh (E1_LAUNCHER_TOOLS), so renaming the page
    // never needs a QML change.  T.TOOLS_TITLE is absent on older token.js.
    property string toolsTitle: (typeof T.TOOLS_TITLE === "string" && T.TOOLS_TITLE !== "")
                                ? T.TOOLS_TITLE : "工具"

    // One entry per launchable function.  Adding a function = append a
    // ListElement + a case in toolDo(); the page layout does not change.
    ListModel {
        id: toolModel
        ListElement { toolKey: "ftp"; toolName: "FTP" }
        ListElement { toolKey: "ap"; toolName: "AP" }
        ListElement { toolKey: "webdav"; toolName: "WebDAV" }
        ListElement { toolKey: "reader"; toolName: "ReaderServer" }
        ListElement { toolKey: "picoloop"; toolName: "PicoLoop" }
    }

    function errText(c) {
        var m = {
            busy: "另一个启动操作正在进行，请稍后重试",
            drum_start_failed: "鼓机启动失败，请查看设备日志",
            synth_start_failed: "PicoLoop 启动失败，请查看设备日志",
            bad_mode: "参数错误", bad_action: "参数错误",
            no_engine: "当前没有运行中的引擎",
            no_lan_ip: "网络未就绪：WiFi 还没拿到地址",
            bad_csrf: "控制请求被拒绝", bad_token: "未授权"
        };
        return m[c] || ("操作失败：" + c);
    }

    // Why the server has no usable LAN address right now (from "detail").
    function whyText(d) {
        if (d === "no_iface") return "系统没有 wlan0";
        if (d === "iface_down") return "wlan0 未就绪";
        if (d === "no_link") return "已开网卡但未关联 AP";
        if (d === "no_lease") return "已关联，等待分配地址";
        return "没有局域网地址";
    }

    function ftpErrText(c) {
        var m = {
            no_ftpd: "设备缺少 FTP 服务程序",
            bind_failed: "FTP 启动失败，请重试",
            ports_busy: "端口 2121–2130 均被占用",
            leftover_stuck: "旧 FTP 进程无法清理",
            no_lan_ip: "网络未就绪：没有局域网地址",
            bad_host: "没有可用的局域网地址",
            bad_root: "FTP 目录不可用",
            root_readonly: "FTP 目录不可写",
            stop_failed: "停止失败，请重试",
            ftp_failed: "FTP 服务操作失败",
            bad_csrf: "页面会话已过期",
            bad_token: "页面会话已过期"
        };
        return m[c] || ("FTP 操作失败：" + c);
    }

    function webdavErrText(c) {
        var m = {
            no_server: "设备缺少 WebDAV 服务程序",
            bind_failed: "WebDAV 启动失败，请重试",
            ports_busy: "端口 18096 被占用",
            leftover_stuck: "旧 WebDAV 进程无法清理",
            no_lan_ip: "网络未就绪：没有局域网地址",
            bad_host: "没有可用的局域网地址",
            bad_root: "WebDAV 目录不可用",
            root_readonly: "WebDAV 目录不可写",
            stop_failed: "停止失败，请重试",
            webdav_failed: "WebDAV 服务操作失败",
            bad_csrf: "页面会话已过期",
            bad_token: "页面会话已过期"
        };
        return m[c] || ("WebDAV 操作失败：" + c);
    }

    function shuffleErrText(c) {
        var m = {
            no_server: "设备缺少 ShuffleDrummer 服务程序",
            bind_failed: "ShuffleDrummer 启动失败，请重试",
            ports_busy: "端口 18090 已被占用",
            leftover_stuck: "旧 ShuffleDrummer 进程无法清理",
            no_lan_ip: "网络未就绪：没有局域网地址",
            bad_host: "没有可用的局域网地址",
            bad_root: "网页目录不可用",
            stop_failed: "停止失败，请重试",
            shuffle_failed: "ShuffleDrummer 操作失败",
            bad_csrf: "页面会话已过期",
            bad_token: "页面会话已过期"
        };
        return m[c] || ("ShuffleDrummer 操作失败：" + c);
    }

    // Row caption on the home page.  The state line stays short ("运行中" /
    // "未启动" / "失败"); the port goes on the second line (see shuffleAddr).
    function shuffleLabel() {
        if (win.shuffleWaiting) return "等待网络…";
        if (win.shuffleBusy) return win.shuffleRunning ? "停止中…" : "启动中…";
        if (win.shuffleRunning) return "运行中";
        return win.shuffleErr !== "" ? "失败" : "未启动";
    }
    function shuffleColor() {
        if (win.shuffleWaiting || win.shuffleBusy) return "#fbbf24";
        if (win.shuffleRunning) return "#35e07a";
        if (win.shuffleErr !== "") return "#ff8888";
        return "#8fa3b5";
    }

    // Home-page drum row.  Same wording rules as the tools rows.
    function drumStatus() {
        if (win.busy && win.launchMode === "drum")
            return win.launchAction === "stop" ? "停止中…" : "启动中…";
        if (win.drumErr !== "") return "失败";
        return win.mode === "drum" ? "运行中" : "未启动";
    }
    function drumStatusColor() {
        if (win.busy && win.launchMode === "drum") return "#fbbf24";
        if (win.drumErr !== "") return "#ff8888";
        if (win.mode === "drum") return "#35e07a";
        return "#8fa3b5";
    }
    function drumToggle() {
        win.resetIdle();
        if (win.busy || win.netWaiting) return;
        if (win.mode === "drum") win.post("stop", "drum");
        else win.post("start", "drum");
    }

    // ---- VMPC (home page row below Drummer) ----
    // A headless local engine: the second line shows its OWN port 18097.
    function vmpcErrText(c) {
        var m = {
            no_server: "设备缺少 VMPC 程序",
            bad_root: "VMPC 数据目录不可用",
            start_failed: "VMPC 启动失败，请查看设备日志",
            leftover_stuck: "旧 VMPC 进程无法清理",
            stop_failed: "停止失败，请重试",
            vmpc_failed: "VMPC 操作失败",
            bad_csrf: "页面会话已过期",
            bad_token: "页面会话已过期"
        };
        return m[c] || ("VMPC 操作失败：" + c);
    }
    function vmpcLabel() {
        if (win.vmpcBusy) return win.vmpcRunning ? "停止中…" : "启动中…";
        if (win.vmpcRunning) return "运行中";
        return win.vmpcErr !== "" ? "失败" : "未启动";
    }
    function vmpcColor() {
        if (win.vmpcBusy) return "#fbbf24";
        if (win.vmpcRunning) return "#35e07a";
        if (win.vmpcErr !== "") return "#ff8888";
        return "#8fa3b5";
    }
    // Address (second) line: VMPC's OWN independent port ":18097", served by
    // vmpcweb.sh (a dedicated inetd listener).  VMPC is a headless local engine
    // with no frontend of its own; 18097 hosts its status/control page so the
    // button advertises a port that actually serves VMPC.  It must NOT show the
    // shared 18080 (Drummer/PicoLoop): that port's bare / serves PicoLoop's
    // "E1 Stage", which made VMPC look identical to PicoLoop.  Bare ":port", no
    // IP, pure ASCII, short enough to never elide in the 92px column.
    function vmpcAddr() { return ":18097"; }
    function vmpcAddrColor() { return addrColorFromStatus(vmpcColor()); }
    function vmpcApply(j) {
        if (!ApiGen.stateSchema(j)) return;
        if (j.activity !== undefined) win.noteNet(j.activity);
        if (j.running !== undefined) win.vmpcRunning = !!j.running;
        if (j.alsa !== undefined) win.vmpcAlsa = j.alsa;
        if (j.gain !== undefined) win.vmpcGain = j.gain;
        if (j.ok === false && j.error)
            win.vmpcErr = vmpcErrText(j.error);
        else if (j.ok !== undefined)
            win.vmpcErr = "";
    }
    function vmpcGet() {
        if (vmpcBusy || vmpcGetting) return;
        vmpcGetting = true;
        var gen = ApiGen.getToken("vmpc");
        var x = new XMLHttpRequest();
        x.timeout = 8000;   // a lost reply must not stop later status refreshes
        x.onreadystatechange = function () {
            if (x.readyState !== XMLHttpRequest.DONE) return;
            vmpcGetting = false;
            if (!ApiGen.getFresh("vmpc", gen)) return;
            if (x.status !== 200) { win.vmpcErr = "无法连接本机服务"; return; }
            var j;
            try { j = JSON.parse(x.responseText); } catch (e) { win.vmpcErr = "响应格式错误"; return; }
            vmpcApply(j);
        };
        x.open("GET", "http://127.0.0.1:18080/api/vmpc?token=" + T.TOK +
               "&t=" + Date.now(), true);
        x.send();
    }
    function vmpcToggle() {
        console.log("[vmpctoggle] run=" + vmpcRunning + " busy=" + vmpcBusy + " page=" + win.page)
        win.resetIdle();
        if (vmpcBusy) return;
        vmpcBusy = true;
        var guard = ApiGen.startPost("vmpc");
        vmpcErr = "";
        var act = vmpcRunning ? "stop" : "start";
        var x = new XMLHttpRequest();
        x.timeout = 25000;
        x.ontimeout = function () {
            vmpcBusy = false;
            if (!guard.finish()) return;
            win.vmpcErr = "控制口 25 秒未响应，引擎可能已启动，再点一次即可确认";
            setStatus("状态：" + win.vmpcErr, "busy");
        };
        x.onreadystatechange = function () {
            if (x.readyState !== XMLHttpRequest.DONE) return;
            vmpcBusy = false;
            if (!guard.finish()) return;
            if (x.status === 0) return;   // ontimeout above already said why
            if (x.status !== 200) { win.vmpcErr = "操作失败 HTTP " + x.status; return; }
            var j;
            try { j = JSON.parse(x.responseText); } catch (e) { win.vmpcErr = "响应格式错误"; return; }
            vmpcApply(j);
        };
        x.open("POST", "http://127.0.0.1:18080/api/vmpc?csrf=" + T.TOK, true);
        x.setRequestHeader("Content-Type", "application/x-www-form-urlencoded");
        x.send("action=" + act);
    }

    // ---- Padwolf (home page, bottom row) ----
    // Same presentation rules as the other drum rows: state text right aligned,
    // green while running, second line is the bare independent port ":18091".
    // Control goes through api.sh /api/padwolf (token GET, csrf POST), which is
    // the only place allowed to touch e1-padwolfctl.sh.
    function padwolfErrText(c) {
        var m = {
            no_padwolfctl: "设备缺少 padwolf 控制脚本",
            start_failed: "Padwolf 启动失败，请查看设备日志",
            inetd_failed: "Padwolf 端口监听启动失败",
            bind_failed: "端口 18091 启动失败，请重试",
            port_busy: "端口 18091 已被占用",
            stop_failed: "停止失败，请重试",
            padwolf_failed: "Padwolf 操作失败",
            bad_csrf: "页面会话已过期",
            bad_token: "页面会话已过期"
        };
        return m[c] || ("Padwolf 操作失败：" + c);
    }
    function padwolfLabel() {
        if (win.padwolfBusy) return win.padwolfRunning ? "停止中…" : "启动中…";
        if (win.padwolfRunning) return "运行中";
        return win.padwolfErr !== "" ? "失败" : "未启动";
    }
    function padwolfColor() {
        if (win.padwolfBusy) return "#fbbf24";
        if (win.padwolfRunning) return "#35e07a";
        if (win.padwolfErr !== "") return "#ff8888";
        return "#8fa3b5";
    }
    function padwolfAddr() { return ":" + win.padwolfPort; }
    function padwolfAddrColor() { return addrColorFromStatus(padwolfColor()); }
    function padwolfApply(j) {
        if (!ApiGen.stateSchema(j)) return;
        if (j.activity !== undefined) win.noteNet(j.activity);
        if (j.running !== undefined) win.padwolfRunning = !!j.running;
        if (j.port > 0) win.padwolfPort = j.port;
        if (j.ok === false && j.error)
            win.padwolfErr = padwolfErrText(j.error);
        else if (j.ok !== undefined)
            win.padwolfErr = "";
    }
    function padwolfGet() {
        if (win.padwolfBusy || win.padwolfGetting) return;
        win.padwolfGetting = true;
        var gen = ApiGen.getToken("padwolf");
        var x = new XMLHttpRequest();
        x.timeout = 8000;   // a lost reply must not stop later status refreshes
        x.onreadystatechange = function () {
            if (x.readyState !== XMLHttpRequest.DONE) return;
            if (!win) return;   // page destroyed while the request was in flight
            win.padwolfGetting = false;
            if (!ApiGen.getFresh("padwolf", gen)) return;
            if (x.status !== 200) { win.padwolfErr = "无法连接本机服务"; return; }
            var j;
            try { j = JSON.parse(x.responseText); } catch (e) { win.padwolfErr = "响应格式错误"; return; }
            padwolfApply(j);
        };
        x.open("GET", "http://127.0.0.1:18080/api/padwolf?token=" + T.TOK +
               "&t=" + Date.now(), true);
        x.send();
    }
    function padwolfToggle() {
        win.resetIdle();
        if (win.padwolfBusy) return;
        win.padwolfBusy = true;
        var guard = ApiGen.startPost("padwolf");
        win.padwolfErr = "";
        var act = win.padwolfRunning ? "stop" : "start";
        var x = new XMLHttpRequest();
        x.timeout = 25000;
        x.ontimeout = function () {
            win.padwolfBusy = false;
            if (!guard.finish()) return;
            win.padwolfErr = "控制口 25 秒未响应，页面可能已启动，再点一次即可确认";
            setStatus("状态：" + win.padwolfErr, "busy");
        };
        x.onreadystatechange = function () {
            if (x.readyState !== XMLHttpRequest.DONE) return;
            if (!win) return;   // page destroyed while the request was in flight
            win.padwolfBusy = false;
            if (!guard.finish()) return;
            if (x.status === 0) return;   // ontimeout above already said why
            if (x.status !== 200) { win.padwolfErr = "操作失败 HTTP " + x.status; return; }
            var j;
            try { j = JSON.parse(x.responseText); } catch (e) { win.padwolfErr = "响应格式错误"; return; }
            padwolfApply(j);
        };
        x.open("POST", "http://127.0.0.1:18080/api/padwolf?csrf=" + T.TOK, true);
        x.setRequestHeader("Content-Type", "application/x-www-form-urlencoded");
        x.send("action=" + act);
    }
    // One volume step (dir +1/-1).  Adjusts the engine's OWN gain via the API;
    // throttled so a held key (repeat Timer) never stacks requests.  No-op when
    // VMPC is not running, so the body keys keep their default behaviour.
    function vmpcVolStep(dir) {
        if (!win.vmpcRunning || win.vmpcVolBusy) return;
        win.vmpcVolBusy = true;
        var guard = ApiGen.startPost("vmpc");
        var act = dir > 0 ? "volup" : "voldown";
        var x = new XMLHttpRequest();
        // Throttled by a repeat key: a stuck vmpcVolBusy would silence the body
        // volume keys for the rest of the session, so bound it short.
        x.timeout = 5000;
        x.onreadystatechange = function () {
            if (x.readyState !== XMLHttpRequest.DONE) return;
            win.vmpcVolBusy = false;
            if (!guard.finish()) return;
            if (x.status !== 200) return;
            var j;
            try { j = JSON.parse(x.responseText); } catch (e) { return; }
            if (!ApiGen.stateSchema(j)) return;
            if (j.gain !== undefined) win.vmpcGain = j.gain;
            win.vmpcRunning = !!j.running;
        };
        x.open("POST", "http://127.0.0.1:18080/api/vmpc?csrf=" + T.TOK, true);
        x.setRequestHeader("Content-Type", "application/x-www-form-urlencoded");
        x.send("action=" + act);
    }

    // Per-tool presentation, keyed by toolKey.  Unknown keys fall back to
    // inert defaults so a new entry cannot break the page.
    // One row = name on the left, a two-line right block (state on top,
    // address below).  The state line stays short; the address line carries
    // the port (FTP: real IP:port while running).
    function toolStatus(k) {
        if (k === "ap") {
            if (win.apWaiting) return "等待网络…";
            if (win.apBusy) return win.apRunning ? "停止中…" : "启动中…";
            if (win.apRunning) return "运行中";
            return win.apErr !== "" ? "失败" : "未启动";
        }
        if (k === "ftp") {
            if (win.ftpWaiting) return "等待网络…";
            if (win.ftpBusy) return win.ftpRunning ? "停止中…" : "启动中…";
            if (win.ftpRunning) return "运行中";
            return win.ftpErr !== "" ? "失败" : "未启动";
        }
        if (k === "webdav") {
            if (win.webdavWaiting) return "等待网络…";
            if (win.webdavBusy) return win.webdavRunning ? "停止中…" : "启动中…";
            if (win.webdavRunning) return "运行中";
            return win.webdavErr !== "" ? "失败" : "未启动";
        }
        if (k === "reader") {
            if (win.readerWaiting) return "等待网络…";
            if (win.readerBusy) return win.readerRunning ? "停止中…" : "启动中…";
            if (win.readerRunning) return "运行中";
            return win.readerErr !== "" ? "失败" : "未启动";
        }
        if (k === "picoloop") {
            if (win.busy && win.launchMode === "synth")
                return win.launchAction === "stop" ? "停止中…" : "启动中…";
            if (win.synthErr !== "") return "失败";
            return win.mode === "synth" ? "运行中" : "未启动";
        }
        return "";
    }
    function toolStatusColor(k) {
        if (k === "ap" && win.apBusy) return "#fbbf24";
        if (k === "ap" && win.apRunning) return "#35e07a";
        if (k === "ap" && win.apErr !== "") return "#ff8888";
        if (k === "ftp" && win.ftpWaiting) return "#fbbf24";
        if (k === "ftp" && win.ftpBusy) return "#fbbf24";
        if (k === "ftp" && win.ftpRunning) return "#35e07a";
        if (k === "ftp" && win.ftpErr !== "") return "#ff8888";
        if (k === "webdav" && win.webdavWaiting) return "#fbbf24";
        if (k === "webdav" && win.webdavBusy) return "#fbbf24";
        if (k === "webdav" && win.webdavRunning) return "#35e07a";
        if (k === "webdav" && win.webdavErr !== "") return "#ff8888";
        if (k === "reader" && win.readerWaiting) return "#fbbf24";
        if (k === "reader" && win.readerBusy) return "#fbbf24";
        if (k === "reader" && win.readerRunning) return "#35e07a";
        if (k === "reader" && win.readerErr !== "") return "#ff8888";
        if (k === "picoloop" && win.busy && win.launchMode === "synth") return "#fbbf24";
        if (k === "picoloop" && win.synthErr !== "") return "#ff8888";
        if (k === "picoloop" && win.mode === "synth") return "#35e07a";
        return "#8fa3b5";
    }
    function toolDo(k) {
        if (k === "ap") win.apToggle();
        if (k === "ftp") win.ftpToggle();
        else if (k === "webdav") win.webdavToggle();
        else if (k === "reader") win.readerToggle();
        else if (k === "picoloop") win.picoloopToggle();
    }
    function picoloopToggle() {
        win.resetIdle();
        if (win.busy || win.netWaiting) return;
        if (win.mode === "synth") win.post("stop", "synth");
        else win.post("start", "synth");
    }
    function toolActive(k) {
        if (k === "ap") return win.apRunning;
        if (k === "ftp") return win.ftpRunning;
        if (k === "webdav") return win.webdavRunning;
        if (k === "reader") return win.readerRunning;
        if (k === "picoloop") return win.mode === "synth";
        return false;
    }
    function toolDim(k) {
        if (k === "ap") return win.apBusy;
        if (k === "ftp") return win.ftpBusy;
        if (k === "webdav") return win.webdavBusy;
        if (k === "reader") return win.readerBusy;
        if (k === "picoloop") return win.busy && win.launchMode === "synth";
        return false;
    }

    // Second (address) line of each project row.  Drummer / ShuffleDrummer /
    // PicoLoop show the port only (no IP, no token): the token-free LAN entry
    // is http://<device-ip>:<port>/ and the QR view already carries the host.
    // FTP shows the real listening IP:port while running (ftpctl reports the
    // actual bound address, which may be 2121-2130); when stopped it falls back
    // to the base port hint ":2121" (dim, not a live address).
    function drumAddr() { return ":18080"; }
    function shuffleAddr() {
        return ":" + (win.shufflePort > 0 ? win.shufflePort : 18090);
    }
    function ftpAddr() {
        if (win.ftpRunning && win.ftpPort > 0)
            return (win.ftpHost !== "" ? win.ftpHost + ":" + win.ftpPort
                                       : ":" + win.ftpPort);
        return ":2121";
    }
    function webdavAddr() {
        // Fixed-port service (like ReaderServer / Drummer / ShuffleDrummer):
        // port only.  FTP shows a full IP:port because its port is variable
        // (2121-2130); WebDAV is fixed on 18096, and the "WebDAV" name is
        // longer than "FTP", so a full IP:port second line would risk eliding
        // or colliding inside the 296px row.  The port carries the address and
        // the running/idle colour carries the state, exactly like ReaderServer.
        return ":" + (win.webdavPort > 0 ? win.webdavPort : 18096);
    }
    function readerAddr() {
        // Fixed-port service (like Drummer / ShuffleDrummer): port only.  The
        // row name "ReaderServer" is long; a full IP:port second line would
        // collide with it inside the 296px row at 320x320, so the address
        // carries the port and the running/idle colour carries the state.
        return ":" + (win.readerPort > 0 ? win.readerPort : 18095);
    }
    function toolAddr(k) {
        if (k === "ap") return win.apRunning && win.apIp !== ""
            ? (win.apIp + ":" + win.apPort + " · " + win.apClients + "台")
            : ":18080";
        if (k === "ftp") return win.ftpAddr();
        if (k === "webdav") return win.webdavAddr();
        if (k === "reader") return win.readerAddr();
        if (k === "picoloop") return ":18080";
        return "";
    }

    // Address (second) line color.  The address is the main visual, so it is
    // big + bold; only a LIVE address goes yellow.  Derive it from the status
    // color so the rule is identical for every row (Drummer / ShuffleDrummer /
    // FTP / PicoLoop, and ReaderServer when added): running green -> yellow,
    // failure red stays red, everything else (idle / busy / waiting) -> gray.
    // Idle and failure must never turn yellow.
    function addrColorFromStatus(sc) {
        if (sc === "#35e07a") return "#ffd60a";   // running -> yellow
        if (sc === "#ff8888") return "#ff8888";   // failure -> red
        return "#6b8296";                         // idle / busy / waiting -> gray
    }
    function drumAddrColor() { return addrColorFromStatus(drumStatusColor()); }
    function shuffleAddrColor() { return addrColorFromStatus(shuffleColor()); }
    function toolAddrColor(k) { return addrColorFromStatus(toolStatusColor(k)); }

    function setStatus(s, kind) {
        win.status = s;
        win.statusKind = kind;
    }

    function resetIdle() {
        var now = Math.floor(Date.now() / 1000);
        win.lastTouch = now;
        win.lastClock = now;
        win.idleLeft = win.idleLimit;
        win.idleConfirm = 0;
    }

    function noteContact(down) {
        win.touchHeld = down;
        resetIdle();
    }

    function requestNative(reason) {
        if (win.exitRequested) return;
        if (reason === "button" && (win.page !== 1 || !win.pageSettled)) return;
        if (reason === "idle" && (win.touchHeld || !win.pageSettled)) return;
        win.exitRequested = true;
        console.log("[exit] native reason=" + reason + " page=" + win.page);
        Qt.exit(42);
    }

    function acceptLaunch(j, action, requestEpoch, requestMode) {
        if (!ApiGen.stateSchema(j)) return false;
        if (j.mode !== "drum" && j.mode !== "synth" && j.mode !== "idle" && j.mode !== "") return false;
        if (action !== "stop" && j.mode !== "drum" && j.mode !== "synth") return false;
        var newMode = (j.mode === "drum" || j.mode === "synth") ? j.mode : "";
        if (action === "stop") {
            win.mode = newMode;
            setStatus("状态：已停止", "idle");
            return false;
        }
        // A late refresh must not overwrite a newer engine state.  Compare
        // against the CURRENT mode before adopting the reply's mode.
        if (requestEpoch !== win.navigationEpoch ||
            (action === "refresh" && win.mode !== (requestMode || j.mode))) return false;
        win.mode = newMode;
        splitUrl(j.url || "");
        setStatus(j.mode === "drum" ? "状态：鼓机运行中" : "状态：PicoLoop 运行中", "ok");
        return true;
    }

    // Status replies carry the epoch of the last non-loopback request to
    // e1web/e1rs; only the newest stamp is kept.  The 1 s timer below turns
    // max(lastTouch, lastNet) into idleLeft, so a silent page simply stops
    // refreshing it.
    function noteNet(t) {
        var v = Number(t);
        if (!(v > 0)) return;
        var now = Math.floor(Date.now() / 1000);
        // A skewed writer can stamp the activity file slightly in the future.
        // Dropping it made an active user time out; clamping to now keeps the
        // activity honest without letting a bogus stamp freeze the timer.
        if (v > now + 2) v = now;
        if (v < now - 86400) return;   // stale file, not current use
        if (v > win.lastNet) {
            win.lastNet = v;
            win.idleConfirm = 0;
        }
    }

    // /api/radio carries /proc/uptime every 3 s.  If wall time and uptime
    // diverge, the RTC/NTP stepped: rebuild the idle baseline instead of
    // counting the step as user inactivity.
    function noteUptime(u) {
        var up = Number(u);
        if (!(up > 0)) return;
        var now = Math.floor(Date.now() / 1000);
        if (win.lastUptime > 0 && win.wallAtUptime > 0) {
            var dMono = up - win.lastUptime;
            var dWall = now - win.wallAtUptime;
            if (dMono < 0 || (dWall - dMono > 5) || (dMono - dWall > 5)) {
                console.log("idle clock step wall=" + dWall + " uptime=" + dMono + ": rebuilding baseline");
                win.lastTouch = now;
                if (win.lastNet <= 0 || now - win.lastNet > 10) win.lastNet = 0;
                win.lastClock = now;
                win.idleLeft = win.idleLimit;
                win.idleConfirm = 0;
                win.lastUptime = up;
                win.wallAtUptime = now;
                radioGet();
                return;
            }
        }
        win.lastUptime = up;
        win.wallAtUptime = now;
    }

    function idleText() {
        var s = win.idleLeft;
        if (s < 0) s = 0;
        var m = Math.floor(s / 60);
        var r = s % 60;
        return "无操作 " + m + ":" + (r < 10 ? "0" : "") + r + " 后回原生";
    }

    function splitUrl(u) {
        var k = u.indexOf("://");
        var p = (k > 0) ? u.indexOf("/", k + 3) : -1;
        if (p > 0) {
            win.urlHost = u.substring(0, p);
            win.urlPath = u.substring(p);
        } else {
            win.urlHost = u;
            win.urlPath = "";
        }
    }

    // Control contract v1 (docs/control-contract.md): read X-E1-Status, fall
    // back to the HTTP code for services that predate the header.  Keeping
    // the mapping in one place stops each caller inventing its own wording.
    function rpcStatus(x) {
        var st = "";
        try { st = x.getResponseHeader("X-E1-Status") || ""; } catch (e) {}
        if (!st) {
            if (x.status >= 200 && x.status < 400) st = "ok";
            else if (x.status === 504) st = "timeout";
            else if (x.status === 409 || x.status === 423 || x.status === 429 || x.status === 503) st = "busy";
            else if (x.status >= 400 && x.status < 500) st = "denied";
            else st = "error";
        }
        var cn = { ok: "正常", busy: "引擎忙（稍后重试）", timeout: "超时（未响应）",
                   denied: "被拒绝", error: "服务错误" };
        var kd = (st === "ok") ? "ok" : (st === "busy" ? "busy" : "err");
        return { code: st, text: cn[st] || cn.error, kind: kd };
    }

    // Record a start/stop failure on its row as well as in the (QR-only)
    // status text, so the row shows 失败 even with the old status line gone.
    function launchError(action, m, text, kind) {
        if (action === "start" || action === "stop") {
            if (m === "drum") win.drumErr = text;
            else if (m === "synth") win.synthErr = text;
        }
        setStatus("状态：" + text, kind || "err");
    }

    function post(action, m, tries) {
        if (busy || netWaiting) return;
        busy = true;
        win.launchAction = action;
        win.launchMode = m || "";
        if (m === "drum") win.drumErr = "";
        else if (m === "synth") win.synthErr = "";
        if (action === "stop")
            setStatus(m === "drum" ? "状态：鼓机停止中…" : "状态：PicoLoop 停止中…", "busy");
        else if (action === "refresh")
            setStatus("状态：正在刷新运行状态…", "busy");
        else
            setStatus(m === "drum" ? "状态：鼓机启动中…（3–5 秒）"
                                   : "状态：PicoLoop 启动中…（3–5 秒）", "busy");
        // Every user-initiated control request advances the epoch so a late
        // reply from an older request can never overwrite the newer state.
        win.navigationEpoch++;
        var requestEpoch = win.navigationEpoch;
        var x = new XMLHttpRequest();
        var timedOut = false;
        // Bound the wait by what the server can actually take: /api/launch holds
        // wait_launch_ip for E1_LAN_IP_WAIT (8 s) at most and a drum start sleeps
        // about 3 s, so a healthy reply lands in a few seconds.  20 s is that
        // bound with room for a slow card.  It used to be 75 s, justified by a
        // server deadline (/api/cmd E1_CMD_DEADLINE) that this request never
        // reaches -- and 75 s of frozen buttons on a 320x320 screen reads as a
        // dead device, not as work in progress.
        x.timeout = 20000;
        x.ontimeout = function () {
            timedOut = true;
            busy = false;
            win.launchAction = "";
            win.launchMode = "";
            // The reply is missing, not necessarily the start: the engine may be
            // up.  Report busy, and say what to do -- tapping the same row again
            // is cheap, the server returns the running instance immediately.
            launchError(action, m, "引擎忙：控制口 20 秒未响应，引擎可能已启动，再点一次即可确认", "busy");
        };
        x.onreadystatechange = function () {
            if (timedOut) return;
            if (x.readyState !== XMLHttpRequest.DONE) return;
            busy = false;
            win.launchAction = "";
            win.launchMode = "";
            if (x.status === 503) {
                var tn = tries || 0;
                var je = null;
                try { je = JSON.parse(x.responseText); } catch (et) {}
                // Only a parsed no_lan_ip response proves the server did not
                // accept the action.  Empty/unparsable 503 may hide an executed
                // non-idempotent start; never retry it automatically.
                if (!je || je.error !== "no_lan_ip") {
                    launchError(action, m, je && je.error ? errText(je.error) : "控制口 503");
                    return;
                }
                var dt = je.detail || "";
                if (tn < 10 && action !== "stop") {
                    win.netTries = tn + 1;
                    win.netWaiting = true;
                    setStatus("网络未就绪（" + win.whyText(dt) + "），正在等待 WiFi…（" + win.netTries + "/10）", "busy");
                    launchRetry.action = action;
                    launchRetry.mode = m;
                    launchRetry.tries = win.netTries;
                    launchRetry.restart();
                    return;
                }
                launchError(action, m, "WiFi 未启动（" + win.whyText(dt) + "）：请先进入「E1 原生系统」联网后再回启动器");
                return;
            }
            var rs = rpcStatus(x);
            if (x.status !== 200 || rs.code !== "ok") {
                launchError(action, m, "控制口 " + rs.text + "（HTTP " + x.status + "/" + rs.code + "）", rs.kind);
                return;
            }
            var j;
            try { j = JSON.parse(x.responseText); } catch (e) { launchError(action, m, "响应格式错误"); return; }
            if (!ApiGen.stateSchema(j)) { launchError(action, m, "响应格式错误"); return; }
            if (!j.ok) { launchError(action, m, errText(j.error)); return; }
            win.netWaiting = false;
            win.netTries = 0;
            acceptLaunch(j, action, requestEpoch, m);
        };
        var u = "http://127.0.0.1:18080/api/launch";
        x.open("POST", u, true);
        x.setRequestHeader("X-E1-Request", "1");
        x.setRequestHeader("Content-Type", "application/x-www-form-urlencoded");
        x.send("action=" + action + (m ? ("&mode=" + m) : ""));
    }

    function apErrText(c) {
        var m = {
            no_iface: "p2p0 网卡不存在", rfkill: "无线射频被屏蔽",
            no_binary: "缺少 hostapd/dnsmasq", route_conflict: "172.31.240.0/24 路由冲突",
            no_space: "存储不可写", no_token: "缺少设备 token",
            ap_start_no_enable: "热点启动失败", ap_failed: "热点操作失败",
            bad_csrf: "控制请求被拒绝", bad_token: "未授权"
        };
        return m[c] || String(c || "热点操作失败");
    }
    function apApply(j) {
        if (!ApiGen.stateSchema(j)) return;
        if (j.activity !== undefined) win.noteNet(j.activity);
        if (j.running !== undefined) win.apRunning = !!j.running;
        if (j.ssid !== undefined) win.apSsid = j.ssid || "";
        if (j.ip !== undefined) win.apIp = j.ip || "";
        if (j.port !== undefined) win.apPort = j.port || 18080;
        if (j.clients !== undefined) win.apClients = j.clients || 0;
        if (j.url !== undefined) win.apUrl = j.url || "";
        if (j.ok === false && j.error) win.apErr = apErrText(j.error);
        else if (j.ok !== undefined) win.apErr = "";
    }
    function apGet() {
        if (apBusy || apGetting) return;
        win.apGetting = true;
        var gen = ApiGen.getToken("ap");
        var x = new XMLHttpRequest();
        x.timeout = 8000;
        x.onreadystatechange = function () {
            if (x.readyState !== XMLHttpRequest.DONE) return;
            win.apGetting = false;
            if (!ApiGen.getFresh("ap", gen)) return;
            if (x.status !== 200) { win.apErr = "无法连接本机服务"; return; }
            var j;
            try { j = JSON.parse(x.responseText); } catch (e) { win.apErr = "响应格式错误"; return; }
            apApply(j);
        };
        x.open("GET", "http://127.0.0.1:18080/api/ap?token=" + T.TOK +
               "&t=" + Date.now(), true);
        x.send();
    }
    function apToggle() {
        win.resetIdle();
        if (win.apBusy || win.busy) return;
        win.apBusy = true;
        var guard = ApiGen.startPost("ap");
        win.apErr = "";
        var act = win.apRunning ? "stop" : "start";
        var x = new XMLHttpRequest();
        x.timeout = 25000;
        x.ontimeout = function () {
            win.apBusy = false;
            if (!guard.finish()) return;
            win.apErr = "控制口 25 秒未响应，再点一次即可确认";
            setStatus("状态：" + win.apErr, "busy");
        };
        x.onreadystatechange = function () {
            if (x.readyState !== XMLHttpRequest.DONE) return;
            win.apBusy = false;
            if (!guard.finish()) return;
            if (x.status === 0) return;
            if (x.status !== 200) { win.apErr = "操作失败 HTTP " + x.status; return; }
            var j;
            try { j = JSON.parse(x.responseText); } catch (e) { win.apErr = "响应格式错误"; return; }
            apApply(j);
        };
        x.open("POST", "http://127.0.0.1:18080/api/ap?csrf=" + T.TOK, true);
        x.setRequestHeader("Content-Type", "application/x-www-form-urlencoded");
        x.send("action=" + act);
    }

    function ftpApply(j) {
        if (!ApiGen.stateSchema(j)) return;
        if (j.activity !== undefined) win.noteNet(j.activity);
        if (j.running !== undefined) win.ftpRunning = !!j.running;
        if (j.readwrite !== undefined) win.ftpReadwrite = !(j.readwrite === 0 || j.readwrite === false);
        if (j.host !== undefined) win.ftpHost = j.host || "";
        if (j.port !== undefined) win.ftpPort = j.port || 0;
        if (j.url !== undefined) win.ftpUrl = j.url || "";
        if (j.root !== undefined) win.ftpRoot = j.root || "";
        if (j.ok === false && j.error)
            win.ftpErr = ftpErrText(j.error);
        else if (j.ok !== undefined)
            win.ftpErr = "";
    }

    function ftpGet() {
        if (ftpBusy || ftpWaiting || ftpGetting) return;
        ftpGetting = true;
        var gen = ApiGen.getToken("ftp");
        var x = new XMLHttpRequest();
        x.timeout = 8000;   // a lost reply must not stop later status refreshes
        x.onreadystatechange = function () {
            if (x.readyState !== XMLHttpRequest.DONE) return;
            ftpGetting = false;
            if (!ApiGen.getFresh("ftp", gen)) return;
            if (x.status !== 200) { win.ftpErr = "无法连接本机服务"; return; }
            var j;
            try { j = JSON.parse(x.responseText); } catch (e) { win.ftpErr = "响应格式错误"; return; }
            ftpApply(j);
        };
        x.open("GET", "http://127.0.0.1:18080/api/ftp?token=" + T.TOK +
               "&t=" + Date.now(), true);
        x.send();
    }

    function ftpToggle() {
        if (ftpBusy || ftpWaiting) return;
        ftpBusy = true;
        var guard = ApiGen.startPost("ftp");
        ftpErr = "";
        var act = ftpRunning ? "stop" : "start";
        var x = new XMLHttpRequest();
        // Same ceiling as shuffleToggle: a reply that never arrives must not keep
        // ftpBusy set, or the row ignores the tap meant to stop it.
        x.timeout = 25000;
        x.ontimeout = function () {
            ftpBusy = false;
            if (!guard.finish()) return;
            win.ftpErr = "控制口 25 秒未响应，服务可能已启动，再点一次即可确认";
            setStatus("状态：" + win.ftpErr, "busy");
        };
        x.onreadystatechange = function () {
            if (x.readyState !== XMLHttpRequest.DONE) return;
            ftpBusy = false;
            if (!guard.finish()) return;
            if (x.status === 0) return;   // ontimeout above already said why
            if (x.status !== 200) { win.ftpErr = "操作失败 HTTP " + x.status; return; }
            var j;
            try { j = JSON.parse(x.responseText); } catch (e) { win.ftpErr = "响应格式错误"; return; }
            if (!ApiGen.stateSchema(j)) { win.ftpErr = "响应格式错误"; return; }
            if (!j.ok && act === "start" &&
                (j.error === "no_lan_ip" || j.error === "bad_host")) {
                win.ftpTries = win.ftpTries + 1;
                var fdt = j.detail || "";
                if (win.ftpTries <= 10) {
                    win.ftpWaiting = true;
                    win.ftpErr = "网络未就绪（" + win.whyText(fdt) + "），正在等待 WiFi…（" + win.ftpTries + "/10）";
                    ftpRetry.restart();
                    return;
                }
                win.ftpTries = 0;
                win.ftpErr = "WiFi 未启动（" + win.whyText(fdt) + "）：请先进入「E1 原生系统」联网后再回启动器";
                return;
            }
            if (j.ok) { win.ftpTries = 0; win.ftpWaiting = false; }
            ftpApply(j);
        };
        x.open("POST", "http://127.0.0.1:18080/api/ftp?csrf=" + T.TOK, true);
        x.setRequestHeader("Content-Type", "application/x-www-form-urlencoded");
        x.send("action=" + act);
    }

    function readerErrText(c) {
        var m = {
            no_server: "设备缺少阅读服务程序",
            bind_failed: "ReaderServer 启动失败，请重试",
            ports_busy: "端口 18095 被占用",
            leftover_stuck: "旧阅读服务进程无法清理",
            no_lan_ip: "网络未就绪：没有局域网地址",
            bad_host: "没有可用的局域网地址",
            bad_root: "书库目录不可用",
            stop_failed: "停止失败，请重试",
            reader_failed: "ReaderServer 操作失败",
            bad_csrf: "页面会话已过期",
            bad_token: "页面会话已过期"
        };
        return m[c] || ("ReaderServer 操作失败：" + c);
    }

    function readerApply(j) {
        if (!ApiGen.stateSchema(j)) return;
        if (j.activity !== undefined) win.noteNet(j.activity);
        if (j.running !== undefined) win.readerRunning = !!j.running;
        if (j.host !== undefined) win.readerHost = j.host || "";
        if (j.port !== undefined) win.readerPort = j.port || 0;
        if (j.url !== undefined) win.readerUrl = j.url || "";
        if (j.root !== undefined) win.readerRoot = j.root || "";
        if (j.ok === false && j.error)
            win.readerErr = readerErrText(j.error);
        else if (j.ok !== undefined)
            win.readerErr = "";
    }

    function readerGet() {
        if (readerBusy || readerWaiting || readerGetting) return;
        readerGetting = true;
        var gen = ApiGen.getToken("reader");
        var x = new XMLHttpRequest();
        x.timeout = 8000;   // a lost reply must not stop later status refreshes
        x.onreadystatechange = function () {
            if (x.readyState !== XMLHttpRequest.DONE) return;
            readerGetting = false;
            if (!ApiGen.getFresh("reader", gen)) return;
            if (x.status !== 200) { win.readerErr = "无法连接本机服务"; return; }
            var j;
            try { j = JSON.parse(x.responseText); } catch (e) { win.readerErr = "响应格式错误"; return; }
            readerApply(j);
        };
        x.open("GET", "http://127.0.0.1:18080/api/reader?token=" + T.TOK +
               "&t=" + Date.now(), true);
        x.send();
    }

    function readerToggle() {
        if (readerBusy || readerWaiting) return;
        readerBusy = true;
        var guard = ApiGen.startPost("reader");
        readerErr = "";
        var act = readerRunning ? "stop" : "start";
        var x = new XMLHttpRequest();
        x.timeout = 25000;
        x.ontimeout = function () {
            readerBusy = false;
            if (!guard.finish()) return;
            win.readerErr = "控制口 25 秒未响应，服务可能已启动，再点一次即可确认";
            setStatus("状态：" + win.readerErr, "busy");
        };
        x.onreadystatechange = function () {
            if (x.readyState !== XMLHttpRequest.DONE) return;
            readerBusy = false;
            if (!guard.finish()) return;
            if (x.status === 0) return;   // ontimeout above already said why
            if (x.status !== 200) { win.readerErr = "操作失败 HTTP " + x.status; return; }
            var j;
            try { j = JSON.parse(x.responseText); } catch (e) { win.readerErr = "响应格式错误"; return; }
            if (!ApiGen.stateSchema(j)) { win.readerErr = "响应格式错误"; return; }
            if (!j.ok && act === "start" &&
                (j.error === "no_lan_ip" || j.error === "bad_host")) {
                win.readerTries = win.readerTries + 1;
                var rdt = j.detail || "";
                if (win.readerTries <= 10) {
                    win.readerWaiting = true;
                    win.readerErr = "网络未就绪（" + win.whyText(rdt) + "），正在等待 WiFi…（" + win.readerTries + "/10）";
                    readerRetry.restart();
                    return;
                }
                win.readerTries = 0;
                win.readerErr = "WiFi 未启动（" + win.whyText(rdt) + "）：请先进入「E1 原生系统」联网后再回启动器";
                return;
            }
            if (j.ok) { win.readerTries = 0; win.readerWaiting = false; }
            readerApply(j);
        };
        x.open("POST", "http://127.0.0.1:18080/api/reader?csrf=" + T.TOK, true);
        x.setRequestHeader("Content-Type", "application/x-www-form-urlencoded");
        x.send("action=" + act);
    }

    function webdavApply(j) {
        if (!ApiGen.stateSchema(j)) return;
        if (j.activity !== undefined) win.noteNet(j.activity);
        if (j.running !== undefined) win.webdavRunning = !!j.running;
        if (j.readwrite !== undefined) win.webdavReadwrite = !(j.readwrite === 0 || j.readwrite === false);
        if (j.host !== undefined) win.webdavHost = j.host || "";
        if (j.port !== undefined) win.webdavPort = j.port || 0;
        if (j.url !== undefined) win.webdavUrl = j.url || "";
        if (j.root !== undefined) win.webdavRoot = j.root || "";
        if (j.ok === false && j.error)
            win.webdavErr = webdavErrText(j.error);
        else if (j.ok !== undefined)
            win.webdavErr = "";
    }

    function webdavGet() {
        if (webdavBusy || webdavWaiting || webdavGetting) return;
        webdavGetting = true;
        var gen = ApiGen.getToken("webdav");
        var x = new XMLHttpRequest();
        x.timeout = 8000;   // a lost reply must not stop later status refreshes
        x.onreadystatechange = function () {
            if (x.readyState !== XMLHttpRequest.DONE) return;
            webdavGetting = false;
            if (!ApiGen.getFresh("webdav", gen)) return;
            if (x.status !== 200) { win.webdavErr = "无法连接本机服务"; return; }
            var j;
            try { j = JSON.parse(x.responseText); } catch (e) { win.webdavErr = "响应格式错误"; return; }
            webdavApply(j);
        };
        x.open("GET", "http://127.0.0.1:18080/api/webdav?token=" + T.TOK +
               "&t=" + Date.now(), true);
        x.send();
    }

    function webdavToggle() {
        if (webdavBusy || webdavWaiting) return;
        webdavBusy = true;
        var guard = ApiGen.startPost("webdav");
        webdavErr = "";
        var act = webdavRunning ? "stop" : "start";
        var x = new XMLHttpRequest();
        x.timeout = 25000;
        x.ontimeout = function () {
            webdavBusy = false;
            if (!guard.finish()) return;
            win.webdavErr = "控制口 25 秒未响应，服务可能已启动，再点一次即可确认";
            setStatus("状态：" + win.webdavErr, "busy");
        };
        x.onreadystatechange = function () {
            if (x.readyState !== XMLHttpRequest.DONE) return;
            webdavBusy = false;
            if (!guard.finish()) return;
            if (x.status === 0) return;   // ontimeout above already said why
            if (x.status !== 200) { win.webdavErr = "操作失败 HTTP " + x.status; return; }
            var j;
            try { j = JSON.parse(x.responseText); } catch (e) { win.webdavErr = "响应格式错误"; return; }
            if (!ApiGen.stateSchema(j)) { win.webdavErr = "响应格式错误"; return; }
            if (!j.ok && act === "start" &&
                (j.error === "no_lan_ip" || j.error === "bad_host")) {
                win.webdavTries = win.webdavTries + 1;
                var wdt = j.detail || "";
                if (win.webdavTries <= 10) {
                    win.webdavWaiting = true;
                    win.webdavErr = "网络未就绪（" + win.whyText(wdt) + "），正在等待 WiFi…（" + win.webdavTries + "/10）";
                    webdavRetry.restart();
                    return;
                }
                win.webdavTries = 0;
                win.webdavErr = "WiFi 未启动（" + win.whyText(wdt) + "）：请先进入「E1 原生系统」联网后再回启动器";
                return;
            }
            if (j.ok) { win.webdavTries = 0; win.webdavWaiting = false; }
            webdavApply(j);
        };
        x.open("POST", "http://127.0.0.1:18080/api/webdav?csrf=" + T.TOK, true);
        x.setRequestHeader("Content-Type", "application/x-www-form-urlencoded");
        x.send("action=" + act);
    }

    function shuffleApply(j) {
        if (!ApiGen.stateSchema(j)) return;
        if (j.activity !== undefined) win.noteNet(j.activity);
        if (j.running !== undefined) win.shuffleRunning = !!j.running;
        if (j.host !== undefined) win.shuffleHost = j.host || "";
        if (j.port !== undefined) win.shufflePort = j.port || 0;
        if (j.url !== undefined) win.shuffleUrl = j.url || "";
        if (j.root !== undefined) win.shuffleRoot = j.root || "";
        if (j.ok === false && j.error)
            win.shuffleErr = shuffleErrText(j.error);
        else if (j.ok !== undefined)
            win.shuffleErr = "";
    }

    function shuffleGet() {
        if (shuffleBusy || shuffleWaiting || shuffleGetting) return;
        shuffleGetting = true;
        var gen = ApiGen.getToken("shuffle");
        var x = new XMLHttpRequest();
        // Bounded poll: the flag is only cleared in onreadystatechange, so a
        // request that never completes would stop every later status refresh.
        x.timeout = 8000;
        x.onreadystatechange = function () {
            if (x.readyState !== XMLHttpRequest.DONE) return;
            shuffleGetting = false;
            if (!ApiGen.getFresh("shuffle", gen)) return;
            if (x.status !== 200) return;   // keep the last known state
            var j;
            try { j = JSON.parse(x.responseText); } catch (e) { return; }
            shuffleApply(j);
        };
        x.open("GET", "http://127.0.0.1:18080/api/shuffle?token=" + T.TOK +
               "&t=" + Date.now(), true);
        x.send();
    }

    function radioApply(j) {
        if (!ApiGen.stateSchema(j) || !ApiGen.isPlainObject(j.wifi) || !ApiGen.isPlainObject(j.bt)) return;
        if (j.uptime !== undefined) win.noteUptime(j.uptime);
        if (j.wifi.state !== undefined) win.wifiState = j.wifi.state;
        if (j.wifi.ssid !== undefined) win.wifiSsid = j.wifi.ssid;
        if (j.wifi.ip !== undefined) win.wifiIp = j.wifi.ip;
        if (j.bt.state !== undefined) win.btState = j.bt.state;
        if (j.bt.name !== undefined) win.btName = j.bt.name;
    }

    // Loopback request: deliberately NOT fed into noteNet(), so looking at
    // the flags never keeps the launcher alive by itself.  The 4 s timeout
    // keeps a hung inetd from freezing the poll flag forever.
    function radioGet() {
        if (win.radioGetting) return;
        win.radioGetting = true;
        var gen = ApiGen.getToken("radio");
        var x = new XMLHttpRequest();
        x.timeout = 4000;
        x.ontimeout = function () { win.radioGetting = false; };
        x.onreadystatechange = function () {
            if (x.readyState !== XMLHttpRequest.DONE) return;
            win.radioGetting = false;
            if (!ApiGen.getFresh("radio", gen)) return;
            if (x.status !== 200) return;      // keep the last known state
            var j;
            try { j = JSON.parse(x.responseText); } catch (e) { return; }
            radioApply(j);
        };
        x.open("GET", "http://127.0.0.1:18080/api/radio?token=" + T.TOK +
               "&t=" + Date.now(), true);
        x.send();
    }

    function radioStateLabel(kind) {
        var st = (kind === "wifi") ? win.wifiState : win.btState;
        if (kind === "wifi") {
            if (st === "connected") return "WiFi 已连接：" + (win.wifiSsid || win.wifiIp || "已获取地址");
            if (st === "ready") return "WiFi 已启用，未联网";
            if (st === "absent") return "没有 wlan0";
            if (st === "error") return "WiFi 状态异常";
            return "WiFi 未启用";
        }
        if (st === "connected") return "蓝牙已连接：" + (win.btName || "设备");
        if (st === "ready") return "蓝牙已启用，未连接";
        if (st === "starting") return "蓝牙正在启动…";
        if (st === "error") return "蓝牙状态异常";
        return "蓝牙未启用";
    }

    function radioTap(kind) {
        win.resetIdle();
        var st = (kind === "wifi") ? win.wifiState : win.btState;
        if (st === "connected" || st === "ready" || st === "starting") {
            setStatus("状态：" + radioStateLabel(kind),
                      st === "connected" ? "ok" : "idle");
            return;
        }
        if (win.radioBusy) return;
        win.radioBusy = true;
        var guard = ApiGen.startPost("radio");
        var prev = st;
        if (kind === "wifi") win.wifiState = "starting";
        else win.btState = "starting";
        setStatus(kind === "wifi" ? "状态：正在启用 WiFi…" : "状态：正在启用蓝牙…",
                  "busy");
        var x = new XMLHttpRequest();
        x.timeout = 15000;
        var done = function (ok) {
            win.radioBusy = false;
            if (!guard.finish()) return;
            if (!ok) {
                if (kind === "wifi") win.wifiState = prev;
                else win.btState = prev;
                setStatus("状态：" + (kind === "wifi" ? "启用 WiFi" : "启用蓝牙") +
                          "失败，请查看设备日志", "err");
            }
        };
        x.ontimeout = function () { done(false); };
        x.onreadystatechange = function () {
            if (x.readyState !== XMLHttpRequest.DONE) return;
            var j = null;
            try { j = JSON.parse(x.responseText); } catch (e) {}
            if (x.status !== 200 || !j || !j.ok) { done(false); return; }
            radioApply(j);
            // The bring-up runs in the background; if the snapshot is still
            // "off", keep the amber "starting" until a later poll decides.
            if (kind === "wifi" && win.wifiState === "off") win.wifiState = "starting";
            if (kind === "bt" && win.btState === "off") win.btState = "starting";
            done(true);
        };
        x.open("POST", "http://127.0.0.1:18080/api/radio?csrf=" + T.TOK, true);
        x.setRequestHeader("Content-Type", "application/x-www-form-urlencoded");
        x.send("action=" + (kind === "wifi" ? "wifi_on" : "bt_on"));
    }

    function shuffleToggle() {
        if (shuffleBusy || shuffleWaiting) return;
        win.navigationEpoch++;
        var requestEpoch = win.navigationEpoch;
        shuffleBusy = true;
        var guard = ApiGen.startPost("shuffle");
        shuffleErr = "";
        var act = shuffleRunning ? "stop" : "start";
        setStatus(act === "start" ? "状态：ShuffleDrummer 启动中…（3–5 秒）"
                                  : "状态：ShuffleDrummer 停止中…", "busy");
        var x = new XMLHttpRequest();
        // Bounded wait.  Without a timeout a hung /api/shuffle keeps shuffleBusy
        // true forever: shuffleLabel stays on '启动中…', shuffleGet() and every
        // later tap return early, and the row can never be stopped -- the exact
        // 2026-12-10 incident, where api.sh's sout=$( sh shufflectl.sh start )
        // substitution never reached EOF because a detached log-cap fork held
        // the pipe.  The server side is fixed; this is the client-side ceiling.
        x.timeout = 25000;
        x.ontimeout = function () {
            shuffleBusy = false;
            if (!guard.finish()) return;
            win.shuffleErr = "控制口 25 秒未响应，服务可能已启动，再点一次即可确认";
            setStatus("状态：" + win.shuffleErr, "busy");
        };
        x.onreadystatechange = function () {
            if (x.readyState !== XMLHttpRequest.DONE) return;
            shuffleBusy = false;
            if (!guard.finish()) return;
            if (x.status === 0) return;   // ontimeout above already said why
            if (x.status !== 200) {
                win.shuffleErr = "操作失败 HTTP " + x.status;
                setStatus("状态：ShuffleDrummer 操作失败（HTTP " + x.status + "）", "err");
                return;
            }
            var j;
            try { j = JSON.parse(x.responseText); } catch (e) {
                win.shuffleErr = "响应格式错误";
                setStatus("状态：ShuffleDrummer 操作失败", "err");
                return;
            }
            if (!ApiGen.stateSchema(j)) { win.shuffleErr = "响应格式错误"; return; }
            if (!j.ok && act === "start" &&
                (j.error === "no_lan_ip" || j.error === "bad_host")) {
                win.shuffleTries = win.shuffleTries + 1;
                var sdt = j.detail || "";
                if (win.shuffleTries <= 10) {
                    win.shuffleWaiting = true;
                    setStatus("网络未就绪（" + win.whyText(sdt) + "），正在等待 WiFi…（" +
                              win.shuffleTries + "/10）", "busy");
                    shuffleRetry.restart();
                    return;
                }
                win.shuffleTries = 0;
                win.shuffleErr = "WiFi 未启动（" + win.whyText(sdt) + "）：请先进入「E1 原生系统」联网后再回启动器";
                setStatus("状态：" + win.shuffleErr, "err");
                return;
            }
            if (j.ok) { win.shuffleTries = 0; win.shuffleWaiting = false; }
            shuffleApply(j);
            if (!j.ok) {
                setStatus("状态：" + win.shuffleErr, "err");
                return;
            }
            if (act === "start" && j.running) {
                if (requestEpoch !== win.navigationEpoch) return;
                splitUrl(j.url || "");
                setStatus("状态：ShuffleDrummer 运行中", "ok");
            } else if (act === "stop") {
                setStatus("状态：ShuffleDrummer 已停止", "idle");
            } else {
                setStatus("状态：ShuffleDrummer 运行中", "ok");
            }
        };
        x.open("POST", "http://127.0.0.1:18080/api/shuffle?csrf=" + T.TOK, true);
        x.setRequestHeader("Content-Type", "application/x-www-form-urlencoded");
        x.send("action=" + act);
    }

    onPageChanged: {
        if (page === 1 && !ftpBusy && !ftpWaiting) ftpGet();
        if (page === 1 && !apBusy && !apGetting) apGet();
        if (page === 1 && !webdavBusy && !webdavWaiting) webdavGet();
        if (page === 1 && !readerBusy && !readerWaiting) readerGet();
        if (page === 0 && !shuffleBusy && !shuffleWaiting) shuffleGet();
        if (page === 0 && !vmpcBusy) vmpcGet();
        if (page === 0 && !padwolfBusy) padwolfGet();
        if (page === 0 && !remoteFmBusy) remoteFmGet();
        if (page === 0 && !driftBusy) driftGet();
    }

    // Poll FTP / Reader / ShuffleDrummer / VMPC / Padwolf status: besides the
    // page state, the replies carry "activity" for the idle timer.  That number
    // is the epoch of the last *user operation* anywhere on the box (LAN drum
    // request, padwolf/vmpc action, drumd state change), never the moment of
    // this poll, so polling itself can never keep the launcher on screen.
    Timer {
        interval: 8000
        repeat: true
        running: win.idleOn
        onTriggered: {
            if (!win.ftpBusy) win.ftpGet()
            if (!win.apBusy) win.apGet()
            if (!win.webdavBusy) win.webdavGet()
            if (!win.readerBusy) win.readerGet()
            if (!win.shuffleBusy) win.shuffleGet()
            if (!win.vmpcBusy) win.vmpcGet()
            if (!win.padwolfBusy) win.padwolfGet()
            if (!win.remoteFmBusy) win.remoteFmGet()
            if (!win.driftBusy) win.driftGet()
            if (!win.driftBusy) win.driftStatusGet()
        }
    }

    // WiFi/Bluetooth flags: independent 3 s poll, cheap read-only snapshot.
    Timer {
        interval: 3000
        repeat: true
        running: win.idleOn
        onTriggered: win.radioGet()
    }

    // WiFi/DHCP may still be coming up when a tool is tapped; retry the queued
    // action instead of dead-ending.  On this unit wlan0 comes up around
    // boot+100 s, so the launcher can be usable long before the address is.
    Timer {
        id: launchRetry
        interval: 4000
        repeat: false
        property string action: ""
        property string mode: ""
        property int tries: 0
        onTriggered: {
            win.netWaiting = false;
            win.post(launchRetry.action, launchRetry.mode, launchRetry.tries);
        }
    }

    Timer {
        id: ftpRetry
        interval: 4000
        repeat: false
        onTriggered: {
            win.ftpWaiting = false;
            win.ftpToggle();
        }
    }

    Timer {
        id: webdavRetry
        interval: 4000
        repeat: false
        onTriggered: {
            win.webdavWaiting = false;
            win.webdavToggle();
        }
    }

    Timer {
        id: readerRetry
        interval: 4000
        repeat: false
        onTriggered: {
            win.readerWaiting = false;
            win.readerToggle();
        }
    }

    Timer {
        id: shuffleRetry
        interval: 4000
        repeat: false
        onTriggered: {
            win.shuffleWaiting = false;
            win.shuffleToggle();
        }
    }

    // Idle countdown: recomputed from the newest touch/key or LAN request,
    // so either kind of use restarts it (and a busy phone never times out).
    Timer {
        id: idleTimer
        interval: 1000
        repeat: true
        running: win.idleOn
        onTriggered: {
            if (win.touchHeld || !win.pageSettled) { win.resetIdle(); return; }
            var now = Math.floor(Date.now() / 1000);
            if (win.lastClock > 0 && (now + 5 < win.lastClock || now - 5 > win.lastClock)) {
                console.log("idle clock jump " + win.lastClock + "->" + now + ": rebuilding baseline");
                win.lastTouch = now;
                if (win.lastNet <= 0 || now - win.lastNet > 10) win.lastNet = 0;
                win.lastClock = now;
                win.idleLeft = win.idleLimit;
                win.idleConfirm = 0;
                radioGet();
                return;
            }
            win.lastClock = now;
            var last = (win.lastTouch > win.lastNet) ? win.lastTouch : win.lastNet;
            if (last > now) last = now;
            var used = now - last;
            win.idleLeft = win.idleLimit - used;
            if (win.idleLeft <= 0) {
                // Give the 3 s radio / 8 s status poll a 2 s confirmation
                // window so a tap or LAN action in flight is not lost.
                win.idleConfirm++;
                if (win.idleConfirm < 2) return;
                console.log("idle " + win.idleLimit + "s reached: returning to native" +
                            " (touch=" + win.lastTouch + " net=" + win.lastNet + " now=" + now + ")")
                win.requestNative("idle")
            } else {
                win.idleConfirm = 0;
            }
        }
    }
    onIdleOnChanged: if (idleOn) resetIdle()
    // Body volume keys are only delivered to an ACTIVE window with keyCatcher
    // focused.  linuxfb starts inactive, so activate at startup and re-assert
    // whenever VMPC starts (the only time the volume keys do anything).
    onActiveChanged: if (!active) volRepeat.stop()
    onVmpcRunningChanged: if (vmpcRunning) { win.requestActivate(); keyCatcher.forceActiveFocus() } else volRepeat.stop()
    Component.onCompleted: { resetIdle(); radioGet(); win.requestActivate() }

    Rectangle {
        id: keyCatcher
        objectName: "keyCatcher"
        anchors.fill: parent
        color: "#0a0e12"
        focus: true
        // E1 body volume keys arrive here via the Qt evdev keyboard plugin
        // (run.sh feeds /dev/input/event3 adc-keys).  Raw Linux codes: 5=vol-up,
        // 6=vol-down; match nativeScanCode OR the Qt key so either mapping works.
        // Only while VMPC is running do they adjust its gain; otherwise they just
        // reset idle exactly as before (no behaviour change, no new listener).
        Keys.onPressed: {
            win.resetIdle()   // any key restarts the idle timer
            var sc = event.nativeScanCode
            var up = (sc === 5 || event.key === Qt.Key_4)
            var dn = (sc === 6 || event.key === Qt.Key_5)
            if (win.vmpcRunning && (up || dn)) {
                event.accepted = true
                console.log("[volkey] sc=" + sc + " key=" + event.key + " dir=" + (up ? 1 : -1))
                if (event.isAutoRepeat) return   // repeat Timer already running
                win.vmpcVolDir = up ? 1 : -1
                win.vmpcVolStep(win.vmpcVolDir)
                volRepeat.restart()
            }
        }
        Keys.onReleased: {
            var sc = event.nativeScanCode
            if (sc === 5 || sc === 6 || event.key === Qt.Key_4 || event.key === Qt.Key_5)
                volRepeat.stop()
        }
        Timer {
            id: volRepeat
            interval: 180      // long-press continuous: ~5 steps/sec
            repeat: true
            onTriggered: win.vmpcVolStep(win.vmpcVolDir)
        }
        onActiveFocusChanged: if (!activeFocus) volRepeat.stop()
        Component.onCompleted: forceActiveFocus()
    }

    // ---------- pages 1 and 2 ----------
    // The FTP page is laid out to the LEFT of the home page so the gesture
    // matches the requested wording: swipe RIGHT on 启动器 to enter FTP,
    // swipe LEFT on FTP to return home.
    Flickable {
        id: fl
        objectName: "pageFlickable"
        x: 0; y: 0; width: 320; height: 320
        contentWidth: 640; contentHeight: 320
        flickableDirection: Flickable.HorizontalFlick
        boundsBehavior: Flickable.StopAtBounds
        property real startCX: 0
        Component.onCompleted: contentX = 320   // start on the home page

        onMovementStarted: {
            snapAnim.stop()
            startCX = contentX
            win.resetIdle()
        }
        onMovementEnded: {
            // Only displacement decides the page: Flickable has already
            // applied inertia here, so a deliberate swipe always crosses the
            // threshold and a tap never does.  Avoids velocity sign bets.
            var d = contentX - startCX;
            var t = win.page;
            if (d < -48) t = 1;        // dragged right -> FTP page
            else if (d > 48) t = 0;     // dragged left  -> home
            win.page = t;
            snapAnim.to = (t === 0) ? 320 : 0;
            snapAnim.restart();
        }

        NumberAnimation {
            id: snapAnim
            target: fl
            property: "contentX"
            duration: 160
            easing.type: Easing.OutCubic
            onStopped: console.log("[nav] page=" + win.page + " offset=" + Math.round(fl.contentX))
        }

        HomePage {
            x: 320; y: 0
            actionsEnabled: win.page === 0 && win.pageSettled && Math.abs(fl.contentX - 320) < 1
            onContact: win.noteContact(down)
            idleOn: win.idleOn
            idleText: win.idleText()
            drumStatus: win.drumStatus()
            drumColor: win.drumStatusColor()
            drumAddr: win.drumAddr()
            drumAddrColor: win.drumAddrColor()
            shuffleStatus: win.shuffleLabel()
            shuffleColor: win.shuffleColor()
            shuffleAddr: win.shuffleAddr()
            shuffleAddrColor: win.shuffleAddrColor()
            vmpcStatus: win.vmpcLabel()
            vmpcColor: win.vmpcColor()
            vmpcAddr: win.vmpcAddr()
            vmpcAddrColor: win.vmpcAddrColor()
            padwolfStatus: win.padwolfLabel()
            padwolfColor: win.padwolfColor()
            padwolfAddr: win.padwolfAddr()
            padwolfAddrColor: win.padwolfAddrColor()
            onDrumClicked: win.drumToggle()
            onShuffleClicked: { win.resetIdle(); win.shuffleToggle() }
            onVmpcClicked: { win.resetIdle(); win.vmpcToggle() }
            onPadwolfClicked: { win.resetIdle(); win.padwolfToggle() }
            onRemoteFmClicked: win.remoteFmToggle()
            onDriftClicked: {
                win.resetIdle();
                win.driftStatusGet();   // refresh current preset immediately
                win.driftMenuOpen = true;
            }
            remoteFmStatus: win.remoteFmLabel()
            remoteFmColor: win.remoteFmColor()
            remoteFmAddr: win.remoteFmAddr()
            remoteFmAddrColor: win.addrColorFromStatus(win.remoteFmColor())
            driftStatus: win.driftLabel()
            driftColor: win.driftColor()
            driftAddr: win.driftAddr()
            driftAddrColor: win.addrColorFromStatus(win.driftColor())
            onActivity: win.resetIdle()
        }

        ToolsPage {
            id: toolsPage
            onConfirmOpenChanged: if (confirmOpen) volRepeat.stop()
            x: 0; y: 0
            actionsEnabled: win.page === 1 && win.pageSettled && Math.abs(fl.contentX) < 1
            onContact: win.noteContact(down)
            toolsModel: toolModel
            titleText: win.toolsTitle
            statusFor: function(k) { return win.toolStatus(k) }
            colorFor: function(k) { return win.toolStatusColor(k) }
            addrFor: function(k) { return win.toolAddr(k) }
            addrColorFor: function(k) { return win.toolAddrColor(k) }
            activeFor: function(k) { return win.toolActive(k) }
            dimFor: function(k) { return win.toolDim(k) }
            errorText: win.ftpErr !== "" ? win.ftpErr : (win.apErr !== "" ? win.apErr : win.webdavErr)
            idleText: win.idleText()
            onToolActivated: win.toolDo(key)
            onNativeClicked: win.requestNative("button")
            onActivity: win.resetIdle()
        }
    }

    SwipePreview {
        z: 6
        moving: fl.moving
        offset: fl.contentX
    }

    // ---------- page dots ----------
    Item {
        z: 5
        width: 320; height: 320
        Rectangle {
            x: 151; y: 313; width: 6; height: 6; radius: 3
            color: fl.contentX < 160 ? "#35e07a" : "#2a3b4c"
        }
        Rectangle {
            x: 163; y: 313; width: 6; height: 6; radius: 3
            color: fl.contentX >= 160 ? "#35e07a" : "#2a3b4c"
        }
    }

    // ---------- WiFi / Bluetooth flags (fixed overlay, both pages) ----------
    // Kept outside the Flickable so it never slides with the pages and sits
    // above the page content.  The header band of both pages is empty in the
    // top-right corner at 320x320.
    RadioIcons {
        z: 4
        anchors.right: parent.right
        anchors.top: parent.top
        anchors.rightMargin: 2
        anchors.topMargin: 2
        wifiState: win.wifiState
        btState: win.btState
        onTapped: win.radioTap(kind)
        onActivity: win.resetIdle()
        onContact: win.noteContact(down)
    }

    // Drift preset submenu overlay (58 px rows, scrollable, "Preset" header).
    DriftPresetsPage {
        id: driftPresets
        objectName: "driftPresets"
        visible: win.driftMenuOpen
        z: 5
        actionsEnabled: win.driftMenuOpen
        selectedPreset: win.driftActivePreset
        onContact: win.noteContact(down)
        onActivity: win.resetIdle()
        onBack: { win.resetIdle(); win.driftMenuOpen = false; }
        onPresetPicked: win.driftPlayPreset(name)
        onCloseDrift: {
            win.driftMenuOpen = false;
            if (win.driftRunning) win.driftToggle();
            else win.resetIdle();
        }
    }
}
