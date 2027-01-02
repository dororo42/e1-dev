import QtQuick 2.9
import QtTest 1.1
import "qml/pages"

Item {
    width: 320; height: 320
    ToolsPage {
        id: tools
        visible: false
        onNativeClicked: tests.nativeCount++
    }
    TestCase {
        id: tests
        name: "LauncherSwipe"
        when: windowShown
        property int nativeCount: 0
        property var app: null
        function init() { nativeCount = 0; tools.actionsEnabled = true }
        function cleanup() {
            tools.visible = false
            if (app) {
                app.idleOn = false
                tryCompare(app, "ftpGetting", false, 5000)
                tryCompare(app, "webdavGetting", false, 5000)
                tryCompare(app, "shuffleGetting", false, 5000)
                tryCompare(app, "vmpcGetting", false, 5000)
            tryCompare(app, "padwolfGetting", false, 5000)
                tryCompare(app, "radioGetting", false, 5000)
                app.destroy(); app = null; wait(50)
            }
        }
        function test_native_tap() {
            tools.visible = true
            mouseClick(tools, 160, 80)
            compare(nativeCount, 1)
        }
        function test_native_drag_not_tap() {
            tools.visible = true
            mousePress(tools, 160, 80)
            mouseMove(tools, 140, 80, 30)
            mouseMove(tools, 160, 80, 30)
            mouseRelease(tools, 160, 80)
            compare(nativeCount, 0, "an out-and-back drag must not request native")
        }
        function test_native_vertical_excursion() {
            tools.visible = true
            mousePress(tools, 160, 80)
            mouseMove(tools, 160, 200, 30)
            mouseMove(tools, 160, 80, 30)
            mouseRelease(tools, 160, 80)
            compare(nativeCount, 0)
        }
        function test_settling_rejects_click() {
            tools.visible = true
            tools.actionsEnabled = false
            mousePress(tools, 160, 80)
            tools.actionsEnabled = true
            mouseRelease(tools, 160, 80)
            compare(nativeCount, 0, "press begun during settling stays rejected")
            mouseClick(tools, 160, 80)
            compare(nativeCount, 1)
        }
        function createApp() {
            var c = Qt.createComponent("qml/main.qml")
            compare(c.status, Component.Ready, c.errorString())
            app = c.createObject(null, { idleOn: false })
            verify(app !== null)
            wait(400)
        }
        function test_idle_press_crosses_deadline() {
            createApp()
            app.idleLimit = 1
            app.idleOn = true
            mousePress(app.contentItem, 160, 260)
            app.lastTouch = Math.floor(Date.now() / 1000) - 10
            verify(app.touchHeld)
            wait(1700)
            compare(app.exitRequested, false)
            compare(app.idleLeft, 1)
            mouseRelease(app.contentItem, 160, 260)
            compare(app.touchHeld, false)
            compare(app.idleLeft, 1)
            app.idleOn = false
        }
        function test_overlay_press_crosses_deadline_data() {
            return [
                { tag: "radio-bt", x: 287, y: 12 },
                { tag: "radio-wifi", x: 309, y: 12 }
            ]
        }
        function test_overlay_press_crosses_deadline(data) {
            createApp()
            app.idleLimit = 1
            app.idleOn = true
            mousePress(app.contentItem, data.x, data.y)
            var held = app.touchHeld
            if (!held) {
                // Release safely even on the red test; no click/API action.
                mouseMove(app.contentItem, 10, 300, 30)
                mouseRelease(app.contentItem, 10, 300)
                app.idleOn = false
                verify(held, "overlay press must report active contact")
            }
            app.lastTouch = Math.floor(Date.now() / 1000) - 10
            wait(1700)
            compare(app.exitRequested, false)
            compare(app.idleLeft, 1)
            mouseMove(app.contentItem, data.x, data.y + 35, 30)
            mouseRelease(app.contentItem, data.x, data.y + 35)
            compare(app.touchHeld, false)
            compare(app.idleLeft, 1)
            app.idleOn = false
        }
        function test_page_switch_preserves_engine() {
            createApp()
            app.mode = "synth"
            compare(app.toolStatus("picoloop"), "运行中")
            app.page = 1
            compare(app.mode, "synth")
            compare(app.toolStatus("picoloop"), "运行中")
            app.page = 0
            compare(app.mode, "synth")
            compare(app.page, 0)
        }
        function test_late_refresh_never_overwrites_newer_state() {
            createApp()
            app.mode = "drum"
            var epoch = app.navigationEpoch
            app.navigationEpoch++
            compare(app.acceptLaunch({mode:"drum", url:"", exp:0}, "refresh", epoch), false)
            compare(app.mode, "drum")
            // A refresh for a different engine than the current one is stale.
            compare(app.acceptLaunch({mode:"drum", url:"", exp:0}, "refresh",
                                     app.navigationEpoch, "synth"), false)
            compare(app.mode, "drum")
        }
        function test_refresh_accepts_real_engine_but_rejects_stale_mode() {
            createApp()
            app.mode = "drum"
            var epoch = app.navigationEpoch
            verify(app.acceptLaunch({mode:"synth", url:"", exp:0}, "refresh", epoch, "drum"))
            compare(app.mode, "synth")
            compare(app.acceptLaunch({mode:"drum", url:"", exp:0}, "refresh", epoch, "drum"), false)
            compare(app.mode, "synth")
        }
        function test_start_stop_and_refresh_state() {
            createApp()
            verify(app.acceptLaunch({mode:"synth", url:"", exp:0}, "start", app.navigationEpoch))
            compare(app.mode, "synth")
            verify(app.acceptLaunch({mode:"synth", url:"", exp:0}, "refresh", app.navigationEpoch))
            compare(app.acceptLaunch({mode:"idle"}, "stop", app.navigationEpoch), false)
            compare(app.toolStatus("picoloop"), "未启动")
        }
        function test_row_address_second_line() {
            createApp()
            // Drummer / PicoLoop: port only, no IP, no token.
            compare(app.drumAddr(), ":18080")
            compare(app.toolAddr("picoloop"), ":18080")
            // ShuffleDrummer: port only; falls back to the fixed 18090.
            app.shufflePort = 0
            compare(app.shuffleAddr(), ":18090")
            app.shufflePort = 18090
            compare(app.shuffleAddr(), ":18090")
            // FTP stopped: base-port hint, not a live address.
            app.ftpRunning = false; app.ftpPort = 0; app.ftpHost = ""; app.ftpErr = ""
            compare(app.ftpAddr(), ":2121")
            compare(app.toolAddr("ftp"), ":2121")
            compare(app.toolStatus("ftp"), "未启动")
            // FTP running: real listening IP:port (may be 2121-2130).
            app.ftpRunning = true; app.ftpHost = "192.168.2.194"; app.ftpPort = 2121
            compare(app.ftpAddr(), "192.168.2.194:2121")
            compare(app.toolStatus("ftp"), "运行中")
            app.ftpPort = 2122
            compare(app.ftpAddr(), "192.168.2.194:2122")
            // Running but host unknown: port only, never a fabricated IP.
            app.ftpHost = ""
            compare(app.ftpAddr(), ":2122")
            // FTP failure state surfaces on the status line, in red.
            app.ftpRunning = false; app.ftpErr = "bind_failed"
            compare(app.toolStatus("ftp"), "失败")
            compare(app.toolStatusColor("ftp"), "#ff8888")
            // ReaderServer: fixed-port service, port only (long row name).
            app.readerRunning = false; app.readerPort = 0; app.readerErr = ""
            compare(app.readerAddr(), ":18095")
            compare(app.toolAddr("reader"), ":18095")
            compare(app.toolStatus("reader"), "未启动")
            app.readerRunning = true; app.readerPort = 18095
            compare(app.readerAddr(), ":18095")
            compare(app.toolStatus("reader"), "运行中")
            compare(app.toolStatusColor("reader"), "#35e07a")
            app.readerRunning = false; app.readerErr = "bind_failed"
            compare(app.toolStatus("reader"), "失败")
            compare(app.toolStatusColor("reader"), "#ff8888")
            app.readerErr = ""
            // WebDAV: fixed-port service, port only (like ReaderServer).
            app.webdavRunning = false; app.webdavPort = 0; app.webdavHost = ""; app.webdavErr = ""
            compare(app.webdavAddr(), ":18096")
            compare(app.toolAddr("webdav"), ":18096")
            compare(app.toolStatus("webdav"), "未启动")
            app.webdavRunning = true; app.webdavPort = 18096
            compare(app.webdavAddr(), ":18096")
            compare(app.toolStatus("webdav"), "运行中")
            compare(app.toolStatusColor("webdav"), "#35e07a")
            app.webdavRunning = false; app.webdavErr = "ports_busy"
            compare(app.toolStatus("webdav"), "失败")
            compare(app.toolStatusColor("webdav"), "#ff8888")
            app.webdavErr = ""
            // VMPC: own web control listener, second line is the bare port.
            compare(app.vmpcAddr(), ":18097")
            app.vmpcRunning = false; app.vmpcErr = ""
            compare(app.vmpcLabel(), "未启动")
            app.vmpcRunning = true
            compare(app.vmpcLabel(), "运行中")
            app.vmpcRunning = false; app.vmpcErr = "no_server"
            compare(app.vmpcLabel(), "失败")
            app.vmpcErr = ""
            // Padwolf: own inetd listener on the fixed port 18091, port only.
            app.padwolfBusy = false; app.padwolfErr = ""; app.padwolfRunning = false
            compare(app.padwolfAddr(), ":18091")
            compare(app.padwolfLabel(), "\u672a\u542f\u52a8")
            app.padwolfRunning = true
            compare(app.padwolfLabel(), "\u8fd0\u884c\u4e2d")
            compare(app.padwolfColor(), "#35e07a")
            compare(app.padwolfAddrColor(), "#ffd60a")
            app.padwolfBusy = true
            compare(app.padwolfLabel(), "\u505c\u6b62\u4e2d\u2026")
            compare(app.padwolfColor(), "#fbbf24")
            compare(app.padwolfAddrColor(), "#6b8296")
            app.padwolfBusy = false; app.padwolfRunning = false
            app.padwolfErr = "port_busy"
            compare(app.padwolfLabel(), "\u5931\u8d25")
            compare(app.padwolfColor(), "#ff8888")
            app.padwolfErr = ""
            // Unknown tool key stays inert.
            compare(app.toolAddr("nope"), "")
        }
        function test_two_line_rows_do_not_overflow() {
            var c = Qt.createComponent("qml/pages/HomePage.qml")
            compare(c.status, Component.Ready, c.errorString())
            var hp = c.createObject(null, {
                width: 320, height: 320,
                drumStatus: "运行中", drumAddr: ":18080",
                shuffleStatus: "等待网络…", shuffleAddr: ":18090"
            })
            verify(hp !== null)
            wait(150)
            var dn = findChild(hp, "drumName"), dr = findChild(hp, "drumRight")
            var sn = findChild(hp, "shName"),   sr = findChild(hp, "shRight")
            verify(dn && dr && sn && sr, "row name/right-block must exist")
            // Right block stays inside the 296px row (16px right margin => 280).
            verify(dr.x + dr.width <= 280.5, "drum right block overflows row")
            verify(sr.x + sr.width <= 280.5, "shuffle right block overflows row")
            // Name (left) and right block must not overlap, even with the
            // longest name + longest state caption at 320px.
            verify(dn.x + dn.width <= dr.x + 0.5, "drum name overlaps address")
            verify(sn.x + sn.width <= sr.x + 0.5, "shuffle name overlaps address")
            // Two lines: the right block is taller than one 16px state line.
            verify(dr.height > 20, "drum right block must stack two lines")
            verify(sr.height > 20, "shuffle right block must stack two lines")
            hp.destroy(); wait(30)
        }
        function test_addr_color_rule() {
            createApp()
            // Only a live (green) status yields a yellow address; failure stays
            // red; idle / busy / waiting stay gray and must never turn yellow.
            compare(app.addrColorFromStatus("#35e07a"), "#ffd60a")
            compare(app.addrColorFromStatus("#ff8888"), "#ff8888")
            compare(app.addrColorFromStatus("#8fa3b5"), "#6b8296")
            compare(app.addrColorFromStatus("#fbbf24"), "#6b8296")
            // Drummer row.
            app.busy = false; app.drumErr = ""; app.mode = "drum"
            compare(app.drumAddrColor(), "#ffd60a")
            app.mode = "idle"
            compare(app.drumAddrColor(), "#6b8296")
            app.drumErr = "boom"
            compare(app.drumAddrColor(), "#ff8888")
            app.drumErr = ""
            // FTP row.
            app.ftpErr = ""; app.ftpRunning = true
            compare(app.toolAddrColor("ftp"), "#ffd60a")
            app.ftpRunning = false
            compare(app.toolAddrColor("ftp"), "#6b8296")
            app.ftpErr = "bind_failed"
            compare(app.toolAddrColor("ftp"), "#ff8888")
            app.ftpErr = ""
            // ReaderServer row: same rule (live->yellow, idle->gray, fail->red).
            app.readerWaiting = false; app.readerBusy = false
            app.readerErr = ""; app.readerRunning = true
            compare(app.toolAddrColor("reader"), "#ffd60a")
            app.readerRunning = false
            compare(app.toolAddrColor("reader"), "#6b8296")
            app.readerErr = "bind_failed"
            compare(app.toolAddrColor("reader"), "#ff8888")
            app.readerErr = ""
            // WebDAV row: same rule (live->yellow, idle->gray, fail->red).
            app.webdavWaiting = false; app.webdavBusy = false
            app.webdavErr = ""; app.webdavRunning = true
            compare(app.toolAddrColor("webdav"), "#ffd60a")
            app.webdavRunning = false
            compare(app.toolAddrColor("webdav"), "#6b8296")
            app.webdavErr = "ports_busy"
            compare(app.toolAddrColor("webdav"), "#ff8888")
            app.webdavErr = ""
            // VMPC row: live->yellow, idle->gray, fail->red.
            app.vmpcBusy = false; app.vmpcErr = ""; app.vmpcRunning = true
            compare(app.vmpcAddrColor(), "#ffd60a")
            app.vmpcRunning = false
            compare(app.vmpcAddrColor(), "#6b8296")
            app.vmpcErr = "no_server"
            compare(app.vmpcAddrColor(), "#ff8888")
            app.vmpcErr = ""
            // ShuffleDrummer row.
            app.shuffleWaiting = false; app.shuffleBusy = false
            app.shuffleErr = ""; app.shuffleRunning = true
            compare(app.shuffleAddrColor(), "#ffd60a")
            app.shuffleRunning = false
            compare(app.shuffleAddrColor(), "#6b8296")
        }
        function test_home_drift_row() {
            var c = Qt.createComponent("qml/pages/HomePage.qml")
            compare(c.status, Component.Ready, c.errorString())
            var hp = c.createObject(null, {width:320, height:320,
                remoteFmStatus:"运行中", remoteFmAddr:":18098",
                driftStatus:"运行中", driftAddr:":18099"})
            verify(hp !== null)
            wait(150)
            var rn = findChild(hp, "remoteFmName"), rr = findChild(hp, "remoteFmRight")
            var dn = findChild(hp, "driftName"), dr = findChild(hp, "driftRight")
            var sn = findChild(hp, "shName")
            verify(rn && rr && dn && dr && sn, "Drift row must exist")
            // Same geometry and typography as the RemoteFM1 row.
            compare(dn.parent.x, rn.parent.x)
            compare(dn.parent.width, rn.parent.width)
            compare(dn.parent.height, rn.parent.height)
            compare(dn.parent.radius, rn.parent.radius)
            compare(dn.font.pixelSize, rn.font.pixelSize)
            compare(dn.font.bold, rn.font.bold)
            compare(dr.x, rr.x)
            compare(dr.width, rr.width)
            var dst = dr.children[0], dad = dr.children[1]
            var rst = rr.children[0], rad = rr.children[1]
            compare(dst.font.pixelSize, rst.font.pixelSize)
            compare(dad.font.pixelSize, rad.font.pixelSize)
            verify(dad.font.bold && dad.implicitWidth <= dad.width + 0.5,
                   "Drift address must be bold and unelided")
            verify(dr.x + dr.width <= 280.5, "Drift right block overflows row")
            verify(dn.x + dn.width <= dr.x + 0.5, "Drift name overlaps address")
            // Drift sits directly below RemoteFM1 with the same uniform gap.
            compare(dn.parent.y, rn.parent.y + rn.parent.height + 8)
            verify(findChild(hp, "homeFlick").contentHeight > 320, "home rows must scroll")
            // All six home rows share geometry and never overlap.
            var names = ["drumName","remoteFmName","driftName","shName","vmpcName","padwolfName"]
            var prev = null
            for (var i = 0; i < names.length; i++) {
                var row = findChild(hp, names[i]).parent
                compare(row.x, 0)
                compare(row.width, 296)
                compare(row.height, 58)
                compare(row.radius, 8)
                compare(row.border.width, 1)
                if (prev) verify(row.y >= prev.y + prev.height + 8,
                                 "home rows overlap: " + names[i])
                prev = row
            }
            compare(dad.text, ":18099")
            hp.destroy(); wait(30)
        }

        function test_addr_font_hierarchy() {
            var c = Qt.createComponent("qml/pages/HomePage.qml")
            compare(c.status, Component.Ready, c.errorString())
            var hp = c.createObject(null, {
                width: 320, height: 320,
                drumStatus: "运行中", drumAddr: ":18080", drumAddrColor: "#ffd60a",
                shuffleStatus: "未启动", shuffleAddr: ":18090", shuffleAddrColor: "#6b8296"
            })
            verify(hp !== null)
            wait(150)
            var dr = findChild(hp, "drumRight"), sr = findChild(hp, "shRight")
            verify(dr && sr, "right blocks must exist")
            var dst = dr.children[0], dad = dr.children[1]
            var sst = sr.children[0], sad = sr.children[1]
            // Address is the main visual: bigger + bold; status is smaller.
            verify(dad.font.pixelSize > dst.font.pixelSize, "drum address must be larger than status")
            verify(sad.font.pixelSize > sst.font.pixelSize, "shuffle address must be larger than status")
            verify(dad.font.bold, "drum address must be bold")
            verify(sad.font.bold, "shuffle address must be bold")
            // Bigger bold address still fits its line (no elide) and the row.
            verify(dad.implicitWidth <= dad.width + 0.5, "drum address elided")
            verify(sad.implicitWidth <= sad.width + 0.5, "shuffle address elided")
            verify(dr.x + dr.width <= 280.5, "drum right block overflows row")
            verify(sr.x + sr.width <= 280.5, "shuffle right block overflows row")
            hp.destroy(); wait(30)
        }
        function test_drift_presets_submenu() {
            var c = Qt.createComponent("qml/pages/DriftPresetsPage.qml")
            compare(c.status, Component.Ready, c.errorString())
            var dp = c.createObject(null, { visible: true })
            verify(dp !== null)
            wait(150)
            var title = findChild(dp, "presetTitle")
            var fl = findChild(dp, "presetFlick")
            verify(title && fl)
            compare(title.text, "Preset")
            compare(dp.children[0].color.toString(), "#060a07", "submenu must be opaque")
            var back = findChild(dp, "presetBack")
                        verify(fl.contentHeight > fl.height, "preset rows must scroll")
            var col = fl.contentItem.children[0]
            var rows = []
            for (var r = 0; r < col.children.length; r++)
                if (col.children[r].objectName === "presetRow") rows.push(col.children[r])
            compare(rows.length, 7)
            var hc = Qt.createComponent("qml/pages/HomePage.qml")
            var hp = hc.createObject(null, { width: 320, height: 320, visible: true })
            wait(50)
            var rn = findChild(hp, "drumName")
            compare(back.height, rn.parent.height)
            for (var i = 0; i < rows.length; i++) {
                compare(rows[i].width, rn.parent.width)
                compare(rows[i].height, rn.parent.height)
                compare(rows[i].radius, rn.parent.radius)
                verify(rows[i].children[2].font.pixelSize >= 11, "blurb must be legible")
            }
            var close = findChild(dp, "presetClose")
            verify(close)
            compare(close.height, rn.parent.height)
            compare(close.width, rn.parent.width)
            var src = ""
            var mf = new XMLHttpRequest()
            mf.open("GET", "qml/main.qml", false); mf.send()
            src = mf.responseText
            verify(src.indexOf("win.driftStatusGet()") >= 0, "opening submenu must refresh preset status")
            verify(src.indexOf("selectedPreset: win.driftActivePreset") >= 0, "selected preset must bind to status")
            verify(src.indexOf("if (win.driftStatusGetting) return;") >= 0,
                   "/status poll must not share the /api/drift in-flight flag (highlight went stale)")
            verify(src.indexOf("if (!win.driftRunning) win.driftActivePreset = \"\";") >= 0,
                   "stopping Drift must clear the preset highlight")
            verify(src.indexOf("win.driftActivePreset = \"\";\n                return;") >= 0,
                   "unreachable driftd must clear the preset highlight")
            var closed = false
            dp.closeDrift.connect(function() { closed = true })
            findChild(dp, "presetCloseTap").tapped()
            wait(50)
            verify(closed)
            var picked = ""
            var backed = false
            dp.presetPicked.connect(function(n) { picked = n })
            dp.back.connect(function() { backed = true })
            var tap = findChild(rows[0], "tapArea") || rows[0].children[0]
            tap.tapped()
            wait(50)
            compare(picked, "Hull Storm")
            dp.selectedPreset = "Planetfall"
            wait(50)
            compare(rows[0].border.color.toString(), "#22303d")
            compare(rows[1].border.color.toString(), "#2fe04a")
            compare(rows[1].children[1].color.toString(), "#2fe04a")
            findChild(dp, "presetBackTap").tapped()
            wait(50)
            verify(backed)
            hp.destroy(); dp.destroy(); wait(30)
        }

        function test_home_rows_match_tools_height() {
            var hc = Qt.createComponent("qml/pages/HomePage.qml")
            var tc = Qt.createComponent("qml/pages/ToolsPage.qml")
            compare(hc.status, Component.Ready, hc.errorString())
            compare(tc.status, Component.Ready, tc.errorString())
            var hp = hc.createObject(null, { width: 320, height: 320, visible: true })
            var m = Qt.createQmlObject(
                'import QtQuick 2.9; ListModel { ListElement { toolKey: "ftp"; toolName: "FTP" } }', tests)
            var tp = tc.createObject(null, { width: 320, height: 320, visible: true, toolsModel: m })
            wait(200)
            var dn = findChild(hp, "drumName"), rn = findChild(tp, "rowName")
            var fl = findChild(hp, "homeFlick")
            verify(dn && rn && fl)
            compare(dn.parent.height, rn.parent.height)
            compare(dn.parent.width, rn.parent.width)
            compare(dn.parent.radius, rn.parent.radius)
            verify(fl.contentHeight > fl.height, "home page must scroll when rows are 58px tall")
            hp.destroy(); tp.destroy(); m.destroy(); wait(30)
        }

        function test_tools_ap_row_matches_ftp() {
            var c = Qt.createComponent("qml/pages/ToolsPage.qml")
            compare(c.status, Component.Ready, c.errorString())
            function make(key, name, addr) {
                var m = Qt.createQmlObject(
                    'import QtQuick 2.9; ListModel { ListElement { toolKey: "' + key +
                    '"; toolName: "' + name + '" } }', tests)
                var tp = c.createObject(null, {
                    width: 320, height: 320, visible: true, toolsModel: m,
                    statusFor: function(k) { return "运行中" },
                    colorFor: function(k) { return "#35e07a" },
                    addrFor: function(k) { return addr },
                    addrColorFor: function(k) { return "#ffd60a" },
                    activeFor: function(k) { return true },
                    dimFor: function(k) { return false }
                })
                wait(150)
                return { tp: tp, m: m,
                    n: findChild(tp, "rowName"), r: findChild(tp, "rowRight") }
            }
            var f = make("ftp", "FTP", ":2121")
            var a = make("ap", "AP", "172.31.240.1:18080")
            verify(f.n && f.r && a.n && a.r, "AP row must use the same delegate children")
            compare(a.n.parent.height, f.n.parent.height)
            compare(a.n.parent.width, f.n.parent.width)
            compare(a.n.parent.radius, f.n.parent.radius)
            compare(a.n.font.pixelSize, f.n.font.pixelSize)
            compare(a.n.font.bold, f.n.font.bold)
            compare(a.r.x + a.r.width, f.r.x + f.r.width)
            verify(a.r.width <= 200.5, "AP right block exceeds shared 200px cap")
            verify(a.r.children[1].implicitWidth <= a.r.width + 0.5, "AP address elided")
            compare(a.r.children[0].font.pixelSize, f.r.children[0].font.pixelSize)
            compare(a.r.children[1].font.pixelSize, f.r.children[1].font.pixelSize)
            verify(a.r.x + a.r.width <= 280.5, "AP right block overflows row")
            verify(a.n.x + a.n.width <= a.r.x + 0.5, "AP name overlaps address")
            a.tp.destroy(); a.m.destroy(); f.tp.destroy(); f.m.destroy(); wait(30)
        }

        function test_tools_ftp_address_fits() {
            var c = Qt.createComponent("qml/pages/ToolsPage.qml")
            compare(c.status, Component.Ready, c.errorString())
            var m = Qt.createQmlObject(
                'import QtQuick 2.9; ListModel { ListElement { toolKey: "ftp"; toolName: "FTP" } }',
                tests)
            var tp = c.createObject(null, {
                width: 320, height: 320, visible: true, toolsModel: m,
                statusFor: function(k) { return "运行中" },
                colorFor: function(k) { return "#35e07a" },
                addrFor: function(k) { return "192.168.2.194:2121" },
                addrColorFor: function(k) { return "#ffd60a" },
                activeFor: function(k) { return true },
                dimFor: function(k) { return false }
            })
            verify(tp !== null)
            wait(250)
            var rr = findChild(tp, "rowRight"), ra = findChild(tp, "rowAddr"), rs = findChild(tp, "rowState")
            var rn = findChild(tp, "rowName")
            verify(rr && ra && rs && rn, "tools row right block must exist")
            // The full bold 17px IP:port must not be elided inside the cap.
            verify(ra.implicitWidth <= ra.width + 0.5,
                   "FTP address elided at bold 17px: " + ra.implicitWidth + " > " + ra.width)
            verify(ra.font.pixelSize > rs.font.pixelSize, "address must be larger than status")
            verify(ra.font.bold, "address must be bold")
            verify(rr.x + rr.width <= 280.5, "tools right block overflows row")
            // Name (left) must not collide with the widened address block.
            verify(rn.x + rn.width <= rr.x + 0.5, "FTP name overlaps address block")
            tp.destroy(); m.destroy(); wait(30)
        }
        function test_tools_reader_address_fits() {
            var c = Qt.createComponent("qml/pages/ToolsPage.qml")
            compare(c.status, Component.Ready, c.errorString())
            var m = Qt.createQmlObject(
                'import QtQuick 2.9; ListModel { ListElement { toolKey: "reader"; toolName: "ReaderServer" } }',
                tests)
            var tp = c.createObject(null, {
                width: 320, height: 320, visible: true, toolsModel: m,
                statusFor: function(k) { return "运行中" },
                colorFor: function(k) { return "#35e07a" },
                addrFor: function(k) { return ":18095" },
                addrColorFor: function(k) { return "#ffd60a" },
                activeFor: function(k) { return true },
                dimFor: function(k) { return false }
            })
            verify(tp !== null)
            wait(250)
            var rr = findChild(tp, "rowRight"), ra = findChild(tp, "rowAddr"), rs = findChild(tp, "rowState")
            var rn = findChild(tp, "rowName")
            verify(rr && ra && rs && rn, "reader row right block must exist")
            // Port-only address must not be elided; long name must not collide.
            verify(ra.implicitWidth <= ra.width + 0.5,
                   "reader address elided: " + ra.implicitWidth + " > " + ra.width)
            verify(ra.font.pixelSize > rs.font.pixelSize, "address larger than status")
            verify(ra.font.bold, "address must be bold")
            verify(rr.x + rr.width <= 280.5, "reader right block overflows row")
            verify(rn.x + rn.width <= rr.x + 0.5,
                   "ReaderServer name overlaps address block: name_right=" +
                   (rn.x + rn.width) + " right_x=" + rr.x)
            verify(rr.height > 20, "reader right block must stack two lines")
            tp.destroy(); m.destroy(); wait(30)
        }
        function test_home_padwolf_row() {
            var c = Qt.createComponent("qml/pages/HomePage.qml")
            compare(c.status, Component.Ready, c.errorString())
            var hp = c.createObject(null, {
                width: 320, height: 320,
                drumStatus: "\u8fd0\u884c\u4e2d", drumAddr: ":18080",
                vmpcStatus: "\u8fd0\u884c\u4e2d", vmpcAddr: ":18097", vmpcAddrColor: "#ffd60a",
                shuffleStatus: "\u672a\u542f\u52a8", shuffleAddr: ":18090",
                padwolfStatus: "\u8fd0\u884c\u4e2d", padwolfAddr: ":18091", padwolfAddrColor: "#ffd60a"
            })
            verify(hp !== null)
            wait(150)
            var pn = findChild(hp, "padwolfName"), pr = findChild(hp, "padwolfRight")
            var sn = findChild(hp, "shName")
            verify(pn && pr && sn, "padwolf row name/right-block must exist")
            // Padwolf is the last row: below ShuffleDrummer, reachable by scrolling.
            verify(sn.parent.y < pn.parent.y, "Padwolf must be below ShuffleDrummer")
            var fl = findChild(hp, "homeFlick")
            verify(fl.contentHeight >= pn.parent.y + pn.parent.height + 24,
                   "home Flickable must reach the last row")
            // Same geometry as the other rows (58 px tall, matching ToolsPage).
            compare(pn.parent.width, 296)
            compare(pn.parent.height, 58)
            verify(pr.x + pr.width <= 280.5, "padwolf right block overflows row")
            verify(pn.x + pn.width <= pr.x + 0.5, "padwolf name overlaps address")
            verify(pr.height > 20, "padwolf right block must stack two lines")
            var pst = pr.children[0], pad = pr.children[1]
            verify(pad.font.pixelSize > pst.font.pixelSize, "padwolf address larger than status")
            verify(pad.font.bold, "padwolf address must be bold")
            verify(pad.implicitWidth <= pad.width + 0.5, "padwolf address elided")
            compare(pad.text, ":18091")
            // Running row highlights like the drum rows.
            verify(String(pr.parent.border.color).slice(-6) === "2e5d43",
                   "running padwolf row must be highlighted, got " + pr.parent.border.color)
            hp.destroy(); wait(30)
        }
        function test_home_vmpc_row() {
            var c = Qt.createComponent("qml/pages/HomePage.qml")
            compare(c.status, Component.Ready, c.errorString())
            var hp = c.createObject(null, {
                width: 320, height: 320,
                drumStatus: "运行中", drumAddr: ":18080",
                vmpcStatus: "运行中", vmpcAddr: "hw:0,0", vmpcAddrColor: "#ffd60a",
                shuffleStatus: "未启动", shuffleAddr: ":18090"
            })
            verify(hp !== null)
            wait(150)
            var vn = findChild(hp, "vmpcName"), vr = findChild(hp, "vmpcRight")
            var dn = findChild(hp, "drumName"), sn = findChild(hp, "shName")
            verify(vn && vr && dn && sn, "vmpc row name/right-block must exist")
            // Six-row order: Drummer, RemoteFM1, Drift, ShuffleDrummer, VMPC, Padwolf.
            verify(dn.parent.y < vn.parent.y, "VMPC must be below Drummer")
            verify(sn.parent.y < vn.parent.y, "VMPC must be below ShuffleDrummer")
            // Right block stays inside the 296px row; name must not collide.
            verify(vr.x + vr.width <= 280.5, "vmpc right block overflows row")
            verify(vn.x + vn.width <= vr.x + 0.5, "vmpc name overlaps address")
            verify(vr.height > 20, "vmpc right block must stack two lines")
            var vst = vr.children[0], vad = vr.children[1]
            verify(vad.font.pixelSize > vst.font.pixelSize, "vmpc address larger than status")
            verify(vad.font.bold, "vmpc address must be bold")
            verify(vad.implicitWidth <= vad.width + 0.5, "vmpc address elided")
            hp.destroy(); wait(30)
        }
        function swipe(item, x1, y, x2) {
            mousePress(item, x1, y)
            for (var i = 1; i <= 12; ++i)
                mouseMove(item, x1 + (x2 - x1) * i / 12, y, 20)
            mouseRelease(item, x2, y)
            wait(700)
        }
        function test_main_pages() {
            createApp()
            compare(app.page, 0)
            for (var n = 0; n < 5; ++n) {
                swipe(app.contentItem, 45, 260, 275)
                compare(app.page, 1, "right swipe opens tools")
                swipe(app.contentItem, 275, 80, 45)
                compare(app.page, 0, "left swipe over native row returns home")
            }
        }
        function test_schema_rejects_bad_replies() {
            createApp()
            app.vmpcRunning = true
            app.vmpcGain = 80
            app.vmpcErr = ""
            app.vmpcApply(null)
            app.vmpcApply([])
            app.vmpcApply({running: "false", gain: "10"})
            compare(app.vmpcRunning, true)
            compare(app.vmpcGain, 80)
            compare(app.vmpcErr, "")
            app.ftpRunning = true
            app.ftpApply({})
            compare(app.ftpRunning, true, "empty object must not stop a service")
            var wifi = app.wifiState
            app.radioApply({wifi: [], bt: {}})
            compare(app.wifiState, wifi)
            compare(app.acceptLaunch(null, "start", app.navigationEpoch), false)
            compare(app.acceptLaunch([], "start", app.navigationEpoch), false)
        }
        function test_volume_repeat_stops_on_confirm_and_vmpc_stop() {
            createApp()
            app.vmpcRunning = true
            app.volRepeating = true
            app.confirmOpen = true
            compare(app.volRepeating, false, "confirm dialog must stop volume repeat")
            app.confirmOpen = false
            app.volRepeating = true
            app.vmpcRunning = false
            compare(app.volRepeating, false, "VMPC stop must stop volume repeat")
        }
        function test_remote_fm_state_and_addr() {
            createApp()
            app.remoteFmApply(null)
            compare(app.remoteFmRunning, false)
            compare(app.remoteFmAddr(), ":18098")
            app.remoteFmApply({ok:true, running:true,
                               url:"http://192.168.2.194:18098/?token=secret"})
            compare(app.remoteFmRunning, true)
            compare(app.remoteFmAddr(), ":18098", "port only, matching other home rows")
            compare(app.remoteFmLabel(), "运行中")
            app.remoteFmApply({ok:true, running:false})
            compare(app.remoteFmAddr(), ":18098")
        }
        function test_home_page_five_rows() {
            var c = Qt.createComponent("qml/pages/HomePage.qml")
            compare(c.status, Component.Ready, c.errorString())
            var hp = c.createObject(null, {width:320, height:320,
                drumStatus:"运行中", drumAddr:":18080",
                remoteFmStatus:"运行中", remoteFmAddr:"192.168.2.194:18098"})
            verify(hp !== null)
            wait(150)
            var rn = findChild(hp, "remoteFmName"), rr = findChild(hp, "remoteFmRight")
            var dn = findChild(hp, "drumName"), vn = findChild(hp, "vmpcName")
            verify(rn && rr, "remoteFm row name/right must exist")
            verify(dn && vn, "drum/vmpc rows must exist")
            verify(dn.parent.y < rn.parent.y && rn.parent.y < vn.parent.y,
                   "RemoteFM1 must be the second row, between Drummer and VMPC")
            verify(rr.x + rr.width <= 280.5, "remoteFm right block overflows row")
            verify(rn.x + rn.width <= rr.x + 0.5, "remoteFm name overlaps address")
            verify(rr.height > 20, "remoteFm right block must stack two lines")
            hp.destroy(); wait(30)
        }
        function test_idle_clamps_future_activity_and_recovers_clock_jumps() {
            createApp()
            app.idleLimit = 300
            var now = Math.floor(Date.now() / 1000)
            app.lastNet = 0
            app.noteNet(now + 3600)
            verify(app.lastNet >= now - 2 && app.lastNet <= now + 2,
                   "future activity stamp must be clamped, not dropped")
            app.noteNet(now - 10)
            verify(app.lastNet >= now - 2, "newer stamp must not be overwritten by older")
            app.idleOn = true
            app.lastClock = now + 600
            app.lastTouch = now + 600
            app.lastNet = 0
            app.idleLeft = 1
            wait(1200)
            compare(app.exitRequested, false, "clock rollback must not force idle")
            verify(app.idleLeft >= 297, "rollback must rebuild a full idle window")
            app.lastClock = now - 600
            app.lastTouch = now - 600
            app.lastNet = 0
            app.idleLeft = 1
            wait(1200)
            compare(app.exitRequested, false, "clock forward jump must not force idle")
            verify(app.idleLeft >= 297, "forward jump must rebuild a full idle window")
            app.idleOn = false
        }
        function test_idle_uptime_step_rebuilds_baseline() {
            createApp()
            app.idleLimit = 300
            app.noteUptime(1000)
            app.idleOn = true
            app.lastClock = Math.floor(Date.now() / 1000)
            app.lastTouch = app.lastClock - 295
            app.lastNet = 0
            app.idleLeft = 5
            app.noteUptime(1030)
            compare(app.idleLeft, 300, "uptime/wall divergence must rebuild baseline")
            app.idleOn = false
        }
        function test_idle_exit_confirmation_grace() {
            createApp()
            app.idleLimit = 300
            app.idleOn = true
            var now = Math.floor(Date.now() / 1000)
            app.lastTouch = now - 305
            app.lastNet = 0
            app.lastClock = now
            app.idleLeft = 0
            wait(1200)
            compare(app.exitRequested, false, "first expiry tick must only confirm")
            app.noteNet(now)
            compare(app.idleConfirm, 0, "activity during grace cancels pending exit")
            app.lastTouch = now - 305
            app.lastNet = 0
            app.lastClock = Math.floor(Date.now() / 1000)
            wait(1200)
            compare(app.exitRequested, false, "activity reset restarts confirmation")
            app.lastTouch = Math.floor(Date.now() / 1000) - 305
            app.lastNet = 0
            app.lastClock = Math.floor(Date.now() / 1000)
            wait(2500)
            compare(app.exitRequested, true, "confirmed expiry must return to native")
            app.idleOn = false
        }
    }
}
