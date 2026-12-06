"""e1web api.sh 与 BLE MIDI 桥接脚本的本地行为测试（不接触设备）。

api.sh 测试通过临时 BASE 目录 + status.sh/control.sh 桩驱动真实 HTTP 请求；
桥接重连测试用桩 bluetoothctl 验证 bluetoothctl 退出后脚本会重新拉起它。
"""

import json
import os
import pathlib
import shutil
import signal
import subprocess
import tempfile
import time
import unittest

REPO = pathlib.Path(__file__).resolve().parent.parent
API_SH = REPO / "e1web" / "api.sh"
BRIDGE_SH = REPO / "picoloop-e1" / "tools" / "e1-ble-midi-bridge.sh"
BRIDGE_FILTER = REPO / "picoloop-e1" / "tools" / "e1-ble-midi-filter.awk"
TOKEN = "a1b2c3d4e5f60718293a4b5c6d7e8f90"


def run_api(base: pathlib.Path, request: bytes, env: dict | None = None) -> tuple[int, dict, str]:
    proc = subprocess.run(
        ["bash", str(API_SH), str(base)],
        input=request,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=15,
        env=env,
    )
    out = proc.stdout
    head, _, body = out.partition(b"\r\n\r\n")
    lines = head.split(b"\r\n")
    status = int(lines[0].split(b" ")[1])
    headers = {}
    for line in lines[1:]:
        k, _, v = line.partition(b":")
        headers[k.strip().lower().decode()] = v.strip().decode()
    return status, headers, body.decode("utf-8", "replace")


class ApiAuthTests(unittest.TestCase):
    def setUp(self):
        self.base = pathlib.Path(tempfile.mkdtemp(prefix="e1web-test-"))
        (self.base / "token").write_text(TOKEN + "\n")
        (self.base / "status.sh").write_text(
            "#!/bin/sh\nprintf 'picoloop_pid=1\\nlast_trigger=66 64 0\\n'\n"
        )
        (self.base / "control.sh").write_text(
            "#!/bin/sh\nprintf 'stub %s\\n' \"$1\"\n"
        )
        self.tone_file = self.base / "tone-live.conf"
        self.map_file = self.base / "map-live.conf"
        self.state_file = self.base / "state.json"
        self.cmd_fifo = self.base / "cmd.fifo"
        os.mkfifo(self.cmd_fifo)
        self.env = dict(os.environ)
        self.env["E1_TONE_FILE"] = str(self.tone_file)
        self.env["E1_MAP_FILE"] = str(self.map_file)
        self.env["E1_STATE_FILE"] = str(self.state_file)
        self.env["E1_CMD_FIFO"] = str(self.cmd_fifo)

    def tearDown(self):
        shutil.rmtree(self.base, ignore_errors=True)

    def api(self, request: bytes):
        return run_api(self.base, request, env=self.env)

    def test_get_status_without_token_returns_login_form(self):
        status, _, body = run_api(
            self.base, b"GET /api/status HTTP/1.1\r\nHost: e1\r\n\r\n"
        )
        self.assertEqual(status, 200)
        self.assertIn("Token:", body)

    def test_get_status_with_token_returns_json(self):
        status, _, body = run_api(
            self.base,
            f"GET /api/status?token={TOKEN} HTTP/1.1\r\nHost: e1\r\n\r\n".encode(),
        )
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body), {"picoloop_pid": "1", "last_trigger": "66 64 0"})

    def test_empty_token_fails_closed(self):
        (self.base / "token").write_text("")
        status, _, body = self.api(
            b"GET /api/status?token= HTTP/1.1\r\nHost: e1\r\n\r\n"
        )
        self.assertEqual(status, 503)
        self.assertEqual(body, "no_token")

    def test_token_in_path_rejects_external_redirect(self):
        status, _, body = self.api(
            f"GET /{TOKEN}//evil.example HTTP/1.1\r\nHost: e1\r\n\r\n".encode()
        )
        self.assertEqual(status, 400)
        self.assertIn("bad token path", body)

    def test_token_in_path_sets_cookie_and_redirects(self):
        status, headers, _ = self.api(
            f"GET /{TOKEN} HTTP/1.1\r\nHost: e1\r\n\r\n".encode()
        )
        self.assertEqual(status, 302)
        self.assertEqual(headers["location"], "/")
        self.assertIn(f"e1tok={TOKEN}", headers["set-cookie"])

    def test_token_in_path_with_subpath_redirects_to_subpath(self):
        status, headers, _ = self.api(
            f"GET /{TOKEN}/tone HTTP/1.1\r\nHost: e1\r\n\r\n".encode()
        )
        self.assertEqual(status, 302)
        self.assertEqual(headers["location"], "/tone")

    def test_cookie_session_authenticates_without_query_token(self):
        status, _, body = self.api(
            b"GET /api/status HTTP/1.1\r\nHost: e1\r\n"
            + f"Cookie: e1tok={TOKEN}".encode()
            + b"\r\n\r\n"
        )
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body)["picoloop_pid"], "1")
        status, _, body = self.api(
            b"GET / HTTP/1.1\r\nHost: e1\r\n"
            + f"Cookie: e1tok={TOKEN}; other=1".encode()
            + b"\r\n\r\n"
        )
        self.assertEqual(status, 200)
        self.assertNotIn("Token:", body)
        self.assertIn("E1 Stage", body)

    def test_bt_status_requires_auth(self):
        status, _, body = self.api(b"GET /api/bt HTTP/1.1\r\n\r\n")
        self.assertEqual(status, 401)
        self.assertIn("bad_token", body)

    def test_bt_status_returns_json(self):
        status, _, body = self.api(
            b"GET /api/bt HTTP/1.1\r\nCookie: e1tok=" + TOKEN.encode() + b"\r\n\r\n"
        )
        self.assertEqual(status, 200)
        data = json.loads(body)
        self.assertIn("connected", data)
        self.assertIn("mac", data)

    def test_presets_requires_auth(self):
        status, _, body = self.api(b"GET /api/presets HTTP/1.1\r\n\r\n")
        self.assertEqual(status, 401)

    def test_wrong_cookie_is_rejected(self):
        status, _, body = self.api(
            b"GET /api/status HTTP/1.1\r\nHost: e1\r\n"
            b"Cookie: e1tok=deadbeefdeadbeefdeadbeef\r\n\r\n"
        )
        self.assertEqual(status, 200)
        self.assertIn("Token:", body)

    def test_control_post_without_csrf_is_forbidden(self):
        status, _, body = run_api(
            self.base,
            b"POST /api/control HTTP/1.1\r\nContent-Length: 11\r\n\r\naction=start",
        )
        self.assertEqual(status, 403)
        self.assertIn("bad_csrf", body)

    def test_control_post_with_csrf_invokes_control(self):
        payload = f"action=restart&csrf={TOKEN}".encode()
        request = (
            b"POST /api/control HTTP/1.1\r\nContent-Length: "
            + str(len(payload)).encode()
            + b"\r\n\r\n"
            + payload
        )
        status, _, body = run_api(self.base, request)
        self.assertEqual(status, 200)
        data = json.loads(body)
        self.assertEqual(data["action"], "restart")
        self.assertIn("stub restart", data["result"])

    def test_control_json_escapes_quotes_and_backslashes(self):
        (self.base / "control.sh").write_text(
            "#!/bin/sh\nprintf 'stub \"quoted\" \\\\ path\\n'\n"
        )
        payload = b"action=start&csrf=" + TOKEN.encode()
        request = (
            b"POST /api/control HTTP/1.1\r\nContent-Length: "
            + str(len(payload)).encode()
            + b"\r\n\r\n"
            + payload
        )
        status, _, body = self.api(request)
        self.assertEqual(status, 200)
        data = json.loads(body)
        self.assertIn('stub "quoted"', data["result"])

    def test_get_tone_without_token_is_unauthorized(self):
        status, _, body = self.api(b"GET /api/tone HTTP/1.1\r\n\r\n")
        self.assertEqual(status, 401)
        self.assertIn("bad_token", body)

    def test_get_tone_with_token_returns_defaults(self):
        status, _, body = self.api(
            f"GET /api/tone?token={TOKEN} HTTP/1.1\r\n\r\n".encode()
        )
        self.assertEqual(status, 200)
        self.assertIn("osc1=0", body)
        self.assertIn("vol=127", body)
        self.assertIn("trig_time=0", body)

    def test_post_tone_without_csrf_is_forbidden(self):
        payload = b"vol=99"
        request = (
            b"POST /api/tone HTTP/1.1\r\nContent-Length: "
            + str(len(payload)).encode()
            + b"\r\n\r\n"
            + payload
        )
        status, _, body = self.api(request)
        self.assertEqual(status, 403)
        self.assertIn("bad_csrf", body)
        self.assertFalse(self.tone_file.exists())

    def test_post_tone_with_csrf_writes_live_and_backup(self):
        payload = "osc1=2\nvol=80\n".encode()
        request = (
            b"POST /api/tone?csrf=" + TOKEN.encode() + b" HTTP/1.1\r\nContent-Length: "
            + str(len(payload)).encode()
            + b"\r\n\r\n"
            + payload
        )
        status, _, body = self.api(request)
        self.assertEqual(status, 200)
        self.assertTrue(json.loads(body)["ok"])
        self.assertIn("osc1=2", self.tone_file.read_text())
        self.assertIn("vol=80", self.tone_file.read_text())
        backup = (self.base / "tone.conf").read_text()
        self.assertIn("osc1=2", backup)
        # engine hot-reload contract: GET now returns the saved values
        status, _, body = self.api(
            f"GET /api/tone?token={TOKEN} HTTP/1.1\r\n\r\n".encode()
        )
        self.assertEqual(status, 200)
        self.assertIn("vol=80", body)

    def test_tone_page_requires_token_and_renders_editor(self):
        status, _, body = self.api(b"GET /tone HTTP/1.1\r\nHost: e1\r\n\r\n")
        self.assertEqual(status, 200)
        self.assertIn("Token:", body)
        # query token on an HTML page is promoted to a cookie session
        status, headers, _ = self.api(
            f"GET /tone?token={TOKEN} HTTP/1.1\r\nHost: e1\r\n\r\n".encode()
        )
        self.assertEqual(status, 302)
        self.assertIn(f"e1tok={TOKEN}", headers["set-cookie"])
        status, _, body = self.api(
            b"GET /tone HTTP/1.1\r\nHost: e1\r\n"
            + f"Cookie: e1tok={TOKEN}".encode()
            + b"\r\n\r\n"
        )
        self.assertEqual(status, 200)
        self.assertIn("<textarea", body)
        self.assertIn("/api/tone?csrf=", body)


class StageApiTests(unittest.TestCase):
    def setUp(self):
        self.base = pathlib.Path(tempfile.mkdtemp(prefix="e1stage-"))
        (self.base / "token").write_text(TOKEN + "\n")
        (self.base / "status.sh").write_text("#!/bin/sh\nprintf 'x=1\\n'\n")
        (self.base / "control.sh").write_text("#!/bin/sh\nprintf 'stub %s\\n' \"$1\"\n")
        self.cmd_fifo = self.base / "cmd.fifo"
        os.mkfifo(self.cmd_fifo)
        self.state_file = self.base / "state.json"
        self.env = dict(os.environ)
        self.env["E1_CMD_FIFO"] = str(self.cmd_fifo)
        self.env["E1_STATE_FILE"] = str(self.state_file)
        self.env["E1_MAP_FILE"] = str(self.base / "map-live.conf")

    def tearDown(self):
        shutil.rmtree(self.base, ignore_errors=True)

    def api(self, request: bytes):
        return run_api(self.base, request, env=self.env)

    def read_fifo_line(self, reader, timeout=10):
        import threading

        got = []

        def rd():
            with open(self.cmd_fifo, "r") as f:
                got.append(f.readline())

        th = threading.Thread(target=rd, daemon=True)
        th.start()
        request = reader()
        status, _, body = self.api(request)
        th.join(timeout)
        return status, body, (got[0].strip() if got else None)

    def test_state_requires_auth(self):
        status, _, body = self.api(b"GET /api/state HTTP/1.1\r\nHost: e1\r\n\r\n")
        self.assertEqual(status, 401)

    def test_state_returns_engine_json(self):
        self.state_file.write_text('{"seq":7,"playing":1,"bpm":120}')
        status, _, body = self.api(
            f"GET /api/state HTTP/1.1\r\nHost: e1\r\nCookie: e1tok={TOKEN}\r\n\r\n".encode()
        )
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body)["seq"], 7)

    def test_state_missing_file_reports_no_state(self):
        status, _, body = self.api(
            f"GET /api/state HTTP/1.1\r\nHost: e1\r\nCookie: e1tok={TOKEN}\r\n\r\n".encode()
        )
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body)["error"], "no_state")

    def test_cmd_requires_csrf(self):
        payload = b"play 1"
        status, _, body = self.api(
            b"POST /api/cmd HTTP/1.1\r\nContent-Length: "
            + str(len(payload)).encode()
            + b"\r\n\r\n"
            + payload
        )
        self.assertEqual(status, 403)

    def test_cmd_line_reaches_fifo(self):
        def req():
            payload = b"step 0 4 1"
            return (
                b"POST /api/cmd?csrf=" + TOKEN.encode() + b" HTTP/1.1\r\nContent-Length: "
                + str(len(payload)).encode()
                + b"\r\n\r\n"
                + payload
            )

        status, body, line = self.read_fifo_line(req)
        self.assertEqual(status, 200)
        self.assertTrue(json.loads(body)["ok"])
        self.assertEqual(line, "step 0 4 1")

    def test_cmd_without_fifo_reader_returns_promptly(self):
        # A stopped engine means nobody opens the FIFO. The HTTP response must
        # still finish and must not inherit the inetd socket into the writer.
        payload = b"play 1"
        request = (
            b"POST /api/cmd?csrf=" + TOKEN.encode() + b" HTTP/1.1\r\nContent-Length: "
            + str(len(payload)).encode() + b"\r\n\r\n" + payload
        )
        status, _, body = self.api(request)
        self.assertEqual(status, 200)
        self.assertTrue(json.loads(body)["ok"])

    def test_home_serves_stage_console_with_cookie(self):
        status, _, body = self.api(
            f"GET / HTTP/1.1\r\nHost: e1\r\nCookie: e1tok={TOKEN}\r\n\r\n".encode()
        )
        self.assertEqual(status, 200)
        self.assertIn("E1 Stage", body)
        self.assertIn("/api/cmd?csrf=", body)
        self.assertIn("/api/state", body)

    def test_legacy_query_token_promoted_to_cookie(self):
        status, headers, _ = self.api(
            f"GET /?token={TOKEN} HTTP/1.1\r\nHost: e1\r\n\r\n".encode()
        )
        self.assertEqual(status, 302)
        self.assertIn(f"e1tok={TOKEN}", headers["set-cookie"])
        self.assertEqual(headers["location"], "/")

    def test_map_endpoints(self):
        status, _, body = self.api(
            f"GET /api/map HTTP/1.1\r\nHost: e1\r\nCookie: e1tok={TOKEN}\r\n\r\n".encode()
        )
        self.assertEqual(status, 200)
        self.assertIn("pad_base=52", body)
        self.assertIn("cc_first=30", body)
        self.assertIn("knobcc1=30", body)
        self.assertIn("padtone1=-1", body)
        self.assertIn("btn_cc_play=27", body)
        self.assertIn("btn_cc_stop=28", body)
        self.assertIn("knob7=fx_depth", body)
        self.assertIn("knob8=fx_speed", body)
        self.assertIn("knob1=bpm", body)
        payload = b"pad_base=36 pad_mode=1"
        status, _, body = self.api(
            b"POST /api/map?csrf=" + TOKEN.encode() + b" HTTP/1.1\r\nContent-Length: "
            + str(len(payload)).encode()
            + b"\r\n\r\n"
            + payload
        )
        self.assertEqual(status, 200)
        self.assertIn("pad_base=36", (self.base / "map-live.conf").read_text())

    def test_style_css_served_without_auth(self):
        status, headers, body = self.api(b"GET /style.css HTTP/1.1\r\nHost: e1\r\n\r\n")
        self.assertEqual(status, 200)
        self.assertIn("text/css", headers["content-type"])
        self.assertIn("[data-theme=light]", body)
        self.assertIn("[data-theme=cyber]", body)
        self.assertIn("--acc", body)

    def test_pages_link_shared_theme(self):
        for path in (b"/", b"/tone", b"/map"):
            status, _, body = self.api(
                b"GET " + path + b" HTTP/1.1\r\nHost: e1\r\n"
                + f"Cookie: e1tok={TOKEN}".encode()
                + b"\r\n\r\n"
            )
            self.assertEqual(status, 200, path)
            self.assertIn("/style.css", body)
            self.assertIn("e1theme", body)

    def test_home_has_bpm_number_spinner(self):
        status, _, body = self.api(
            f"GET / HTTP/1.1\r\nHost: e1\r\nCookie: e1tok={TOKEN}\r\n\r\n".encode()
        )
        self.assertEqual(status, 200)
        self.assertIn('id="bpmn" type="number"', body)
        self.assertIn('id="bpmup"', body)
        self.assertIn('id="bpmdn"', body)
        self.assertIn("bpmCommit", body)

    def test_home_has_bt_dropdown_picker(self):
        status, _, body = self.api(
            f"GET / HTTP/1.1\r\nHost: e1\r\nCookie: e1tok={TOKEN}\r\n\r\n".encode()
        )
        self.assertEqual(status, 200)
        self.assertIn('id="btsel"', body)
        self.assertIn('id="btconn"', body)
        self.assertIn('id="bttrust"', body)
        self.assertIn('id="btinfo"', body)
        self.assertIn("/api/bt/devices", body)
        self.assertIn("btSelected", body)
        self.assertIn('id="btscan"', body)

    def test_map_page_renders_pad_table(self):
        status, _, body = self.api(
            f"GET /map HTTP/1.1\r\nHost: e1\r\nCookie: e1tok={TOKEN}\r\n\r\n".encode()
        )
        self.assertEqual(status, 200)
        self.assertIn('id="pads"', body)
        self.assertIn("Pad notes / tone", body)
        self.assertIn("startLearn", body)
        self.assertIn("renderPads", body)
        self.assertIn("CAPTURED", body)
        self.assertIn("learnSeq==null", body)
        self.assertIn('id="src"', body)


class BluetoothDeviceApiTests(unittest.TestCase):
    """Generic BT flow: scan -> list -> pick a device -> connect that MAC."""

    TARGET = "AA:BB:CC:DD:EE:01"
    OTHER = "11:22:33:44:55:66"

    def setUp(self):
        self.base = pathlib.Path(tempfile.mkdtemp(prefix="e1bt-"))
        (self.base / "token").write_text(TOKEN + "\n")
        bindir = self.base / "bin"
        bindir.mkdir()
        stub = bindir / "bluetoothctl"
        stub.write_text(
            "#!/bin/sh\n"
            'case "$*" in *scan*) sleep 3 ;; esac\n'
            "cat <<'XEOF'\n"
            "Agent registered\n"
            "[X]# devices\n"
            f"Device {self.TARGET} Test Pad\n"
            f"Device {self.OTHER} Other Box\n"
            "[X]#\n"
            f"Device {self.TARGET} (public)\n"
            "\tName: Test Pad\n"
            "\tPaired: yes\n"
            "\tTrusted: yes\n"
            "\tConnected: no\n"
            f"Device {self.OTHER} (public)\n"
            "\tName: Other Box\n"
            "\tPaired: no\n"
            "\tTrusted: no\n"
            "\tConnected: no\n"
            "XEOF\n"
        )
        stub.chmod(0o755)
        self.env = dict(os.environ)
        self.env["PATH"] = f"{bindir}{os.pathsep}{self.env['PATH']}"
        self.env["E1_BT_MAC"] = self.TARGET
        self.env["E1_BT_DEVICE_FILE"] = str(self.base / "bt-device.conf")
        self.env["E1_BT_SCAN_PID"] = str(self.base / "bt-scan.pid")
        self.env["E1_BT_SCAN_LOG"] = str(self.base / "bt-scan.log")

    def tearDown(self):
        shutil.rmtree(self.base, ignore_errors=True)

    def api(self, request: bytes):
        return run_api(self.base, request, env=self.env)

    def test_devices_requires_auth(self):
        status, _, body = self.api(b"GET /api/bt/devices HTTP/1.1\r\n\r\n")
        self.assertEqual(status, 401)
        self.assertIn("bad_token", body)

    def test_devices_lists_all_discovered_types(self):
        status, _, body = self.api(
            b"GET /api/bt/devices HTTP/1.1\r\nCookie: e1tok=" + TOKEN.encode() + b"\r\n\r\n"
        )
        self.assertEqual(status, 200)
        data = json.loads(body)
        self.assertIn("scanning", data)
        by_mac = {d["mac"]: d for d in data["devices"]}
        self.assertIn(self.TARGET, by_mac)
        self.assertIn(self.OTHER, by_mac)
        self.assertEqual(by_mac[self.TARGET]["name"], "Test Pad")
        self.assertEqual(by_mac[self.OTHER]["name"], "Other Box")
        self.assertEqual(by_mac[self.TARGET]["paired"], "yes")
        self.assertTrue(by_mac[self.TARGET]["selected"])

    def test_status_reports_selected_mac_and_scanning(self):
        status, _, body = self.api(
            b"GET /api/bt HTTP/1.1\r\nCookie: e1tok=" + TOKEN.encode() + b"\r\n\r\n"
        )
        self.assertEqual(status, 200)
        data = json.loads(body)
        self.assertEqual(data["mac"], self.TARGET)
        self.assertIn("scanning", data)

    def test_connect_with_mac_persists_target(self):
        payload = f"action=connect&mac={self.OTHER}".encode()
        request = (
            b"POST /api/bt?csrf=" + TOKEN.encode() + b" HTTP/1.1\r\nContent-Length: "
            + str(len(payload)).encode() + b"\r\n\r\n" + payload
        )
        status, _, body = self.api(request)
        self.assertEqual(status, 200)
        data = json.loads(body)
        self.assertEqual(data["mac"], self.OTHER)
        conf = (self.base / "bt-device.conf").read_text()
        self.assertIn(f"mac={self.OTHER}", conf)
        # status/GET must follow the persisted selection
        status, _, body = self.api(
            b"GET /api/bt HTTP/1.1\r\nCookie: e1tok=" + TOKEN.encode() + b"\r\n\r\n"
        )
        self.assertEqual(json.loads(body)["mac"], self.OTHER)

    def test_connect_rejects_injected_mac(self):
        payload = b"action=connect&mac=AA:BB:CC:DD:EE:01;reboot"
        request = (
            b"POST /api/bt?csrf=" + TOKEN.encode() + b" HTTP/1.1\r\nContent-Length: "
            + str(len(payload)).encode() + b"\r\n\r\n" + payload
        )
        status, _, body = self.api(request)
        self.assertEqual(status, 400)
        self.assertIn("bad_mac", body)
        self.assertFalse((self.base / "bt-device.conf").exists())

    def test_scan_starts_background_job(self):
        payload = b"action=scan&seconds=3"
        request = (
            b"POST /api/bt?csrf=" + TOKEN.encode() + b" HTTP/1.1\r\nContent-Length: "
            + str(len(payload)).encode() + b"\r\n\r\n" + payload
        )
        status, _, body = self.api(request)
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body)["seconds"], 3)
        status, _, body = self.api(
            b"GET /api/bt/devices HTTP/1.1\r\nCookie: e1tok=" + TOKEN.encode() + b"\r\n\r\n"
        )
        self.assertEqual(status, 200)
        self.assertTrue(json.loads(body)["scanning"])


class ApiJsonSafetyTests(unittest.TestCase):
    def test_status_values_with_backslash_and_quote_yield_valid_json(self):
        base = pathlib.Path(tempfile.mkdtemp(prefix="e1web-json-"))
        try:
            (base / "token").write_text(TOKEN + "\n")
            (base / "status.sh").write_text(
                "#!/bin/sh\ncat <<'XEOF'\n"
                "last_midi=8080\\8942\n"
                'last_trigger=66 "x" 0\n'
                "XEOF\n"
            )
            status, _, body = run_api(
                base,
                f"GET /api/status?token={TOKEN} HTTP/1.1\r\nHost: e1\r\n\r\n".encode(),
            )
            self.assertEqual(status, 200)
            data = json.loads(body)
            self.assertNotIn('"', data["last_trigger"])
            self.assertNotIn("\\", data["last_midi"])
        finally:
            shutil.rmtree(base, ignore_errors=True)


class BridgeReconnectTests(unittest.TestCase):
    def test_bridge_respawns_exited_bluetoothctl(self):
        work = pathlib.Path(tempfile.mkdtemp(prefix="e1bridge-"))
        try:
            bindir = work / "bin"
            bindir.mkdir()
            counter = work / "launches"
            stub = bindir / "bluetoothctl"
            stub.write_text(
                "#!/bin/sh\n"
                f"echo x >> {counter}\n"
                "sleep 1\n"
                "exit 0\n"
            )
            stub.chmod(0o755)
            env = dict(os.environ)
            env["PATH"] = f"{bindir}{os.pathsep}{env['PATH']}"
            env["E1_BRIDGE_BASE"] = str(work)
            env["E1_MIDI_FIFO"] = str(work / "midi.fifo")
            env["E1_MIDI_FILTER"] = str(BRIDGE_FILTER)
            proc = subprocess.Popen(
                ["bash", str(BRIDGE_SH)],
                env=env,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
            deadline = time.time() + 20
            launches = 0
            while time.time() < deadline:
                if counter.exists():
                    launches = counter.read_text().count("x")
                if launches >= 2:
                    break
                time.sleep(0.5)
            os.killpg(os.getpgid(proc.pid), signal.SIGTERM)
            proc.wait(timeout=10)
            self.assertGreaterEqual(
                launches, 2, "bridge did not respawn bluetoothctl after it exited"
            )
        finally:
            shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    unittest.main()


class BleMidiFilterTests(unittest.TestCase):
    """The bridge filter must demux BLE framing and drop aftertouch."""

    SAMPLE = (
        "[CHG] Attribute /org/bluez/hci0/dev_57/service0070/char0071 Value:\n"
        "  80 80 99 3e 7f\n"
        "[CHG] Attribute /org/bluez/hci0/dev_57/service0070/char0071 Value:\n"
        "  80 80 89 3e 40\n"
        "[CHG] Attribute /org/bluez/hci0/dev_57/service0070/char0071 Value:\n"
        "  80 80 d9 2b\n"
        "[CHG] Attribute /org/bluez/hci0/dev_57/service0070/char0071 Value:\n"
        "  80 80 99 3e 7f 89 3e 40\n"
        "[CHG] Attribute /org/bluez/hci0/dev_57/service0070/char0071 Value:\n"
        "  80 80 f0 7f 7f 06 04 f7\n"
        "[CHG] Attribute /org/bluez/hci0/dev_57/service0070/char0071 Value:\n"
        "  80 80 b0 23 40\n"
    )

    def test_reframes_messages_and_drops_pressure(self):
        proc = subprocess.run(
            ["awk", "-v", "want=/service0070/char0071", "-f", str(BRIDGE_FILTER)],
            input=self.SAMPLE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=10,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(
            proc.stdout.splitlines(),
            [
                "8080993e7f",
                "8080893e40",
                "8080993e7f",
                "8080893e40",
                "8080b02340",
            ],
        )
