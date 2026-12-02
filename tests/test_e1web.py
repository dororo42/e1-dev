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
        self.env = dict(os.environ)
        self.env["E1_TONE_FILE"] = str(self.tone_file)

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
        self.assertIn("START", body)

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
        status, _, body = self.api(
            f"GET /tone?token={TOKEN} HTTP/1.1\r\nHost: e1\r\n\r\n".encode()
        )
        self.assertEqual(status, 200)
        self.assertIn("<textarea", body)
        self.assertIn("/api/tone?csrf=", body)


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
