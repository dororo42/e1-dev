import QtQuick 2.9

// Right-swipe tools page: FTP + PicoLoop.  The model and status functions are
// provided by main.qml, so adding a tool does not reflow this layout.
Item {
    width: 320
    height: 320

    property var toolsModel: null
    property string titleText: "工具"
    property var statusFor: null
    property var colorFor: null
    property var activeFor: null
    property var dimFor: null
    property string errorText: ""

    signal toolActivated(string key)
    signal activity()

    MouseArea {
        anchors.fill: parent
        z: -1
        onClicked: activity()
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
        text: "点一项即可启用 / 打开"
        color: "#5c7484"
        font.pixelSize: 9
    }

    ListView {
        x: 12; y: 52
        width: 296; height: 222
        clip: true
        spacing: 8
        model: toolsModel
        delegate: Rectangle {
            width: 296; height: 58; radius: 8
            color: rowMa.pressed ? "#1d2a36" : "#12181f"
            border.width: 1
            border.color: (activeFor && activeFor(model.toolKey)) ? "#2e5d43" : "#22303d"
            opacity: (dimFor && dimFor(model.toolKey)) ? 0.6 : 1

            MouseArea {
                id: rowMa
                anchors.fill: parent
                onClicked: { activity(); toolActivated(model.toolKey) }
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
                text: statusFor ? statusFor(model.toolKey) : ""
                color: colorFor ? colorFor(model.toolKey) : "#8fa3b5"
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
        visible: errorText !== ""
        text: errorText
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
