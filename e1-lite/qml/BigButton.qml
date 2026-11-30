import QtQuick 2.9

Rectangle {
    width: 200
    height: 38
    color: "#2a2a2a"
    radius: 4

    property alias text: label.text
    signal clicked()

    Text {
        id: label
        anchors.centerIn: parent
        color: "#eeeeee"
        font.pixelSize: 16
    }

    MouseArea {
        anchors.fill: parent
        onClicked: parent.clicked()
    }
}
