import QtQuick 2.9
import QtQuick.Window 2.2
import "token.js" as T

// E1 320x320 launcher.
//   page 1 - 启动器: [Drummer][Picoloop] / [E1 原生系统] / hint + status
//   page 2 - FTP:    start/stop anonymous read-write LAN FTP
//   qr     - full-width QR for the current short-lived LAN URL
// Swipe right on 启动器 to enter FTP; swipe left on FTP to return.  The page
// order in the Flickable is therefore FTP (x=0) then home (x=320), and the
// initial contentX is 320.  The QR view is opened by a successful launch and
// leaves with 返回.
Window {
    id: win
    width: 320
    height: 320
    visible: true
    color: "#0a0e12"
    flags: Qt.FramelessWindowHint

    property int page: 0              // 0 = 启动器, 1 = FTP (inside the Flickable)
    property string view: "main"      // main | qr
    property string mode: ""          // drum | synth
    property string status: "状态：就绪"
    property string statusKind: "idle" // idle | busy | ok | err
    property string urlHost: ""
    property string urlPath: ""
    property double tokenExp: 0
    property string qrBits: ""
    property int qrSize: 0
    property bool busy: false

    // ---- idle auto-return to native ----
    // 300 s with no touch/key on the home page returns to the native UI via
    // Qt.exit(42) (same one-shot semantics as the button).  The limit can be
    // shortened for tests through token.js (IDLE, written by run.sh from
    // E1_LAUNCHER_IDLE).  Counting is suppressed while anything is in use:
    // engine starting/running, FTP running, QR page open, or a launch busy.
    property int idleLimit: (typeof T.IDLE === "number" && T.IDLE > 0) ? T.IDLE : 300
    property int idleLeft: 300
    property bool idleOn: view === "main" && page === 0 && !busy && !netWaiting && !ftpRunning && mode === ""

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
    // The launcher is on screen long before wlan0 is up after a boot
    // (~90 s here), so a tap can precede the address.  Rather than dead-end
    // with "no LAN address", wait and retry; the action runs by itself as
    // soon as an address appears.
    property bool netWaiting: false
    property int netTries: 0
    property bool ftpWaiting: false
    property int ftpTries: 0

    // Page-2 title comes from run.sh (E1_LAUNCHER_TOOLS), so renaming the page
    // never needs a QML change.  T.TOOLS_TITLE is absent on older token.js.
    property string toolsTitle: (typeof T.TOOLS_TITLE === "string" && T.TOOLS_TITLE !== "")
                                ? T.TOOLS_TITLE : "工具"

    // One entry per launchable function.  Adding a function = append a
    // ListElement + a case in toolDo(); the page layout does not change.
    ListModel {
        id: toolModel
        ListElement { toolKey: "ftp"; toolName: "FTP" }
    }

    function errText(c) {
        var m = {
            busy: "另一个启动操作正在进行，请稍后重试",
            drum_start_failed: "鼓机启动失败，请查看设备日志",
            synth_start_failed: "PicoLoop 启动失败，请查看设备日志",
            bad_mode: "参数错误", bad_action: "参数错误",
            no_engine: "当前没有运行中的引擎",
            no_lan_ip: "网络未就绪：WiFi 还没拿到地址",
            token_expired: "链接已过期，请重新生成",
            bad_csrf: "页面会话已过期", bad_token: "未授权"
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

    // Per-tool presentation, keyed by toolKey.  Unknown keys fall back to
    // inert defaults so a new entry cannot break the page.
    // One row = one line: name on the left, state on the right, nothing else
    // (small print is unreadable on the 320 px panel).
    function toolStatus(k) {
        if (k === "ftp") {
            if (win.ftpWaiting) return "等待网络…";
            if (win.ftpBusy) return win.ftpRunning ? "停止中…" : "启动中…";
            if (win.ftpRunning) return win.ftpPort > 0 ? ("运行中 " + win.ftpPort) : "运行中";
            return "未启动";
        }
        return "";
    }
    function toolStatusColor(k) {
        if (k === "ftp" && win.ftpWaiting) return "#fbbf24";
        if (k === "ftp" && win.ftpBusy) return "#fbbf24";
        if (k === "ftp" && win.ftpRunning) return "#35e07a";
        return "#8fa3b5";
    }
    function toolDo(k) {
        if (k === "ftp") win.ftpToggle();
    }

    function setStatus(s, kind) {
        win.status = s;
        win.statusKind = kind;
    }

    function resetIdle() {
        win.idleLeft = win.idleLimit;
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

    function post(action, m, tries) {
        if (busy || netWaiting) return;
        busy = true;
        if (action === "refresh")
            setStatus("状态：正在重新生成链接…", "busy");
        else
            setStatus(m === "drum" ? "状态：鼓机启动中…（3–5 秒）"
                                   : "状态：PicoLoop 启动中…（3–5 秒）", "busy");
        var x = new XMLHttpRequest();
        x.onreadystatechange = function () {
            if (x.readyState !== XMLHttpRequest.DONE) return;
            busy = false;
            if (x.status === 503) {
                var tn = tries || 0;
                var je = null;
                try { je = JSON.parse(x.responseText); } catch (et) {}
                if (je && je.error && je.error !== "no_lan_ip") {
                    setStatus(errText(je.error), "err");
                    return;
                }
                var dt = (je && je.detail) || "";
                if (tn < 10) {
                    win.netTries = tn + 1;
                    win.netWaiting = true;
                    setStatus("网络未就绪（" + win.whyText(dt) + "），正在等待 WiFi…（" + win.netTries + "/10）", "busy");
                    launchRetry.action = action;
                    launchRetry.mode = m;
                    launchRetry.tries = win.netTries;
                    launchRetry.restart();
                    return;
                }
                setStatus("WiFi 未启动（" + win.whyText(dt) + "）：请先进入「E1 原生系统」联网后再回启动器", "err");
                return;
            }
            if (x.status !== 200) {
                setStatus("失败 HTTP " + x.status, "err");
                return;
            }
            var j;
            try { j = JSON.parse(x.responseText); } catch (e) { setStatus("响应格式错误", "err"); return; }
            if (!j.ok) { setStatus(errText(j.error), "err"); return; }
            win.netWaiting = false;
            win.netTries = 0;
            win.mode = j.mode;
            splitUrl(j.url || "");
            win.tokenExp = j.exp || 0;
            setStatus(j.mode === "drum" ? "状态：鼓机运行中" : "状态：PicoLoop 运行中", "ok");
            win.view = "qr";
            win.qrBits = "";
            win.qrSize = 0;
            loadQr(j.mode, false);
        };
        var u = "http://127.0.0.1:18080/api/launch?csrf=" + T.TOK;
        x.open("POST", u, true);
        x.setRequestHeader("Content-Type", "application/x-www-form-urlencoded");
        x.send("action=" + action + (m ? ("&mode=" + m) : ""));
    }

    function loadQr(m, retried) {
        var x = new XMLHttpRequest();
        x.onreadystatechange = function () {
            if (x.readyState !== XMLHttpRequest.DONE) return;
            if (x.status === 409) {
                // token.drum expired while the page sat open: mint a new one
                // through the csrf-protected launcher API and retry once.
                if (!retried) {
                    setStatus("链接已过期，正在重新生成…", "busy");
                    post("refresh", m);
                } else {
                    setStatus("链接已过期，请点「刷新」", "err");
                }
                return;
            }
            if (x.status !== 200) {
                setStatus("二维码生成失败（HTTP " + x.status + "）", "err");
                return;
            }
            var a = x.responseText.split(/\s+/);
            if (a.length < 3 || a[0] !== "P1") { setStatus("二维码格式错误", "err"); return; }
            var n = parseInt(a[1], 10);
            if (!(n > 0 && n < 200)) { setStatus("二维码尺寸异常", "err"); return; }
            win.qrSize = n;
            win.qrBits = a.slice(3).join("");
            qrCanvas.requestPaint();
        };
        x.open("GET", "http://127.0.0.1:18080/api/launch/qr?mode=" + m +
               "&token=" + T.TOK + "&t=" + Date.now(), true);
        x.send();
    }

    function ftpApply(j) {
        win.ftpRunning = !!j.running;
        win.ftpReadwrite = !(j.readwrite === 0 || j.readwrite === false);
        win.ftpHost = j.host || "";
        win.ftpPort = j.port || 0;
        win.ftpUrl = j.url || "";
        win.ftpRoot = j.root || "";
        if (!j.ok && j.error)
            win.ftpErr = ftpErrText(j.error);
        else
            win.ftpErr = "";
    }

    function ftpGet() {
        if (ftpBusy || ftpWaiting || ftpGetting) return;
        ftpGetting = true;
        var x = new XMLHttpRequest();
        x.onreadystatechange = function () {
            if (x.readyState !== XMLHttpRequest.DONE) return;
            ftpGetting = false;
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
        ftpErr = "";
        var act = ftpRunning ? "stop" : "start";
        var x = new XMLHttpRequest();
        x.onreadystatechange = function () {
            if (x.readyState !== XMLHttpRequest.DONE) return;
            ftpBusy = false;
            if (x.status !== 200) { win.ftpErr = "操作失败 HTTP " + x.status; return; }
            var j;
            try { j = JSON.parse(x.responseText); } catch (e) { win.ftpErr = "响应格式错误"; return; }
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

    onPageChanged: {
        if (page === 1 && view === "main" && !ftpBusy && !ftpWaiting)
            ftpGet();
    }

    // Renew shortly before the 30 min token expires so a code left on screen
    // stays scannable (the token in the URL is the credential).
    Timer {
        interval: 30000
        repeat: true
        running: win.view === "qr" && win.tokenExp > 0
        onTriggered: {
            var now = Math.floor(Date.now() / 1000);
            if (!win.busy && now >= win.tokenExp - 90)
                win.post("refresh", win.mode);
        }
    }

    // Poll the FTP status on both main pages: the idle timer must know a
    // transfer is in progress even after swiping back to home.
    Timer {
        interval: 8000
        repeat: true
        running: win.view === "main"
        onTriggered: if (!win.ftpBusy) win.ftpGet()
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

    // Idle countdown: runs only on an untouched home page with nothing in use.
    Timer {
        id: idleTimer
        interval: 1000
        repeat: true
        running: win.idleOn
        onTriggered: {
            if (win.idleLeft > 0) win.idleLeft -= 1
            // Final freshness check just before the exit decision.
            if (win.idleLeft === 2 && !win.ftpBusy) win.ftpGet()
            if (win.idleLeft <= 0) {
                console.log("idle " + win.idleLimit + "s reached: returning to native")
                Qt.exit(42)
            }
        }
    }
    onIdleOnChanged: if (idleOn) resetIdle()
    Component.onCompleted: idleLeft = idleLimit

    Rectangle {
        anchors.fill: parent
        color: "#0a0e12"
        focus: true
        Keys.onPressed: win.resetIdle()   // any key restarts the idle timer
    }

    // ---------- pages 1 and 2 ----------
    // The FTP page is laid out to the LEFT of the home page so the gesture
    // matches the requested wording: swipe RIGHT on 启动器 to enter FTP,
    // swipe LEFT on FTP to return home.
    Flickable {
        id: fl
        x: 0; y: 0; width: 320; height: 320
        contentWidth: 640; contentHeight: 320
        flickableDirection: Flickable.HorizontalFlick
        boundsBehavior: Flickable.StopAtBounds
        interactive: win.view === "main"
        visible: win.view === "main"
        property real startCX: 0
        Component.onCompleted: contentX = 320   // start on the home page

        onMovementStarted: {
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
        }

        // ---------- page 1: 启动器 (content x=320) ----------
        Item {
            x: 320; y: 0; width: 320; height: 320

            // Taps on empty space still count as activity.
            MouseArea {
                anchors.fill: parent
                z: -1
                onClicked: win.resetIdle()
            }

            Text {
                id: title
                anchors.top: parent.top
                anchors.topMargin: 12
                anchors.horizontalCenter: parent.horizontalCenter
                text: "启动器"
                color: "#e6f0f6"
                font.pixelSize: 20
                font.bold: true
            }

            Row {
                id: row1
                anchors.top: title.bottom
                anchors.topMargin: 14
                anchors.horizontalCenter: parent.horizontalCenter
                spacing: 12

                Rectangle {
                    width: 142; height: 92; radius: 8
                    color: maD.pressed ? "#1d2a36" : "#12181f"
                    border.width: 2
                    border.color: "#35e07a"
                    Text {
                        anchors.centerIn: parent
                        text: "Drummer"
                        color: "#35e07a"
                        font.pixelSize: 22
                        font.bold: true
                    }
                    MouseArea {
                        id: maD
                        anchors.fill: parent
                        onClicked: { win.resetIdle(); win.post("start", "drum") }
                    }
                }

                Rectangle {
                    width: 142; height: 92; radius: 8
                    color: maS.pressed ? "#1d2a36" : "#12181f"
                    border.width: 2
                    border.color: "#00e5ff"
                    Text {
                        anchors.centerIn: parent
                        text: "Picoloop"
                        color: "#00e5ff"
                        font.pixelSize: 19
                        font.bold: true
                    }
                    MouseArea {
                        id: maS
                        anchors.fill: parent
                        onClicked: { win.resetIdle(); win.post("start", "synth") }
                    }
                }
            }

            Rectangle {
                id: bNative
                anchors.top: row1.bottom
                anchors.topMargin: 14
                anchors.horizontalCenter: parent.horizontalCenter
                width: 296; height: 62; radius: 8
                color: maN.pressed ? "#1d2a36" : "#0d1319"
                border.width: 1; border.color: "#2a3b4c"
                Text {
                    anchors.centerIn: parent
                    text: "E1 原生系统"
                    color: "#c9d6e2"
                    font.pixelSize: 17
                }
                MouseArea {
                    id: maN
                    anchors.fill: parent
                    onClicked: Qt.exit(42)   // native for the rest of this boot
                }
            }

            Column {
                anchors.top: bNative.bottom
                anchors.topMargin: 16
                anchors.horizontalCenter: parent.horizontalCenter
                width: 296
                spacing: 6

                Text {
                    width: parent.width
                    horizontalAlignment: Text.AlignHCenter
                    text: win.status
                    color: win.statusKind === "ok" ? "#35e07a"
                         : win.statusKind === "err" ? "#ff8888"
                         : win.statusKind === "busy" ? "#fbbf24"
                         : "#8fa3b5"
                    font.pixelSize: 13
                    font.bold: win.statusKind === "ok"
                }
                Text {
                    width: parent.width
                    horizontalAlignment: Text.AlignHCenter
                    wrapMode: Text.Wrap
                    text: "启动约需 3–5 秒 · 切换引擎会先停止当前引擎"
                    color: "#5c7484"
                    font.pixelSize: 10
                }

                Text {
                    width: parent.width
                    horizontalAlignment: Text.AlignHCenter
                    visible: win.idleOn
                    text: win.idleText()
                    color: "#46606f"
                    font.pixelSize: 9
                }
            }
        }

        // ---------- page 2: launch tools (content x=0) ----------
        // Title is configurable (run.sh -> T.TOOLS_TITLE).  Every function is
        // one row from toolModel; adding a row never reflows the layout.
        Item {
            x: 0; y: 0; width: 320; height: 320

            Text {
                anchors.top: parent.top
                anchors.topMargin: 8
                anchors.horizontalCenter: parent.horizontalCenter
                text: win.toolsTitle
                color: "#00e5ff"
                font.pixelSize: 20
                font.bold: true
            }

            Text {
                anchors.top: parent.top
                anchors.topMargin: 36
                anchors.horizontalCenter: parent.horizontalCenter
                text: "点一项即可启动 / 停止"
                color: "#5c7484"
                font.pixelSize: 9
            }

            ListView {
                x: 12; y: 52
                width: 296; height: 222
                clip: true
                spacing: 8
                model: toolModel
                delegate: Rectangle {
                    id: toolRow
                    width: 296; height: 58; radius: 8
                    color: rowMa.pressed ? "#1d2a36" : "#12181f"
                    border.width: 1
                    border.color: (model.toolKey === "ftp" && win.ftpRunning)
                                  ? "#2e5d43" : "#22303d"
                    opacity: (model.toolKey === "ftp" && win.ftpBusy) ? 0.6 : 1

                    // Whole row toggles the function; no separate button text.
                    MouseArea {
                        id: rowMa
                        anchors.fill: parent
                        onClicked: win.toolDo(model.toolKey)
                    }

                    Text {
                        anchors.left: parent.left
                        anchors.leftMargin: 16
                        anchors.verticalCenter: parent.verticalCenter
                        text: model.toolName
                        color: "#e6f0f6"
                        font.pixelSize: 22
                        font.bold: true
                    }
                    Text {
                        anchors.right: parent.right
                        anchors.rightMargin: 16
                        anchors.verticalCenter: parent.verticalCenter
                        horizontalAlignment: Text.AlignRight
                        text: win.toolStatus(model.toolKey)
                        color: win.toolStatusColor(model.toolKey)
                        font.pixelSize: 20
                        font.bold: true
                    }
                }
            }

            Text {
                anchors.top: parent.top
                anchors.topMargin: 280
                anchors.horizontalCenter: parent.horizontalCenter
                width: 296
                horizontalAlignment: Text.AlignHCenter
                wrapMode: Text.Wrap
                visible: win.ftpErr !== ""
                text: win.ftpErr
                color: "#ff8888"
                font.pixelSize: 10
            }

            Text {
                anchors.bottom: parent.bottom
                anchors.bottomMargin: 10
                anchors.horizontalCenter: parent.horizontalCenter
                text: "左滑返回主页"
                color: "#5c7484"
                font.pixelSize: 10
            }
        }
    }

    // ---------- page dots ----------
    Item {
        z: 5
        visible: win.view === "main"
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

    // ---------- QR view ----------
    Item {
        z: 10
        anchors.fill: parent
        visible: win.view === "qr"

        Rectangle {
            anchors.fill: parent
            color: "#0a0e12"
        }

        Rectangle {
            x: 8; y: 2; width: 62; height: 26; radius: 4
            color: maB.pressed ? "#1d2a36" : "#0d1319"
            border.width: 1; border.color: "#2a3b4c"
            Text {
                anchors.centerIn: parent
                text: "返回"
                color: "#e6f0f6"
                font.pixelSize: 12
            }
            MouseArea {
                id: maB
                anchors.fill: parent
                onClicked: {
                    win.view = "main";
                    win.page = 0;
                    fl.contentX = 320;
                }
            }
        }

        Text {
            anchors.top: parent.top
            anchors.topMargin: 7
            anchors.horizontalCenter: parent.horizontalCenter
            width: 180
            horizontalAlignment: Text.AlignHCenter
            text: "扫码打开 " + (win.mode === "drum" ? "鼓机" : "PicoLoop")
            color: "#35e07a"
            font.pixelSize: 12
        }

        Rectangle {
            x: 320 - 8 - 62; y: 2; width: 62; height: 26; radius: 4
            color: maR.pressed ? "#1d2a36" : "#0d1319"
            border.width: 1; border.color: "#2a3b4c"
            Text {
                anchors.centerIn: parent
                text: "刷新"
                color: "#e6f0f6"
                font.pixelSize: 12
            }
            MouseArea {
                id: maR
                anchors.fill: parent
                onClicked: win.post("refresh", win.mode)
            }
        }

        // QR plate: exactly the PBM bitmap (code + its quiet zone).  The
        // server now renders a 1-module quiet zone, so 288 px leaves ~9 px
        // modules on a 320 screen - visibly larger than the old 4-module
        // border at 256 px, and the white margin is minimal.
        Canvas {
            id: qrCanvas
            width: 288; height: 288
            anchors.top: parent.top
            anchors.topMargin: 30
            anchors.horizontalCenter: parent.horizontalCenter
            onPaint: {
                var g = getContext("2d");
                g.fillStyle = "#0a0e12";
                g.fillRect(0, 0, width, height);
                if (win.qrSize <= 0) return;
                var n = win.qrSize;
                var cell = Math.floor(Math.min(width, height) / n);
                if (cell < 1) return;
                var off = Math.floor((width - cell * n) / 2);
                // Plate == the PBM itself (code + its 1-module quiet zone);
                // pure white gives the scanner the cleanest edge.
                g.fillStyle = "#ffffff";
                g.fillRect(off, off, cell * n, cell * n);
                g.fillStyle = "#000000";
                for (var i = 0; i < n * n; i++) {
                    if (win.qrBits.charAt(i) === "1")
                        g.fillRect(off + (i % n) * cell, off + Math.floor(i / n) * cell, cell, cell);
                }
            }
        }
    }
}
