import QtQuick 2.9

// Launcher home page.  All state and networking live in main.qml; this file
// only draws the three full-width rows and the status lines.
Item {
    width: 320
    height: 320

    property string statusText: "状态：就绪"
    property string statusKind: "idle"
    property bool idleOn: false
    property string idleText: ""
    property string shuffleText: "未启动"
    property color shuffleColor: "#8fa3b5"

    signal drumClicked()
    signal shuffleClicked()
    signal nativeClicked()
    signal activity()

    MouseArea {
        anchors.fill: parent
        z: -1
        onClicked: activity()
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

    Column {
        id: homeRows
        anchors.top: title.bottom
        anchors.topMargin: 10
        anchors.horizontalCenter: parent.horizontalCenter
        width: 296
        spacing: 8

        Rectangle {
            width: 296; height: 56; radius: 8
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
                onClicked: { activity(); drumClicked() }
            }
        }

        Rectangle {
            width: 296; height: 56; radius: 8
            color: maSh.pressed ? "#1d2a36" : "#12181f"
            border.width: 2
            border.color: "#fbbf24"
            Column {
                anchors.centerIn: parent
                spacing: 2
                Text {
                    anchors.horizontalCenter: parent.horizontalCenter
                    text: "ShuffleDrummer"
                    color: "#fbbf24"
                    font.pixelSize: 19
                    font.bold: true
                }
                Text {
                    anchors.horizontalCenter: parent.horizontalCenter
                    text: shuffleText
                    color: shuffleColor
                    font.pixelSize: 9
                }
            }
            MouseArea {
                id: maSh
                anchors.fill: parent
                onClicked: { activity(); shuffleClicked() }
            }
        }

        Rectangle {
            width: 296; height: 56; radius: 8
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
                onClicked: nativeClicked()
            }
        }
    }

    Column {
        anchors.top: homeRows.bottom
        anchors.topMargin: 10
        anchors.horizontalCenter: parent.horizontalCenter
        width: 296
        spacing: 6

        Text {
            width: parent.width
            horizontalAlignment: Text.AlignHCenter
            text: statusText
            color: statusKind === "ok" ? "#35e07a"
                 : statusKind === "err" ? "#ff8888"
                 : statusKind === "busy" ? "#fbbf24"
                 : "#8fa3b5"
            font.pixelSize: 13
            font.bold: statusKind === "ok"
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
            visible: idleOn
            text: idleText
            color: "#46606f"
            font.pixelSize: 9
        }
    }
}
