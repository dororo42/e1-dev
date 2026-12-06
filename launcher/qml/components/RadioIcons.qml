import QtQuick 2.9

// Two small status glyphs pinned to the launcher's top-right corner
// (Bluetooth left, WiFi right on one row).  View only: main.qml owns the
// state and the "bring it up" action.  A tap on an off service starts it; a
// tap on an enabled one just reports the current state (never disconnects).
Item {
    id: radio
    width: 42
    height: 20

    property string wifiState: "off"   // connected|ready|starting|off|absent|error
    property string btState: "off"
    property string wifiTip: ""
    property string btTip: ""

    signal tapped(string kind)
    signal activity()
    signal contact(bool down)

    // connected=green, enabled but not linked=amber, off/absent=gray, error=red
    function tone(state) {
        if (state === "connected") return "green";
        if (state === "ready" || state === "starting") return "amber";
        if (state === "error") return "red";
        return "gray";
    }

    Row {
        anchors.fill: parent
        spacing: 2

        Image {
            id: btImg
            width: 20; height: 20
            smooth: true
            fillMode: Image.PreserveAspectFit
            source: "radio/bt-" + radio.tone(radio.btState) + ".png"
            TapArea {
                anchors.fill: parent
                onActivity: radio.activity()
                onContact: radio.contact(down)
                onTapped: radio.tapped("bt")
            }
        }
        Image {
            id: wifiImg
            width: 20; height: 20
            smooth: true
            fillMode: Image.PreserveAspectFit
            source: "radio/wifi-" + radio.tone(radio.wifiState) + ".png"
            TapArea {
                anchors.fill: parent
                onActivity: radio.activity()
                onContact: radio.contact(down)
                onTapped: radio.tapped("wifi")
            }
        }
    }
}
