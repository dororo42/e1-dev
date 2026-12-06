import QtQuick 2.9

// Full-screen QR view.  The bitmap itself is a PBM from the local API; this
// component only paints it and exposes back/refresh.
Item {
    id: qrRoot
    anchors.fill: parent

    property string titleText: "扫码打开"
    property string bits: ""
    property int gridSize: 0

    signal backClicked()
    signal refreshClicked()
    signal activity()
    signal contact(bool down)

    onBitsChanged: qrCanvas.requestPaint()
    onGridSizeChanged: qrCanvas.requestPaint()

    // A short drag preview: while the finger moves right, the whole plate
    // follows a little and the "返回" affordance fades in.
    property real dragX: 0
    property bool dragging: false

    Rectangle {
        anchors.fill: parent
        color: "#0a0e12"
    }

    MouseArea {
        anchors.fill: parent
        z: -1
        onClicked: activity()
        property real startX: 0
        onPressed: { qrRoot.contact(true); activity(); startX = mouse.x; dragging = true }
        onPositionChanged: {
            if (!dragging) return
            var d = mouse.x - startX
            if (d < 0) d = 0
            if (d > 120) d = 120
            dragX = d
        }
        onReleased: {
            qrRoot.contact(false)
            activity()
            dragging = false
            if (dragX > 56) backClicked()
            dragX = 0
        }
        onCanceled: { qrRoot.contact(false); activity(); dragging = false; dragX = 0 }
    }

    Item {
        anchors.fill: parent
        opacity: 1 - dragX / 360
        transform: Translate { x: dragX }

        Rectangle {
            x: 8; y: 2; width: 62; height: 26; radius: 4
            color: maB.pressed ? "#1d2a36" : "#0d1319"
            border.width: 1; border.color: "#2a3b4c"
            Text {
                anchors.centerIn: parent
                text: "返回"
                color: "#e6f0f6"
                font.pixelSize: 12
            }
            TapArea {
                id: maB
                anchors.fill: parent
                onActivity: qrRoot.activity()
                onContact: qrRoot.contact(down)
                onTapped: qrRoot.backClicked()
            }
        }

        Text {
            anchors.top: parent.top
            anchors.topMargin: 7
            anchors.horizontalCenter: parent.horizontalCenter
            width: 180
            horizontalAlignment: Text.AlignHCenter
            text: titleText
            color: "#35e07a"
            font.pixelSize: 12
        }

        Rectangle {
            x: 320 - 8 - 62; y: 2; width: 62; height: 26; radius: 4
            color: maR.pressed ? "#1d2a36" : "#0d1319"
            border.width: 1; border.color: "#2a3b4c"
            Text {
                anchors.centerIn: parent
                text: "刷新"
                color: "#e6f0f6"
                font.pixelSize: 12
            }
            TapArea {
                id: maR
                anchors.fill: parent
                onActivity: qrRoot.activity()
                onContact: qrRoot.contact(down)
                onTapped: qrRoot.refreshClicked()
            }
        }

        Canvas {
            id: qrCanvas
            width: 288; height: 288
            anchors.top: parent.top
            anchors.topMargin: 30
            anchors.horizontalCenter: parent.horizontalCenter
            onPaint: {
                var g = getContext("2d");
                g.fillStyle = "#0a0e12";
                g.fillRect(0, 0, width, height);
                if (gridSize <= 0) return;
                var n = gridSize;
                var cell = Math.floor(Math.min(width, height) / n);
                if (cell < 1) return;
                var off = Math.floor((width - cell * n) / 2);
                g.fillStyle = "#ffffff";
                g.fillRect(off, off, cell * n, cell * n);
                g.fillStyle = "#000000";
                for (var i = 0; i < n * n; i++) {
                    if (bits.charAt(i) === "1")
                        g.fillRect(off + (i % n) * cell, off + Math.floor(i / n) * cell, cell, cell);
                }
            }
        }
    }

    Text {
        anchors.bottom: parent.bottom
        anchors.bottomMargin: 4
        anchors.horizontalCenter: parent.horizontalCenter
        text: dragX > 0 ? "松手返回" : "右滑返回"
        color: "#46606f"
        font.pixelSize: 9
        opacity: dragX > 0 ? 1 : 0.55
    }
}
