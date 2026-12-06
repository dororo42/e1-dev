import QtQuick 2.9
import "../components"
import "../token.js" as E1

// Right-swipe tools page: native system + FTP + PicoLoop.  The native-system
// row is fixed at the top (same Qt.exit(42) action as before); the model and
// status functions for the remaining rows are provided by main.qml.
Item {
    id: toolsRoot
    property bool actionsEnabled: true
    signal contact(bool down)
    width: 320
    height: 320

    property var toolsModel: null
    property string titleText: "工具"
    property var statusFor: null
    property var colorFor: null
    property var addrFor: null
    property var addrColorFor: null
    property var activeFor: null
    property var dimFor: null
    property string errorText: ""
    property string idleText: ""

    signal toolActivated(string key)
    signal nativeClicked()
    signal activity()

    // Power-off confirmation.  Default is cancel: a tap on the row only opens
    // the dialog, and the cancel button owns the initial focus/ring.
    property bool confirmOpen: false
    property bool confirmBusy: false
    property bool confirmOnCancel: true
    property string confirmNote: ""

    function openConfirm() {
        if (confirmBusy) return
        confirmOnCancel = true
        confirmNote = ""
        confirmOpen = true
        console.log("[tools] poweroff confirm open")
        confirmLayer.forceActiveFocus()
    }
    function closeConfirm() {
        if (confirmBusy) return
        confirmOpen = false
        console.log("[tools] poweroff confirm closed")
    }
    function sendPoweroff() {
        if (confirmBusy) return
        confirmBusy = true
        confirmOnCancel = false
        confirmNote = "正在发送关机指令…"
        console.log("[tools] poweroff POST")
        var tok = E1.TOK
        var req = new XMLHttpRequest()
        req.open("POST", "http://127.0.0.1:18080/api/poweroff?csrf=" + encodeURIComponent(tok))
        req.setRequestHeader("Content-Type", "application/x-www-form-urlencoded")
        req.timeout = 5000
        req.onreadystatechange = function() {
            if (req.readyState !== XMLHttpRequest.DONE) return
            if (req.status >= 200 && req.status < 300) {
                confirmNote = "指令已发送，正在关机…"
            } else {
                confirmBusy = false
                confirmOnCancel = true
                confirmNote = "发送失败 (HTTP " + req.status + ")"
                confirmLayer.forceActiveFocus()
            }
        }
        req.ontimeout = function() {
            confirmBusy = false
            confirmOnCancel = true
            confirmNote = "发送超时，请重试"
            confirmLayer.forceActiveFocus()
        }
        req.send("csrf=" + encodeURIComponent(tok))
    }

    TapArea {
        anchors.fill: parent
        z: -1
        onActivity: toolsRoot.activity()
        onContact: toolsRoot.contact(down)
    }

    Text {
        anchors.top: parent.top
        anchors.topMargin: 8
        anchors.horizontalCenter: parent.horizontalCenter
        text: titleText
        color: "#00e5ff"
        font.pixelSize: 20
        font.bold: true
    }

    Text {
        anchors.top: parent.top
        anchors.topMargin: 36
        anchors.horizontalCenter: parent.horizontalCenter
        text: "点一项启用，再点停止"
        color: "#5c7484"
        font.pixelSize: 9
    }

    Rectangle {
        x: 12; y: 52
        width: 296; height: 58; radius: 8
        color: nativeMa.pressed ? "#1d2a36" : "#0d1319"
        border.width: 1
        border.color: "#2a3b4c"

        TapArea {
            id: nativeMa
            anchors.fill: parent
            tapAllowed: toolsRoot.actionsEnabled
            onActivity: toolsRoot.activity()
            onContact: toolsRoot.contact(down)
            onTapped: toolsRoot.nativeClicked()
        }
        Text {
            anchors.left: parent.left
            anchors.leftMargin: 16
            anchors.verticalCenter: parent.verticalCenter
            text: "E1 原生系统"
            color: "#c9d6e2"
            font.pixelSize: 20
        }
        Text {
            anchors.right: parent.right
            anchors.rightMargin: 16
            anchors.verticalCenter: parent.verticalCenter
            text: "退出"
            color: "#5c7484"
            font.pixelSize: 11
        }
    }

    ListView {
        x: 12; y: 118
        width: 296; height: 124
        clip: true
        spacing: 8
        model: toolsModel
        onMovementStarted: activity()
        delegate: Rectangle {
            width: 296; height: 58; radius: 8
            color: rowMa.pressed ? "#1d2a36" : "#12181f"
            border.width: 1
            border.color: (activeFor && activeFor(model.toolKey)) ? "#2e5d43" : "#22303d"
            opacity: (dimFor && dimFor(model.toolKey)) ? 0.6 : 1

            TapArea {
                id: rowMa
                anchors.fill: parent
                tapAllowed: toolsRoot.actionsEnabled
                onActivity: toolsRoot.activity()
                onContact: toolsRoot.contact(down)
                onTapped: toolsRoot.toolActivated(model.toolKey)
            }

            Text {
                objectName: "rowName"
                anchors.left: parent.left
                anchors.leftMargin: 16
                anchors.verticalCenter: parent.verticalCenter
                text: model.toolName
                color: "#e6f0f6"
                font.pixelSize: 22
                font.bold: true
            }
            Column {
                objectName: "rowRight"
                anchors.right: parent.right
                anchors.rightMargin: 16
                anchors.verticalCenter: parent.verticalCenter
                spacing: 2
                width: Math.min(Math.max(rowState.implicitWidth, rowAddr.implicitWidth), 190)
                Text {
                    id: rowState
                    objectName: "rowState"
                    width: parent.width
                    horizontalAlignment: Text.AlignRight
                    text: statusFor ? statusFor(model.toolKey) : ""
                    color: colorFor ? colorFor(model.toolKey) : "#8fa3b5"
                    font.pixelSize: 12
                    elide: Text.ElideRight
                }
                Text {
                    id: rowAddr
                    objectName: "rowAddr"
                    width: parent.width
                    horizontalAlignment: Text.AlignRight
                    text: addrFor ? addrFor(model.toolKey) : ""
                    color: addrColorFor ? addrColorFor(model.toolKey) : "#6b8296"
                    font.pixelSize: 17
                    font.bold: true
                    elide: Text.ElideRight
                }
            }
        }

        // Last entry: stop the project services and power the box off.  It
        // scrolls with the list (same 58 px row), danger-tinted to separate it
        // from the launch tools, and never acts on the first tap.
        footer: Item {
            width: 296
            height: 66

            Rectangle {
                y: 8
                width: 296
                height: 58
                radius: 8
                color: powerMa.pressed ? "#2a171a" : "#141014"
                border.width: 1
                border.color: "#4a2a2e"

                TapArea {
                    id: powerMa
                    anchors.fill: parent
                    tapAllowed: toolsRoot.actionsEnabled
                    onActivity: toolsRoot.activity()
                    onContact: toolsRoot.contact(down)
                    onTapped: toolsRoot.openConfirm()
                }
                Text {
                    anchors.left: parent.left
                    anchors.leftMargin: 16
                    anchors.verticalCenter: parent.verticalCenter
                    text: "关闭系统"
                    color: "#f0d6d6"
                    font.pixelSize: 22
                    font.bold: true
                }
                Column {
                    anchors.right: parent.right
                    anchors.rightMargin: 16
                    anchors.verticalCenter: parent.verticalCenter
                    spacing: 2
                    Text {
                        anchors.right: parent.right
                        text: "停止服务"
                        color: "#b08a8a"
                        font.pixelSize: 12
                    }
                    Text {
                        anchors.right: parent.right
                        text: "关机"
                        color: "#ff8888"
                        font.pixelSize: 17
                        font.bold: true
                    }
                }
            }
        }
    }

    Text {
        anchors.top: parent.top
        anchors.topMargin: 248
        anchors.horizontalCenter: parent.horizontalCenter
        width: 296
        horizontalAlignment: Text.AlignHCenter
        wrapMode: Text.Wrap
        visible: errorText !== ""
        text: errorText
        color: "#ff8888"
        font.pixelSize: 10
    }

    Text {
        anchors.top: parent.top
        anchors.topMargin: 276
        anchors.horizontalCenter: parent.horizontalCenter
        width: 296
        horizontalAlignment: Text.AlignHCenter
        visible: idleText !== ""
        text: idleText
        color: "#46606f"
        font.pixelSize: 9
    }

    Text {
        anchors.bottom: parent.bottom
        anchors.bottomMargin: 8
        anchors.horizontalCenter: parent.horizontalCenter
        text: "左滑返回主页"
        color: "#5c7484"
        font.pixelSize: 10
    }

    // Second confirmation.  Full-screen scrim swallows touches; only the two
    // buttons act.  Cancel is the default (cyan ring + keyboard focus) so a
    // stray tap on the new row cannot shut the device down.
    Rectangle {
        id: confirmLayer
        anchors.fill: parent
        z: 100
        visible: toolsRoot.confirmOpen
        color: "#cc000000"
        focus: visible
        onVisibleChanged: if (visible) forceActiveFocus()

        function activate() {
            if (toolsRoot.confirmBusy) return
            if (toolsRoot.confirmOnCancel) toolsRoot.closeConfirm()
            else toolsRoot.sendPoweroff()
        }

        Keys.onEscapePressed: toolsRoot.closeConfirm()
        Keys.onLeftPressed: { if (!toolsRoot.confirmBusy) toolsRoot.confirmOnCancel = true }
        Keys.onRightPressed: { if (!toolsRoot.confirmBusy) toolsRoot.confirmOnCancel = false }
        Keys.onReturnPressed: activate()
        Keys.onEnterPressed: activate()

        MouseArea {
            anchors.fill: parent
            onClicked: { }
        }

        Rectangle {
            width: 280
            height: 180
            anchors.centerIn: parent
            radius: 10
            color: "#12181f"
            border.width: 1
            border.color: "#3a4d60"

            Text {
                anchors.top: parent.top
                anchors.topMargin: 14
                anchors.horizontalCenter: parent.horizontalCenter
                text: "关闭系统？"
                color: "#ff8888"
                font.pixelSize: 20
                font.bold: true
            }
            Text {
                anchors.top: parent.top
                anchors.topMargin: 48
                anchors.horizontalCenter: parent.horizontalCenter
                width: 244
                horizontalAlignment: Text.AlignHCenter
                wrapMode: Text.Wrap
                text: "将停止 FTP、Reader、乐器等服务，\n同步后执行关机。"
                color: "#8fa3b5"
                font.pixelSize: 10
            }
            Text {
                anchors.top: parent.top
                anchors.topMargin: 86
                anchors.horizontalCenter: parent.horizontalCenter
                width: 244
                horizontalAlignment: Text.AlignHCenter
                wrapMode: Text.Wrap
                visible: confirmNote !== ""
                text: confirmNote
                color: "#ffb0b0"
                font.pixelSize: 10
            }

            Rectangle {
                x: 14
                anchors.bottom: parent.bottom
                anchors.bottomMargin: 14
                width: 116
                height: 44
                radius: 7
                color: cancelMa.pressed ? "#24313d" : "#0d1319"
                border.width: 2
                border.color: toolsRoot.confirmOnCancel ? "#00e5ff" : "#2a3b4c"

                Text {
                    anchors.centerIn: parent
                    text: "取消"
                    color: "#e6f0f6"
                    font.pixelSize: 16
                }
                TapArea {
                    id: cancelMa
                    anchors.fill: parent
                    tapAllowed: !toolsRoot.confirmBusy
                    onActivity: toolsRoot.activity()
                    onContact: toolsRoot.contact(down)
                    onTapped: {
                        toolsRoot.confirmOnCancel = true
                        toolsRoot.closeConfirm()
                    }
                }
            }

            Rectangle {
                x: 150
                anchors.bottom: parent.bottom
                anchors.bottomMargin: 14
                width: 116
                height: 44
                radius: 7
                color: powerConfirmMa.pressed ? "#3a171a" : "#201013"
                border.width: 2
                border.color: toolsRoot.confirmOnCancel ? "#3a2a2e" : "#ff6b6b"
                opacity: toolsRoot.confirmBusy ? 0.55 : 1

                Text {
                    anchors.centerIn: parent
                    text: "关机"
                    color: "#ff8888"
                    font.pixelSize: 16
                    font.bold: true
                }
                TapArea {
                    id: powerConfirmMa
                    anchors.fill: parent
                    tapAllowed: !toolsRoot.confirmBusy
                    onActivity: toolsRoot.activity()
                    onContact: toolsRoot.contact(down)
                    onTapped: toolsRoot.sendPoweroff()
                }
            }
        }
    }
}
