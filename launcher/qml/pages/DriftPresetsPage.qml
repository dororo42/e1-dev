import QtQuick 2.9
import "../components"

// Drift preset submenu.  Opened by tapping the Drift row on HomePage while
// Drift is stopped; tapping Drift while running stops it.
// Opaque background prevents the home title from showing through.
// Header is "Preset"; the back row and every preset row are 58 px tall
// (same geometry as HomePage and ToolsPage buttons) inside a scrollable area.
Item {
    id: presetsRoot
    property bool actionsEnabled: true
    property string selectedPreset: ""
    property var presets: [
        { name: "Hull Storm", blurb: "Rain · below" },
        { name: "Planetfall", blurb: "Wind · brook" },
        { name: "Contact", blurb: "Whale · plasma" },
        { name: "Green Sector", blurb: "Brook · rain" },
        { name: "Canopy Dark", blurb: "Rain · brook" },
        { name: "Drift Orbit", blurb: "Mars · vents" },
        { name: "Atmospheric Cruise", blurb: "Engine · vents" }
    ]
    signal contact(bool down)
    signal activity()
    signal back()
    signal presetPicked(string name)
    width: 320
    height: 320

    Rectangle {
        anchors.fill: parent
        color: "#060A07"
    }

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

    Rectangle {
        id: backRow
        objectName: "presetBack"
        x: 12; y: 44; width: 296; height: 58; radius: 8
        color: backMa.pressed ? "#1d2a36" : "#12181f"
        border.width: 1
        border.color: "#22303d"

        TapArea {
            id: backMa
            objectName: "presetBackTap"
            anchors.fill: parent
            tapAllowed: presetsRoot.actionsEnabled
            onActivity: presetsRoot.activity()
            onContact: presetsRoot.contact(down)
            onTapped: presetsRoot.back()
        }
        Text {
            anchors.left: parent.left
            anchors.leftMargin: 16
            anchors.verticalCenter: parent.verticalCenter
            text: "返回"
            color: "#e6f0f6"
            font.pixelSize: 19
            font.bold: true
        }
        Text {
            anchors.right: parent.right
            anchors.rightMargin: 12
            anchors.verticalCenter: parent.verticalCenter
            text: "停止 Drift 请点主菜单"
            color: "#8fa3b5"
            font.pixelSize: 11
        }
    }

    Flickable {
        id: presetFlick
        objectName: "presetFlick"
        y: 110; width: 320; height: 210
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
                    property bool selected: modelData.name === presetsRoot.selectedPreset
                    width: 296; height: 58; radius: 8
                    color: selected ? "#1d3a28" : (rowMa.pressed ? "#1d2a36" : "#12181f")
                    border.width: selected ? 2 : 1
                    border.color: selected ? "#2FE04A" : "#22303d"

                    TapArea {
                        id: rowMa
                        objectName: "presetRowTap"
                        anchors.fill: parent
                        tapAllowed: presetsRoot.actionsEnabled
                        onActivity: presetsRoot.activity()
                        onContact: presetsRoot.contact(down)
                        onTapped: presetsRoot.presetPicked(modelData.name)
                    }

                    Text {
                        anchors.left: parent.left
                        anchors.leftMargin: 14
                        anchors.verticalCenter: parent.verticalCenter
                        text: selected ? "● " + modelData.name : modelData.name
                        color: selected ? "#2FE04A" : "#e6f0f6"
                        font.pixelSize: 16
                        font.bold: true
                        width: 156
                        elide: Text.ElideRight
                    }
                    Text {
                        anchors.right: parent.right
                        anchors.rightMargin: 10
                        anchors.verticalCenter: parent.verticalCenter
                        text: modelData.blurb
                        color: "#8fa3b5"
                        font.pixelSize: 11
                        width: 112
                        horizontalAlignment: Text.AlignRight
                        elide: Text.ElideRight
                    }
                }
            }
        }
    }
}
