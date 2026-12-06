import QtQuick 2.9

// A tap must stay within 10 px for the entire press, not just end inside.
// Keep accepting presses while settling so Flickable can still take drags.
MouseArea {
    id: area
    property bool tapAllowed: true
    property bool armed: false
    property point origin
    property bool contactActive: false
    signal tapped()
    signal activity()
    signal contact(bool down)

    function moved(mouse) {
        var p = mapToItem(null, mouse.x, mouse.y)
        var dx = p.x - origin.x
        var dy = p.y - origin.y
        return dx * dx + dy * dy > 100
    }
    function endContact() {
        if (contactActive) { contactActive = false; contact(false) }
        activity()
    }
    onTapAllowedChanged: if (!tapAllowed) armed = false
    onPressed: {
        origin = mapToItem(null, mouse.x, mouse.y)
        armed = tapAllowed
        contactActive = true
        contact(true)
        activity()
    }
    onPositionChanged: {
        if (!pressed) return
        if (moved(mouse)) armed = false
        activity()
    }
    onReleased: { if (moved(mouse)) armed = false; endContact() }
    onCanceled: { armed = false; endContact() }
    onClicked: {
        var accept = armed && tapAllowed
        armed = false
        if (accept) tapped()
    }
}
