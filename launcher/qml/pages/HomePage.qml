import QtQuick 2.9

// Launcher home page.  All state and networking live in main.qml; this file
// only draws one row per project: name on the left, state on the right, same
// geometry and highlight rules as the right-swipe tools page.  Tapping a row
// starts the program, tapping it again stops it (main.qml owns the toggle).
Item {
    width: 320
    height: 320

    property string drumStatus: "未启动"
    property color drumColor: "#8fa3b5"
    property string shuffleStatus: "未启动"
    property color shuffleColor: "#8fa3b5"
    property bool idleOn: false
    property string idleText: ""

    signal drumClicked()
    signal shuffleClicked()
    signal activity()

    MouseArea {
        anchors.fill: parent
        z: -1
        onClicked: activity()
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
        anchors.topMargin: 36
        anchors.horizontalCenter: parent.horizontalCenter
        text: "点一项启用，再点停止"
        color: "#5c7484"
        font.pixelSize: 9
    }

    Rectangle {
        x: 12; y: 52
        width: 296; height: 58; radius: 8
        color: maD.pressed ? "#1d2a36" : "#12181f"
        border.width: 1
        border.color: (drumStatus === "运行中"
                       || drumStatus === "启动中…" || drumStatus === "停止中…")
                      ? "#2e5d43" : "#22303d"

        Text {
            anchors.left: parent.left
            anchors.leftMargin: 16
            anchors.verticalCenter: parent.verticalCenter
            text: "Drummer"
            color: "#e6f0f6"
            font.pixelSize: 22
            font.bold: true
        }
        Text {
            anchors.right: parent.right
            anchors.rightMargin: 16
            anchors.verticalCenter: parent.verticalCenter
            horizontalAlignment: Text.AlignRight
            text: drumStatus
            color: drumColor
            font.pixelSize: 16
            font.bold: true
        }
        MouseArea {
            id: maD
            anchors.fill: parent
            onClicked: { activity(); drumClicked() }
        }
    }

    Rectangle {
        x: 12; y: 118
        width: 296; height: 58; radius: 8
        color: maSh.pressed ? "#1d2a36" : "#12181f"
        border.width: 1
        border.color: (shuffleStatus === "运行中"
                       || shuffleStatus === "启动中…" || shuffleStatus === "停止中…")
                      ? "#2e5d43" : "#22303d"

        Text {
            anchors.left: parent.left
            anchors.leftMargin: 16
            anchors.verticalCenter: parent.verticalCenter
            text: "ShuffleDrummer"
            color: "#e6f0f6"
            font.pixelSize: 22
            font.bold: true
        }
        Text {
            anchors.right: parent.right
            anchors.rightMargin: 16
            anchors.verticalCenter: parent.verticalCenter
            horizontalAlignment: Text.AlignRight
            text: shuffleStatus
            color: shuffleColor
            font.pixelSize: 16
            font.bold: true
        }
        MouseArea {
            id: maSh
            anchors.fill: parent
            onClicked: { activity(); shuffleClicked() }
        }
    }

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
