import QtQuick 2.9
import "../components"

// Launcher home page.  All state and networking live in main.qml; this file
// only draws one row per project: name on the left, state on the right, same
// geometry and highlight rules as the right-swipe tools page.  Tapping a row
// starts the program, tapping it again stops it (main.qml owns the toggle).
// Six rows share the 320x320 panel: header at 8/36, then a scrollable
// Flickable with 58 px tall rows (8 px apart, matching ToolsPage.qml),
// idle caption above the bottom edge.
Item {
    id: homeRoot
    property bool actionsEnabled: true
    signal contact(bool down)
    width: 320
    height: 320

    property string drumStatus: "未启动"
    property color drumColor: "#8fa3b5"
    property string drumAddr: ":18080"
    property color drumAddrColor: "#6b8296"
    property string shuffleStatus: "未启动"
    property color shuffleColor: "#8fa3b5"
    property string shuffleAddr: ":18090"
    property color shuffleAddrColor: "#6b8296"
    property string vmpcStatus: "未启动"
    property color vmpcColor: "#8fa3b5"
    property string vmpcAddr: ":18097"
    property color vmpcAddrColor: "#6b8296"
    property string padwolfStatus: "未启动"
    property color padwolfColor: "#8fa3b5"
    property string padwolfAddr: ":18091"
    property color padwolfAddrColor: "#6b8296"
    property string remoteFmStatus: "未启动"
    property color remoteFmColor: "#8fa3b5"
    property string remoteFmAddr: ":18098"
    property color remoteFmAddrColor: "#6b8296"
    property string driftStatus: "未启动"
    property color driftColor: "#8fa3b5"
    property string driftAddr: ":18099"
    property color driftAddrColor: "#6b8296"
    property bool idleOn: false
    property string idleText: ""

    signal drumClicked()
    signal shuffleClicked()
    signal vmpcClicked()
    signal padwolfClicked()
    signal remoteFmClicked()
    signal driftClicked()
    signal activity()

    TapArea {
        anchors.fill: parent
        z: -1
        onActivity: homeRoot.activity()
        onContact: homeRoot.contact(down)
    }

    Text {
        id: title
        anchors.top: parent.top
        anchors.topMargin: 8
        anchors.horizontalCenter: parent.horizontalCenter
        text: "启动器"
        color: "#00e5ff"
        font.pixelSize: 20
        font.bold: true
    }

    Text {
        anchors.top: parent.top
        anchors.topMargin: 32
        anchors.horizontalCenter: parent.horizontalCenter
        text: "点一项启用，再点停止"
        color: "#5c7484"
        font.pixelSize: 9
    }

    Flickable {
        id: homeFlick
        objectName: "homeFlick"
        y: 44; width: 320; height: 276
        contentWidth: 320; contentHeight: 6 * 58 + 5 * 8 + 24
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        onMovementStarted: homeRoot.activity()
        onDragEnded: homeRoot.activity()

        Column {
            x: 12; y: 0; width: 296; spacing: 8

    Rectangle {
        width: 296; height: 58; radius: 8
        color: maD.pressed ? "#1d2a36" : "#12181f"
        border.width: 1
        border.color: (drumStatus === "运行中"
                       || drumStatus === "启动中…" || drumStatus === "停止中…")
                      ? "#2e5d43" : "#22303d"

        Text {
            objectName: "drumName"
            anchors.left: parent.left
            anchors.leftMargin: 16
            anchors.verticalCenter: parent.verticalCenter
            text: "Drummer"
            color: "#e6f0f6"
            font.pixelSize: 19
            font.bold: true
        }
        Column {
            objectName: "drumRight"
            anchors.right: parent.right
            anchors.rightMargin: 16
            anchors.verticalCenter: parent.verticalCenter
            spacing: 2
            width: Math.min(Math.max(drumState.implicitWidth, drumPort.implicitWidth), 92)
            Text {
                id: drumState
                width: parent.width
                horizontalAlignment: Text.AlignRight
                text: drumStatus
                color: drumColor
                font.pixelSize: 12
                elide: Text.ElideRight
            }
            Text {
                id: drumPort
                width: parent.width
                horizontalAlignment: Text.AlignRight
                text: drumAddr
                color: drumAddrColor
                font.pixelSize: 15
                font.bold: true
                elide: Text.ElideRight
            }
        }
        TapArea {
            id: maD
            anchors.fill: parent
            tapAllowed: homeRoot.actionsEnabled
            onActivity: homeRoot.activity()
            onContact: homeRoot.contact(down)
            onTapped: homeRoot.drumClicked()
        }
    }

    Rectangle {
        width: 296; height: 58; radius: 8
        color: maR.pressed ? "#1d2a36" : "#12181f"
        border.width: 1
        border.color: (remoteFmStatus === "运行中"
                       || remoteFmStatus === "启动中…" || remoteFmStatus === "停止中…")
                      ? "#2e5d43" : "#22303d"

        Text {
            objectName: "remoteFmName"
            anchors.left: parent.left
            anchors.leftMargin: 16
            anchors.verticalCenter: parent.verticalCenter
            text: "RemoteFM1"
            color: "#e6f0f6"
            font.pixelSize: 19
            font.bold: true
        }
        Column {
            objectName: "remoteFmRight"
            anchors.right: parent.right
            anchors.rightMargin: 16
            anchors.verticalCenter: parent.verticalCenter
            spacing: 2
            width: Math.min(Math.max(remoteFmState.implicitWidth, remoteFmPort.implicitWidth), 92)
            Text {
                id: remoteFmState
                width: parent.width
                horizontalAlignment: Text.AlignRight
                text: remoteFmStatus
                color: remoteFmColor
                font.pixelSize: 11
                elide: Text.ElideRight
            }
            Text {
                id: remoteFmPort
                width: parent.width
                horizontalAlignment: Text.AlignRight
                text: remoteFmAddr
                color: remoteFmAddrColor
                font.pixelSize: 15
                font.bold: true
                elide: Text.ElideRight
            }
        }
        TapArea {
            id: maR
            anchors.fill: parent
            tapAllowed: homeRoot.actionsEnabled
            onActivity: homeRoot.activity()
            onContact: homeRoot.contact(down)
            onTapped: homeRoot.remoteFmClicked()
        }
    }

    Rectangle {
        width: 296; height: 58; radius: 8
        color: maDrift.pressed ? "#1d2a36" : "#12181f"
        border.width: 1
        border.color: (driftStatus === "运行中"
                       || driftStatus === "启动中…" || driftStatus === "停止中…")
                      ? "#2e5d43" : "#22303d"

        Text {
            objectName: "driftName"
            anchors.left: parent.left
            anchors.leftMargin: 16
            anchors.verticalCenter: parent.verticalCenter
            text: "Drift"
            color: "#e6f0f6"
            font.pixelSize: 19
            font.bold: true
        }
        Column {
            objectName: "driftRight"
            anchors.right: parent.right
            anchors.rightMargin: 16
            anchors.verticalCenter: parent.verticalCenter
            spacing: 2
            width: Math.min(Math.max(driftState.implicitWidth, driftPort.implicitWidth), 92)
            Text {
                id: driftState
                width: parent.width
                horizontalAlignment: Text.AlignRight
                text: driftStatus
                color: driftColor
                font.pixelSize: 11
                elide: Text.ElideRight
            }
            Text {
                id: driftPort
                width: parent.width
                horizontalAlignment: Text.AlignRight
                text: driftAddr
                color: driftAddrColor
                font.pixelSize: 15
                font.bold: true
                elide: Text.ElideRight
            }
        }
        TapArea {
            id: maDrift
            anchors.fill: parent
            tapAllowed: homeRoot.actionsEnabled
            onActivity: homeRoot.activity()
            onContact: homeRoot.contact(down)
            onTapped: homeRoot.driftClicked()
        }
    }

    Rectangle {
        width: 296; height: 58; radius: 8
        color: maSh.pressed ? "#1d2a36" : "#12181f"
        border.width: 1
        border.color: (shuffleStatus === "运行中"
                       || shuffleStatus === "启动中…" || shuffleStatus === "停止中…")
                      ? "#2e5d43" : "#22303d"

        Text {
            objectName: "shName"
            anchors.left: parent.left
            anchors.leftMargin: 16
            anchors.verticalCenter: parent.verticalCenter
            text: "ShuffleDrummer"
            color: "#e6f0f6"
            font.pixelSize: 19
            font.bold: true
        }
        Column {
            objectName: "shRight"
            anchors.right: parent.right
            anchors.rightMargin: 16
            anchors.verticalCenter: parent.verticalCenter
            spacing: 2
            width: Math.min(Math.max(shState.implicitWidth, shPort.implicitWidth), 92)
            Text {
                id: shState
                width: parent.width
                horizontalAlignment: Text.AlignRight
                text: shuffleStatus
                color: shuffleColor
                font.pixelSize: 12
                elide: Text.ElideRight
            }
            Text {
                id: shPort
                width: parent.width
                horizontalAlignment: Text.AlignRight
                text: shuffleAddr
                color: shuffleAddrColor
                font.pixelSize: 15
                font.bold: true
                elide: Text.ElideRight
            }
        }
        TapArea {
            id: maSh
            anchors.fill: parent
            tapAllowed: homeRoot.actionsEnabled
            onActivity: homeRoot.activity()
            onContact: homeRoot.contact(down)
            onTapped: homeRoot.shuffleClicked()
        }
    }

    Rectangle {
        width: 296; height: 58; radius: 8
        color: maV.pressed ? "#1d2a36" : "#12181f"
        border.width: 1
        border.color: (vmpcStatus === "运行中"
                       || vmpcStatus === "启动中…" || vmpcStatus === "停止中…")
                      ? "#2e5d43" : "#22303d"

        Text {
            objectName: "vmpcName"
            anchors.left: parent.left
            anchors.leftMargin: 16
            anchors.verticalCenter: parent.verticalCenter
            text: "VMPC"
            color: "#e6f0f6"
            font.pixelSize: 19
            font.bold: true
        }
        Column {
            objectName: "vmpcRight"
            anchors.right: parent.right
            anchors.rightMargin: 16
            anchors.verticalCenter: parent.verticalCenter
            spacing: 2
            width: Math.min(Math.max(vmpcState.implicitWidth, vmpcPort.implicitWidth), 92)
            Text {
                id: vmpcState
                width: parent.width
                horizontalAlignment: Text.AlignRight
                text: vmpcStatus
                color: vmpcColor
                font.pixelSize: 12
                elide: Text.ElideRight
            }
            Text {
                id: vmpcPort
                width: parent.width
                horizontalAlignment: Text.AlignRight
                text: vmpcAddr
                color: vmpcAddrColor
                font.pixelSize: 15
                font.bold: true
                elide: Text.ElideRight
            }
        }
        TapArea {
            id: maV
            anchors.fill: parent
            tapAllowed: homeRoot.actionsEnabled
            onActivity: homeRoot.activity()
            onContact: homeRoot.contact(down)
            onTapped: homeRoot.vmpcClicked()
        }
    }

    Rectangle {
        width: 296; height: 58; radius: 8
        color: maP.pressed ? "#1d2a36" : "#12181f"
        border.width: 1
        border.color: (padwolfStatus === "运行中"
                       || padwolfStatus === "启动中…" || padwolfStatus === "停止中…")
                      ? "#2e5d43" : "#22303d"

        Text {
            objectName: "padwolfName"
            anchors.left: parent.left
            anchors.leftMargin: 16
            anchors.verticalCenter: parent.verticalCenter
            text: "Padwolf"
            color: "#e6f0f6"
            font.pixelSize: 19
            font.bold: true
        }
        Column {
            objectName: "padwolfRight"
            anchors.right: parent.right
            anchors.rightMargin: 16
            anchors.verticalCenter: parent.verticalCenter
            spacing: 2
            width: Math.min(Math.max(pwState.implicitWidth, pwPort.implicitWidth), 92)
            Text {
                id: pwState
                width: parent.width
                horizontalAlignment: Text.AlignRight
                text: padwolfStatus
                color: padwolfColor
                font.pixelSize: 12
                elide: Text.ElideRight
            }
            Text {
                id: pwPort
                width: parent.width
                horizontalAlignment: Text.AlignRight
                text: padwolfAddr
                color: padwolfAddrColor
                font.pixelSize: 15
                font.bold: true
                elide: Text.ElideRight
            }
        }
        TapArea {
            id: maP
            anchors.fill: parent
            tapAllowed: homeRoot.actionsEnabled
            onActivity: homeRoot.activity()
            onContact: homeRoot.contact(down)
            onTapped: homeRoot.padwolfClicked()
        }
    }


        } // Column
    } // Flickable

    Text {
        anchors.bottom: parent.bottom
        anchors.bottomMargin: 8
        anchors.horizontalCenter: parent.horizontalCenter
        width: 296
        horizontalAlignment: Text.AlignHCenter
        visible: idleOn
        text: idleText
        color: "#46606f"
        font.pixelSize: 9
    }
}
