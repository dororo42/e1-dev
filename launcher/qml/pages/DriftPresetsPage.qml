import QtQuick 2.9
import "../components"

// Drift preset submenu.  Opened by tapping the Drift row on HomePage.
// Top header is "Preset"; each preset is a 58 px row (same geometry as
// HomePage and ToolsPage buttons) inside a scrollable Flickable.
Item {
    id: presetsRoot
    property bool actionsEnabled: true
    property var presets: [
        { name: "Hull Storm", blurb: "Rain · below" },
        { name: "Planetfall", blurb: "Wind · brook" },
        { name: "Contact", blurb: "Space Whale · Plasma" },
        { name: "Green Sector", blurb: "Brook · rain" },
        { name: "Canopy Dark", blurb: "Rain · brook" },
        { name: "Drift Orbit", blurb: "Mars Wind · Life Support" },
        { name: "Atmospheric Cruise", blurb: "Thruster · Life Support" }
    ]
    signal contact(bool down)
    signal activity()
    signal back()
    signal presetPicked(string name)
    width: 320
    height: 320

    TapArea {
        anchors.fill: parent
        z: -1
        onActivity: presetsRoot.activity()
        onContact: presetsRoot.contact(down)
    }

    Text {
        id: title
        objectName: "presetTitle"
        anchors.top: parent.top
        anchors.topMargin: 8
        anchors.horizontalCenter: parent.horizontalCenter
        text: "Preset"
        color: "#00e5ff"
        font.pixelSize: 20
        font.bold: true
    }

    Text {
        objectName: "presetBack"
        anchors.right: parent.right
        anchors.rightMargin: 12
        anchors.verticalCenter: title.verticalCenter
        text: "返回"
        color: "#5c7484"
        font.pixelSize: 11
        TapArea {
            anchors.fill: parent
            tapAllowed: presetsRoot.actionsEnabled
            onActivity: presetsRoot.activity()
            onContact: presetsRoot.contact(down)
            onTapped: presetsRoot.back()
        }
    }

    Flickable {
        id: presetFlick
        objectName: "presetFlick"
        y: 44; width: 320; height: 276
        contentWidth: 320; contentHeight: presets.count * 58 + (presets.count - 1) * 8 + 8
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        onMovementStarted: presetsRoot.activity()
        onDragEnded: presetsRoot.activity()

        Column {
            x: 12; y: 0; width: 296; spacing: 8
            Repeater {
                id: presets
                model: presetsRoot.presets
                delegate: Rectangle {
                    objectName: "presetRow"
                    width: 296; height: 58; radius: 8
                    color: rowMa.pressed ? "#1d2a36" : "#12181f"
                    border.width: 1
                    border.color: "#22303d"

                    TapArea {
                        id: rowMa
                        anchors.fill: parent
                        tapAllowed: presetsRoot.actionsEnabled
                        onActivity: presetsRoot.activity()
                        onContact: presetsRoot.contact(down)
                        onTapped: presetsRoot.presetPicked(modelData.name)
                    }

                    Text {
                        anchors.left: parent.left
                        anchors.leftMargin: 16
                        anchors.verticalCenter: parent.verticalCenter
                        text: modelData.name
                        color: "#e6f0f6"
                        font.pixelSize: 17
                        font.bold: true
                        width: 176
                        elide: Text.ElideRight
                    }
                    Text {
                        anchors.right: parent.right
                        anchors.rightMargin: 12
                        anchors.verticalCenter: parent.verticalCenter
                        text: modelData.blurb
                        color: "#5c7484"
                        font.pixelSize: 9
                        width: 96
                        elide: Text.ElideRight
                    }
                }
            }
        }
    }
}
