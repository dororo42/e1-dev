import QtQuick 2.9

// A lightweight destination label shown while the horizontal Flickable is
// being dragged.  The pages themselves already slide (live preview); this
// makes the destination explicit without adding another page loader.
Item {
    width: 320
    height: 320
    visible: moving
    opacity: Math.min(1, Math.abs(offset - 320) / 80)

    property bool moving: false
    property real offset: 320

    Text {
        anchors.horizontalCenter: parent.horizontalCenter
        y: 292
        text: offset < 320 ? "工具  →" : "←  启动器"
        color: "#00e5ff"
        font.pixelSize: 10
        font.bold: true
    }
}
