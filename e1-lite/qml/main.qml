import QtQuick 2.9
import QtQuick.Window 2.2

Window {
    visible: true
    width: 320
    height: 320
    title: "E1 Lite"
    color: "#101010"
    flags: Qt.FramelessWindowHint

    property string page: "home"
    property string scene: "music"
    property bool recording: false
    property string currentFile: ""

    function api(path, cb) {
        var xhr = new XMLHttpRequest();
        xhr.open("GET", "http://127.0.0.1:18081" + path, true);
        xhr.onreadystatechange = function () {
            if (xhr.readyState === XMLHttpRequest.DONE && xhr.status === 200) {
                try { cb(JSON.parse(xhr.responseText)); } catch (e) { cb({}); }
            }
        };
        xhr.send();
    }

    function refreshStatus() {
        api("/api/status", function (j) {
            recording = j.recording === true;
            currentFile = j.file || "";
            if (j.scene) scene = j.scene;
        });
    }

    function startRecord(s) {
        api("/api/record?action=start&scene=" + s, function (j) { refreshStatus(); });
    }

    function stopRecord() {
        api("/api/record?action=stop", function (j) { refreshStatus(); });
    }

    Timer {
        interval: 2000
        running: true
        repeat: true
        onTriggered: refreshStatus()
    }

    Component.onCompleted: refreshStatus()

    Rectangle {
        anchors.fill: parent
        color: "#101010"

        Text {
            id: title
            anchors.top: parent.top
            anchors.left: parent.left
            anchors.right: parent.right
            height: 40
            text: page === "home" ? "录音笔" : (page === "scenes" ? "录音场景" : (page === "settings" ? "本机设置" : "录音文件"))
            color: "#ffffff"
            font.pixelSize: 18
            horizontalAlignment: Text.AlignHCenter
            verticalAlignment: Text.AlignVCenter
        }

        MouseArea {
            anchors.top: parent.top
            anchors.left: parent.left
            width: 40
            height: 40
            onClicked: page = "home"
        }

        Loader {
            anchors.top: title.bottom
            anchors.bottom: parent.bottom
            anchors.left: parent.left
            anchors.right: parent.right
            sourceComponent: page === "home" ? homeComp : (page === "scenes" ? scenesComp : (page === "settings" ? settingsComp : filesComp))
        }
    }

    Component {
        id: homeComp
        Item {
            Column {
                anchors.centerIn: parent
                spacing: 14
                BigButton { text: "录音场景"; onClicked: page = "scenes" }
                BigButton { text: "本机设置"; onClicked: page = "settings" }
                BigButton { text: "录音文件"; onClicked: page = "files" }
                Text {
                    text: recording ? "正在录音: " + scene : "待机"
                    color: recording ? "#ff6666" : "#888888"
                    font.pixelSize: 14
                }
            }
        }
    }

    Component {
        id: scenesComp
        Item {
            Column {
                anchors.centerIn: parent
                spacing: 10
                BigButton { text: "音乐/鸟鸣"; onClicked: startRecord("music") }
                BigButton { text: "会议"; onClicked: startRecord("meeting") }
                BigButton { text: "采访"; onClicked: startRecord("interview") }
                BigButton { text: "备忘"; onClicked: startRecord("memo") }
                BigButton { text: recording ? "停止录音" : "未录音"; onClicked: stopRecord() }
            }
        }
    }

    Component {
        id: filesComp
        Item {
            property var files: []
            function reload() {
                api("/api/files", function (j) { files = j.files || []; });
            }
            Component.onCompleted: reload()

            ListView {
                anchors.fill: parent
                anchors.margins: 8
                model: parent.files
                delegate: Item {
                    width: 304
                    height: 40
                    Rectangle {
                        anchors.fill: parent
                        color: "#222222"
                        Text {
                            anchors.left: parent.left
                            anchors.leftMargin: 8
                            anchors.verticalCenter: parent.verticalCenter
                            text: modelData.name
                            color: "#dddddd"
                            font.pixelSize: 13
                        }
                        MouseArea {
                            anchors.fill: parent
                            onClicked: api("/api/play?file=" + encodeURIComponent(modelData.path), function () {})
                        }
                    }
                }
            }
        }
    }

    Component {
        id: settingsComp
        Item {
            Column {
                anchors.centerIn: parent
                spacing: 10
                BigButton { text: "音量 +"; onClicked: api("/api/settings?key=volume&value=80", function () {}) }
                BigButton { text: "音量 -"; onClicked: api("/api/settings?key=volume&value=40", function () {}) }
                BigButton { text: "亮度 +"; onClicked: api("/api/settings?key=brightness&value=75", function () {}) }
                BigButton { text: "亮度 -"; onClicked: api("/api/settings?key=brightness&value=40", function () {}) }
                Text { text: "软音源 / picoloop 后续接入"; color: "#888888"; font.pixelSize: 12 }
            }
        }
    }

}
