"""e1web api.sh 与 BLE MIDI 桥接脚本的本地行为测试（不接触设备）。

api.sh 测试通过临时 BASE 目录 + status.sh/control.sh 桩驱动真实 HTTP 请求；
桥接重连测试用桩 bluetoothctl 验证 bluetoothctl 退出后脚本会重新拉起它。

鉴权口径（与 api.sh 实现一致，勿按旧文档推断）：
  * 合成器/鼓机页面与只读 API 在局域网内开放，不需要 token；
  * 本地写操作（control/cmd/tone/map/bt/drum/launch）由 lan_write_ok 把关：
    必须带 X-E1-Request: 1、Host 为本机 *:18080、Sec-Fetch-Site 非 cross-site、
    Origin 为空或与 Host 同源；没有 token/csrf 参与；
  * token/cookie/csrf 只用于管理类端点（radio/ftp/reader/shuffle/poweroff）。
"""

import json
import os
import pathlib
import re
import shutil
import signal
import subprocess
import tempfile
import threading
import time
import unittest

REPO = pathlib.Path(__file__).resolve().parent.parent
API_SH = REPO / "e1web" / "api.sh"
DRUM_HTML = REPO / "e1web" / "drum.html"
BRIDGE_SH = REPO / "picoloop-e1" / "tools" / "e1-ble-midi-bridge.sh"
BRIDGE_FILTER = REPO / "picoloop-e1" / "tools" / "e1-ble-midi-filter.awk"
MAIN_QML = REPO / "launcher" / "qml" / "main.qml"
TOKEN = "a1b2c3d4e5f60718293a4b5c6d7e8f90"

# A local write as the device's own page sends it. 127.0.0.1 is accepted by
# lan_write_ok without consulting `ip -4 addr`, so the gate is host-independent.
LAN_HEADERS = b"Host: 127.0.0.1:18080\r\nX-E1-Request: 1\r\n"
PLAIN_HEADERS = b"Host: e1\r\n"

STUB_SHUFFLECTL = "#!/bin/sh\nprintf 'running=0\\nroot=/mnt/sdcard/e1-linux/shuffle/webroot\\n'\n"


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


def get(path: bytes, headers: bytes = PLAIN_HEADERS) -> bytes:
    return b"GET " + path + b" HTTP/1.1\r\n" + headers + b"\r\n"


def post(path: bytes, payload: bytes = b"", headers: bytes = LAN_HEADERS) -> bytes:
    return (
        b"POST " + path + b" HTTP/1.1\r\n" + headers
        + b"Content-Length: " + str(len(payload)).encode()
        + b"\r\n\r\n" + payload
    )


def with_funcs(env: dict, **funcs) -> dict:
    """Intercept a command api.sh looks up on PATH.

    api.sh prepends /usr/sbin:/sbin:/usr/bin:/bin to PATH, so a stub directory
    cannot shadow a real host binary (bluetoothctl, pidof). An exported bash
    function wins over PATH lookup, which keeps the stub in charge on any host
    without touching the script under test.
    """
    out = dict(env)
    for name, body in funcs.items():
        out["BASH_FUNC_" + name + "%%"] = "() { " + body + "; }"
    return out


def read_fifo_line(fifo: pathlib.Path, call, timeout=10):
    """Open a FIFO reader, run call() (the HTTP request), return its line.

    A request that writes nothing (validation 4xx) leaves the reader blocked on
    open(). Reap it with a non-blocking write open so it sees EOF and exits;
    otherwise the leaked daemon thread would steal the line from a later
    request on the same FIFO. The open also guarantees EOF for a writer that
    omitted the trailing newline, so readline never hangs.
    """
    got = []

    def rd():
        try:
            with open(fifo, "r") as f:
                got.append(f.readline())
        except OSError:
            pass

    th = threading.Thread(target=rd, daemon=True)
    th.start()
    result = call()
    if not got:
        try:
            fd = os.open(str(fifo), os.O_WRONLY | os.O_NONBLOCK)
            os.close(fd)
        except OSError:
            pass
    th.join(timeout)
    line = got[0].strip() if got else ""
    return result, (line or None)


def find_cc():
    for name in ("cc", "gcc", "clang"):
        path = shutil.which(name)
        if path:
            return path
    return None


class DrumStub:
    """A real process named drumd, so launch_drum_pid() succeeds anywhere.

    api.sh finds the engine with `pidof drumd` + /proc/<pid>/cmdline, so a shell
    script named drumd is not enough (comm stays "sh"). Compile a tiny C stub:
    the tests then never depend on whichever engine the host happens to run.
    """

    def __init__(self, work: pathlib.Path):
        cc = find_cc()
        if not cc:
            raise unittest.SkipTest("no C compiler for the drumd stub")
        src = work / "drumd-stub.c"
        src.write_text("#include <unistd.h>\nint main(void){for(;;)pause();}\n")
        self.exe = work / "drumd"
        subprocess.run(
            [cc, "-O0", str(src), "-o", str(self.exe)],
            check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=120,
        )
        self.proc = subprocess.Popen(
            [str(self.exe)],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            start_new_session=True,
        )

    def close(self):
        self.proc.terminate()
        try:
            self.proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait(timeout=5)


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
        (self.base / "shufflectl.sh").write_text(STUB_SHUFFLECTL)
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

    def test_status_is_lan_open_without_token(self):
        status, _, body = run_api(self.base, get(b"/api/status"))
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body)["picoloop_pid"], "1")

    def test_get_status_with_token_returns_json(self):
        status, _, body = run_api(
            self.base,
            f"GET /api/status?token={TOKEN} HTTP/1.1\r\nHost: e1\r\n\r\n".encode(),
        )
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body), {"picoloop_pid": "1", "last_trigger": "66 64 0"})

    def test_empty_token_fails_closed_on_management(self):
        # An empty token file must not turn management routes into open ones.
        # LAN reads stay open by design; only the token-gated routes fail closed.
        (self.base / "token").write_text("")
        status, _, body = self.api(get(b"/api/shuffle?token="))
        self.assertEqual(status, 401)
        self.assertIn("bad_token", body)
        status, _, body = self.api(post(b"/api/poweroff", b"", LAN_HEADERS))
        self.assertEqual(status, 403)
        self.assertIn("bad_csrf", body)
        status, _, _ = self.api(get(b"/api/status"))
        self.assertEqual(status, 200)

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

    def test_cookie_session_authenticates_management(self):
        status, _, body = self.api(
            get(b"/api/shuffle", b"Host: e1\r\n" + f"Cookie: e1tok={TOKEN}".encode())
        )
        self.assertEqual(status, 200)
        data = json.loads(body)
        self.assertTrue(data["ok"])
        self.assertFalse(data["running"])
        # The synth console is LAN-open and stays explicit even when a drum
        # engine is running on the host (/ follows the active engine).
        status, _, body = self.api(
            get(b"/synth", b"Host: e1\r\n" + f"Cookie: e1tok={TOKEN}; other=1".encode())
        )
        self.assertEqual(status, 200)
        self.assertIn("E1 Stage", body)

    def test_bt_status_is_lan_open(self):
        status, _, body = self.api(get(b"/api/bt"))
        self.assertEqual(status, 200)
        data = json.loads(body)
        self.assertIn("connected", data)
        self.assertIn("mac", data)

    def test_bt_status_returns_json(self):
        status, _, body = self.api(
            b"GET /api/bt HTTP/1.1\r\nCookie: e1tok=" + TOKEN.encode() + b"\r\n\r\n"
        )
        self.assertEqual(status, 200)
        data = json.loads(body)
        self.assertIn("connected", data)
        self.assertIn("mac", data)

    def test_presets_is_lan_open(self):
        status, _, body = self.api(get(b"/api/presets"))
        self.assertEqual(status, 200)
        json.loads(body)

    def test_wrong_cookie_is_rejected_on_management(self):
        status, _, body = self.api(
            get(b"/api/shuffle", b"Host: e1\r\nCookie: e1tok=deadbeefdeadbeefdeadbeef")
        )
        self.assertEqual(status, 401)
        self.assertIn("bad_token", body)

    def test_control_post_without_lan_headers_is_forbidden(self):
        status, _, body = run_api(
            self.base, post(b"/api/control", b"action=start", b"")
        )
        self.assertEqual(status, 403)
        self.assertIn("bad_origin_or_request", body)

    def test_control_post_with_csrf_alone_is_forbidden(self):
        # The synth control route has no token; a leaked csrf value must not
        # substitute for the local-origin gate.
        payload = f"action=start&csrf={TOKEN}".encode()
        status, _, body = run_api(
            self.base, post(b"/api/control", payload, b"Host: e1\r\n")
        )
        self.assertEqual(status, 403)
        self.assertIn("bad_origin_or_request", body)

    def test_control_post_with_lan_headers_invokes_control(self):
        status, _, body = run_api(self.base, post(b"/api/control", b"action=restart"))
        self.assertEqual(status, 200)
        data = json.loads(body)
        self.assertEqual(data["action"], "restart")
        self.assertTrue(data["ok"])
        self.assertIn("stub restart", data["result"])

    def test_control_json_escapes_quotes_and_backslashes(self):
        (self.base / "control.sh").write_text(
            "#!/bin/sh\nprintf 'stub \"quoted\" \\\\ path\\n'\n"
        )
        status, _, body = self.api(post(b"/api/control", b"action=start"))
        self.assertEqual(status, 200)
        data = json.loads(body)
        self.assertIn('stub "quoted"', data["result"])

    def test_get_tone_is_lan_open(self):
        status, _, body = self.api(get(b"/api/tone"))
        self.assertEqual(status, 200)
        self.assertIn("osc1=0", body)

    def test_get_tone_with_token_returns_defaults(self):
        status, _, body = self.api(
            f"GET /api/tone?token={TOKEN} HTTP/1.1\r\n\r\n".encode()
        )
        self.assertEqual(status, 200)
        self.assertIn("osc1=0", body)
        self.assertIn("vol=127", body)
        self.assertIn("trig_time=0", body)

    def test_post_tone_without_lan_headers_is_forbidden(self):
        status, _, body = self.api(post(b"/api/tone", b"vol=99", b""))
        self.assertEqual(status, 403)
        self.assertIn("bad_origin_or_request", body)
        self.assertFalse(self.tone_file.exists())

    def test_post_tone_with_lan_headers_writes_live_and_backup(self):
        payload = b"osc1=2\nvol=80\n"
        status, _, body = self.api(post(b"/api/tone", payload))
        self.assertEqual(status, 200)
        self.assertTrue(json.loads(body)["ok"])
        self.assertIn("osc1=2", self.tone_file.read_text())
        self.assertIn("vol=80", self.tone_file.read_text())
        backup = (self.base / "tone.conf").read_text()
        self.assertIn("osc1=2", backup)
        # engine hot-reload contract: GET now returns the saved values
        status, _, body = self.api(get(b"/api/tone"))
        self.assertEqual(status, 200)
        self.assertIn("vol=80", body)

    def test_tone_page_is_lan_open_and_query_token_promotes_cookie(self):
        status, _, body = self.api(get(b"/tone"))
        self.assertEqual(status, 200)
        self.assertIn("<textarea", body)
        # query token on an HTML page is still promoted to a cookie session
        status, headers, _ = self.api(
            f"GET /tone?token={TOKEN} HTTP/1.1\r\nHost: e1\r\n\r\n".encode()
        )
        self.assertEqual(status, 302)
        self.assertIn(f"e1tok={TOKEN}", headers["set-cookie"])


class LanWriteGateTests(unittest.TestCase):
    """lan_write_ok: the only gate on local writes. Each rejection is explicit."""

    def setUp(self):
        self.base = pathlib.Path(tempfile.mkdtemp(prefix="e1lan-"))
        (self.base / "token").write_text(TOKEN + "\n")
        (self.base / "control.sh").write_text("#!/bin/sh\nprintf 'stub %s\\n' \"$1\"\n")

    def tearDown(self):
        shutil.rmtree(self.base, ignore_errors=True)

    def control(self, headers: bytes):
        return run_api(self.base, post(b"/api/control", b"action=start", headers))

    def test_missing_custom_header_is_rejected(self):
        status, _, body = self.control(b"Host: 127.0.0.1:18080\r\n")
        self.assertEqual(status, 403)
        self.assertIn("bad_origin_or_request", body)

    def test_cross_site_fetch_is_rejected(self):
        status, _, _ = self.control(LAN_HEADERS + b"Sec-Fetch-Site: cross-site\r\n")
        self.assertEqual(status, 403)

    def test_same_site_fetch_is_allowed(self):
        status, _, _ = self.control(LAN_HEADERS + b"Sec-Fetch-Site: same-origin\r\n")
        self.assertEqual(status, 200)

    def test_foreign_host_is_rejected(self):
        # DNS rebinding: the page is served from an attacker domain.
        status, _, _ = self.control(
            b"Host: evil.example:18080\r\nX-E1-Request: 1\r\n"
        )
        self.assertEqual(status, 403)

    def test_host_without_port_is_rejected(self):
        status, _, _ = self.control(b"Host: 127.0.0.1\r\nX-E1-Request: 1\r\n")
        self.assertEqual(status, 403)

    def test_mismatched_origin_is_rejected(self):
        status, _, _ = self.control(LAN_HEADERS + b"Origin: http://evil.example\r\n")
        self.assertEqual(status, 403)

    def test_matching_origin_is_allowed(self):
        status, _, _ = self.control(
            LAN_HEADERS + b"Origin: http://127.0.0.1:18080\r\n"
        )
        self.assertEqual(status, 200)

    def test_localhost_hostname_is_allowed(self):
        status, _, _ = self.control(b"Host: localhost:18080\r\nX-E1-Request: 1\r\n")
        self.assertEqual(status, 200)


class ApiControlContractTests(unittest.TestCase):
    """control.sh exit status and action parsing must survive into the JSON."""

    def setUp(self):
        self.base = pathlib.Path(tempfile.mkdtemp(prefix="e1ctl-"))
        (self.base / "token").write_text(TOKEN + "\n")

    def tearDown(self):
        shutil.rmtree(self.base, ignore_errors=True)

    def control(self, payload: bytes):
        return run_api(self.base, post(b"/api/control", payload))

    def test_failed_control_reports_ok_false(self):
        (self.base / "control.sh").write_text(
            "#!/bin/sh\nprintf 'stub failure %s\\n' \"$1\"\nexit 3\n"
        )
        status, _, body = self.control(b"action=start")
        self.assertEqual(status, 200)
        data = json.loads(body)
        self.assertEqual(data["action"], "start")
        self.assertFalse(data["ok"])
        self.assertIn("stub failure start", data["result"])

    def test_successful_control_reports_ok_true(self):
        (self.base / "control.sh").write_text("#!/bin/sh\nprintf 'started\\n'\n")
        status, _, body = self.control(b"action=stop")
        self.assertEqual(status, 200)
        data = json.loads(body)
        self.assertTrue(data["ok"])
        self.assertEqual(data["result"], "started")

    def test_multiline_result_stays_valid_json(self):
        (self.base / "control.sh").write_text(
            "#!/bin/sh\nprintf 'line one\\nline two\\n'\n"
        )
        status, _, body = self.control(b"action=restart")
        self.assertEqual(status, 200)
        data = json.loads(body)
        self.assertEqual(data["result"], "line one line two")

    def test_action_prefix_is_not_matched(self):
        (self.base / "control.sh").write_text(
            "#!/bin/sh\nprintf 'SHOULD NOT RUN %s\\n' \"$1\"\n"
        )
        for payload in (b"faction=startup", b"action=startup", b"action=", b""):
            status, _, body = self.control(payload)
            self.assertEqual(status, 400, payload)
            self.assertIn("bad_action", body)

    def test_control_result_with_control_chars_is_valid_json(self):
        (self.base / "control.sh").write_text(
            "#!/bin/sh\nprintf 'tab\\there\\r\\n'\n"
        )
        status, _, body = self.control(b"action=start")
        self.assertEqual(status, 200)
        data = json.loads(body)
        self.assertNotIn("\t", data["result"])
        self.assertNotIn("\r", data["result"])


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

    def api(self, request: bytes, env=None):
        return run_api(self.base, request, env=env or self.env)

    def read_fifo_line(self, reader, timeout=10):
        (status, _, body), line = read_fifo_line(self.cmd_fifo, lambda: self.api(reader()))
        return status, body, line

    def test_state_is_lan_open(self):
        self.state_file.write_text('{"seq":3}')
        status, _, body = self.api(get(b"/api/state"))
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body)["seq"], 3)

    def test_state_returns_engine_json(self):
        self.state_file.write_text('{"seq":7,"playing":1,"bpm":120}')
        status, _, body = self.api(
            f"GET /api/state HTTP/1.1\r\nHost: e1\r\nCookie: e1tok={TOKEN}\r\n\r\n".encode()
        )
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body)["seq"], 7)

    def test_state_missing_file_reports_no_state(self):
        status, _, body = self.api(get(b"/api/state"))
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body)["error"], "no_state")

    def test_cmd_without_lan_headers_is_forbidden(self):
        status, _, body = self.api(post(b"/api/cmd", b"play 1", b""))
        self.assertEqual(status, 403)
        self.assertIn("bad_origin_or_request", body)

    def test_cmd_line_reaches_fifo(self):
        status, body, line = self.read_fifo_line(lambda: post(b"/api/cmd", b"step 0 4 1"))
        self.assertEqual(status, 200)
        self.assertTrue(json.loads(body)["ok"])
        self.assertEqual(line, "step 0 4 1")

    def test_cmd_without_fifo_reader_reports_busy(self):
        # A stopped engine means nobody opens the FIFO. The request must end on
        # its own deadline with the one state a client can act on -- busy -- and
        # must not hang the inetd child or invent a sixth status value.
        env = dict(self.env)
        env["E1_CMD_DEADLINE"] = "1"
        started = time.time()
        status, headers, body = self.api(post(b"/api/cmd", b"play 1"), env=env)
        self.assertLess(time.time() - started, 10)
        self.assertEqual(status, 503)
        self.assertEqual(headers["x-e1-status"], "busy")
        data = json.loads(body)
        self.assertFalse(data["ok"])
        self.assertEqual(data["status"], "busy")
        self.assertEqual(data["error"], "engine_busy")
        # The reason stays in the body so a write deadline is still tellable from
        # an engine that is genuinely mid-buffer.
        self.assertEqual(data["detail"], "cmd_write_timeout")

    def test_cmd_with_absent_fifo_reports_busy_and_creates_nothing(self):
        # The one reply worse than busy is a fake success.  With no engine the
        # command path does not exist at all, and an unguarded '>' turned the
        # name into a regular file that nothing reads while /api/cmd answered
        # 200 ok -- observed on E1, not theorised.
        env = dict(self.env)
        env["E1_CMD_FIFO"] = str(self.base / "cmd-absent.fifo")
        started = time.time()
        status, headers, body = self.api(post(b"/api/cmd", b"play 1"), env=env)
        self.assertLess(time.time() - started, 5)
        self.assertEqual(status, 503)
        self.assertEqual(headers["x-e1-status"], "busy")
        data = json.loads(body)
        self.assertFalse(data["ok"])
        self.assertEqual(data["error"], "engine_not_running")
        self.assertEqual(data["detail"], "cmd_fifo_missing")
        self.assertFalse((self.base / "cmd-absent.fifo").exists(),
                         "the endpoint must not invent its own command channel")

    def test_cmd_writer_failure_reports_engine_not_running(self):
        env = dict(self.env)
        env["E1_CMD_FIFO"] = str(self.base)  # a directory: the write fails at once
        status, _, body = self.api(post(b"/api/cmd", b"play 1"), env=env)
        self.assertEqual(status, 503)
        self.assertEqual(json.loads(body)["error"], "engine_not_running")

    def test_synth_serves_stage_console(self):
        status, _, body = self.api(get(b"/synth"))
        self.assertEqual(status, 200)
        self.assertIn("E1 Stage", body)
        self.assertIn("/api/cmd", body)
        self.assertIn("/api/state", body)

    def test_legacy_query_token_promoted_to_cookie(self):
        status, headers, _ = self.api(
            f"GET /?token={TOKEN} HTTP/1.1\r\nHost: e1\r\n\r\n".encode()
        )
        self.assertEqual(status, 302)
        self.assertIn(f"e1tok={TOKEN}", headers["set-cookie"])
        self.assertEqual(headers["location"], "/")

    def test_map_endpoints(self):
        status, _, body = self.api(get(b"/api/map"))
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
        status, _, body = self.api(post(b"/api/map", b"pad_base=36 pad_mode=1"))
        self.assertEqual(status, 200)
        self.assertIn("pad_base=36", (self.base / "map-live.conf").read_text())

    def test_map_post_without_lan_headers_is_forbidden(self):
        status, _, _ = self.api(post(b"/api/map", b"pad_base=36", b""))
        self.assertEqual(status, 403)
        self.assertFalse((self.base / "map-live.conf").exists())

    def test_style_css_served_without_auth(self):
        status, headers, body = self.api(get(b"/style.css"))
        self.assertEqual(status, 200)
        self.assertIn("text/css", headers["content-type"])
        self.assertIn("[data-theme=light]", body)
        self.assertIn("[data-theme=cyber]", body)
        self.assertIn("--acc", body)

    def test_pages_link_shared_theme(self):
        for path in (b"/synth", b"/tone", b"/map"):
            status, _, body = self.api(get(path))
            self.assertEqual(status, 200, path)
            self.assertIn("/style.css", body)
            self.assertIn("e1theme", body)

    def test_synth_has_bpm_number_spinner(self):
        status, _, body = self.api(get(b"/synth"))
        self.assertEqual(status, 200)
        self.assertIn('id="bpmn" type="number"', body)
        self.assertIn('id="bpmup"', body)
        self.assertIn('id="bpmdn"', body)
        self.assertIn("bpmCommit", body)

    def test_synth_has_bt_dropdown_picker(self):
        status, _, body = self.api(get(b"/synth"))
        self.assertEqual(status, 200)
        self.assertIn('id="btsel"', body)
        self.assertIn('id="btconn"', body)
        self.assertIn('id="bttrust"', body)
        self.assertIn('id="btinfo"', body)
        self.assertIn("/api/bt/devices", body)
        self.assertIn("btSelected", body)
        self.assertIn('id="btscan"', body)

    def test_map_page_renders_pad_table(self):
        status, _, body = self.api(get(b"/map"))
        self.assertEqual(status, 200)
        self.assertIn('id="pads"', body)
        self.assertIn("Pad notes / tone", body)
        self.assertIn("startLearn", body)
        self.assertIn("renderPads", body)
        self.assertIn("CAPTURED", body)
        self.assertIn("learnSeq==null", body)
        self.assertIn('id="src"', body)


class CmdDeadlineContractTests(unittest.TestCase):
    """Every control request must give up before its caller does (P1-4).

    The two waits were set independently and both were wrong: /api/cmd held an
    inetd slot for 70 s waiting for a FIFO reader that a stopped engine will
    never open, and the launcher gave /api/launch 75 s -- a number justified by
    a server deadline that this request path never reaches.  A reply that is
    correct but arrives after the operator has left the desk is a failure, and
    the review diff for the next edit looks equally harmless, so the numbers are
    pinned here instead.  Behavioural reach is covered by
    StageApiTests.test_cmd_without_fifo_reader_reports_busy; these gates are
    static on purpose: waiting 10-15 s per test would make the suite slow enough
    to skip.
    """

    def setUp(self):
        self.api = API_SH.read_text(encoding="utf-8", errors="replace")
        self.qml = MAIN_QML.read_text(encoding="utf-8", errors="replace")

    def number(self, src, pattern, label):
        m = re.search(pattern, src)
        self.assertIsNotNone(m, f"{label} not found in source")
        return int(m.group(1))

    def test_cmd_deadline_default_is_short(self):
        self.assertRegex(
            self.api, r"cmd_deadline=\$\{E1_CMD_DEADLINE:-10\}",
            "E1_CMD_DEADLINE must default to 10 s")
        self.assertNotIn("E1_CMD_DEADLINE:-70", self.api,
                         "the 70 s default is what made /synth look frozen")

    def test_cmd_deadline_is_clamped_both_ways(self):
        # Zero or negative would answer busy before the writer is even scheduled;
        # a huge operator value must not resurrect the unbounded hold.
        self.assertRegex(self.api,
                         r'\[ "\$cmd_deadline" -ge 1 \][^\n]*cmd_deadline=10')
        self.assertRegex(self.api,
                         r'\[ "\$cmd_deadline" -le 15 \][^\n]*cmd_deadline=15')

    def test_cmd_requires_a_real_fifo(self):
        # The deadline only means anything if the write target is a pipe; without
        # this guard an idle engine produced a regular file and a 200.
        guard = re.search(r'    /api/cmd\)(.*?)cmd_writer=\$!', self.api, re.S)
        self.assertIsNotNone(guard, "/api/cmd writer section not found")
        self.assertIn('[ ! -p "$CMD_FIFO" ]', guard.group(1),
                      "/api/cmd must refuse a path that is not a FIFO")
        self.assertRegex(self.api, r'fifo_send\(\) \{\n    \[ -p "\$1" \] \|\| return 1',
                         "the drum path's equivalent guard was removed")

    def test_cmd_write_deadline_answers_busy(self):
        m = re.search(r'if \[ "\$cmd_wait" -ge "\$cmd_deadline" \]; then.*?exit 0',
                      self.api, re.S)
        self.assertIsNotNone(m, "deadline branch of /api/cmd is gone")
        body = m.group(0)
        self.assertIn("reply '503'", body)
        self.assertIn('"status":"busy"', body)
        self.assertIn('"error":"engine_busy"', body)
        self.assertIn('cmd_write_timeout"}\' busy', body,
                      "the X-E1-Status argument must be busy, not timeout")
        self.assertNotIn("504", body, "a write deadline is not a new status value")

    def test_launch_ip_wait_is_bounded(self):
        self.assertRegex(
            self.api, r"LAN_IP_WAIT=\$\{E1_LAN_IP_WAIT:-8\}",
            "the address wait should stay at 8 s by default")
        self.assertRegex(self.api, r'\[ "\$LAN_IP_WAIT" -ge 1 \]')
        self.assertRegex(self.api, r'\[ "\$LAN_IP_WAIT" -le 12 \]')

    def qml_launch_block(self):
        m = re.search(r"    function post\(action, m, tries\) \{.*?x\.send\(",
                      self.qml, re.S)
        self.assertIsNotNone(m, "launcher post() request not found in main.qml")
        return m.group(0)

    def test_qml_client_bound_brackets_the_server(self):
        # The launcher only calls /api/launch, whose worst case is the address
        # wait plus the engine start sleeps (stop waits up to 5 s on its own).
        wait_max = self.number(self.api, r'\[ "\$LAN_IP_WAIT" -le (\d+) \]',
                               "LAN_IP_WAIT clamp")
        block = self.qml_launch_block()
        client_ms = self.number(block, r"x\.timeout = (\d+);", "launcher timeout")
        self.assertGreaterEqual(client_ms, (wait_max + 8) * 1000,
                                f"client {client_ms} ms gives up before the "
                                f"server can answer within {wait_max} s + sleeps")
        self.assertLessEqual(client_ms, 30000,
                             "past half a minute the device reads as dead")
        self.assertNotEqual(client_ms, 75000, "the old bound was a guess")

    def test_qml_does_not_retry_unparsed_503(self):
        block = self.qml_launch_block()
        self.assertIn('if (!je || je.error !== "no_lan_ip")', block)
        self.assertIn("never retry it automatically", block)

    def test_build_all_has_no_stray_command(self):
        text = (REPO / "tools" / "build-all.sh").read_text()
        self.assertNotRegex(text, r"^n$")
        self.assertIn('gate_non_pie "$bin"', text)

    def test_log_trimmers_use_exclusive_temp_files(self):
        for rel in (
            "e1web/logcap.sh",
            "e1web/shufflectl.sh",
            "e1web/readerctl.sh",
            "e1web/vmpcctl.sh",
        ):
            text = (REPO / rel).read_text()
            self.assertNotRegex(text, r"/tmp/\.e1[a-z]*cap\.\$\$")
            self.assertNotIn('"$tf.rot.$$"', text)
            if "mktemp" in text:
                self.assertRegex(text, r'\[ -L "\$[^"]+" \] && (?:return 0|continue)')

    def test_shim_wiring_is_exact_and_single(self):
        selfcheck = (REPO / "e1web" / "selfcheck.sh").read_text()
        install = (REPO / "launcher" / "install" / "install.sh").read_text()
        tag = '<script src="/e1-midi-shim.js"></script>'
        self.assertIn(tag, selfcheck)
        self.assertIn(tag, install)
        self.assertIn("grep -cF", selfcheck)
        self.assertIn("grep -cF", install)
        self.assertNotIn("grep -qF 'e1-midi-shim.js'", selfcheck)
        self.assertIn("S20 drift_stack", selfcheck)
        self.assertIn("/api/drift)", selfcheck)
        self.assertIn("aud_*.mp3", selfcheck)

    def test_deploy_webroot_is_gitbash_safe_in_both_modes(self):
        text = (REPO / "experiments" / "e1rs" / "deploy-webroot.sh").read_text()
        self.assertNotIn("python3 -", text)
        self.assertIn("SHIM_HOST=$SHIM", text)
        self.assertIn('TGZ=e1-sd-webroot.tgz.$$', text)
        self.assertIn('if [ "$MODE" = shim-only ]; then', text)
        self.assertIn('SERIAL=${1:-}', text)
        self.assertIn("'')", text)
        self.assertIn('*[!A-Za-z0-9]*) SRC=${1:-}', text)
        self.assertIn('MODE=shim-only sh deploy-webroot.sh [SERIAL]', text)

    def test_midi_fifo_fanout_uses_readiness(self):
        bridge = (REPO / "picoloop-e1" / "tools" / "e1-ble-midi-bridge.sh").read_text()
        shuffle = (REPO / "e1web" / "shufflectl.sh").read_text()
        self.assertIn("FIFO2=${E1_MIDI_FIFO2:-/tmp/e1-shuffle-midi.fifo}", bridge)
        self.assertIn("MIDI_MIRROR=${E1_MIDI_MIRROR:-0}", bridge)
        self.assertIn("MIRROR_FLAG=${E1_MIDI_MIRROR_FLAG:-/mnt/sdcard/e1-linux/e1web/midi-mirror.enable}", bridge)
        self.assertIn("MIRROR_READY=${E1_MIDI_MIRROR_READY:-/tmp/e1-shuffle/midi-mirror.ready}", bridge)
        start = bridge.index("mirror_enabled() {")
        end = bridge.index("scan_running() {", start)
        block = bridge[start:end]
        self.assertIn("read -r mk mp msk ms", block)
        self.assertNotIn("IFS= read -r mk mp msk ms", block)
        self.assertIn('[ "$mk" = pid ] && [ "$msk" = start ]', block)
        self.assertIn("kill -0 \"$mp\"", block)
        self.assertIn("read_proc_start \"$mp\"", block)
        self.assertIn("mrs_start=${20}", bridge)
        for fork in ("cat ", "tr ", "grep "):
            self.assertNotIn(fork, block)
        self.assertIn("mirror_this=0", bridge)
        self.assertIn("[ \"$mirror_this\" -eq 1 ] && printf", bridge)

        self.assertIn("MIRROR_READY=${E1_MIDI_MIRROR_READY:-$STATE/midi-mirror.ready}", shuffle)
        self.assertIn("MIRROR_FLAG=${E1_MIDI_MIRROR_FLAG:-/mnt/sdcard/e1-linux/e1web/midi-mirror.enable}", shuffle)
        self.assertIn('rm -f "$MFIFO" "$MIRROR_READY"', shuffle)
        self.assertIn('E1RS_MIDI_FIFO="$MFIFO"', shuffle)
        self.assertIn("publish_mirror_ready \"$p\"", shuffle)
        self.assertIn(r"printf 'pid %s start %s\n'", shuffle)
        self.assertIn('rm -f "$MIRROR_READY"', shuffle)

    def test_drum_default_kit_is_dmx(self):
        # Three places publish the kit Drummer comes up with and have to agree:
        # start-drum.sh's fallback (api.sh only overrides it from drum-kit.last),
        # drumd's built-in default for a run without --kit, and the option the
        # pad page shows before the first state poll lands.  The option order is
        # the prev/next step order, so the default is marked, never moved.
        start = (REPO / "e1web" / "start-drum.sh").read_text(encoding="utf-8")
        self.assertIn("KIT=${E1_DRUM_KIT:-dmx}", start)
        drumd = (REPO / "drum" / "drumd.c").read_text(encoding="utf-8")
        self.assertIn('static char   kit_name[64]   = "dmx";', drumd)
        html = DRUM_HTML.read_text(encoding="utf-8")
        self.assertEqual(
            re.findall(r'<option value="([^"]+)"[^>]*\sselected[\s>]', html), ["dmx"]
        )

    def kit_memory_functions(self, state_path: str) -> list[tuple[str, str]]:
        """(function name, shell text) for the two kit-saving functions.

        api.sh names the state file literally; point that at the temporary one
        so both can run on the host.
        """
        out = []
        api = API_SH.read_text(encoding="utf-8")
        m = re.search(r"^launch_save_kit\(\) \{\n.*?^\}\n", api, re.M | re.S)
        self.assertIsNotNone(m, "api.sh no longer defines launch_save_kit()")
        out.append(("launch_save_kit", m.group(0).replace(
            "/tmp/e1-drum-state.json", state_path)))
        stop = (REPO / "e1web" / "stop-drum.sh").read_text(encoding="utf-8")
        m = re.search(r"^save_running_kit\(\) \{\n.*?^\}\n", stop, re.M | re.S)
        self.assertIsNotNone(m, "stop-drum.sh no longer defines save_running_kit()")
        out.append(("save_running_kit", m.group(0)))
        return out

    def test_stopping_the_drum_remembers_the_running_kit(self):
        # Every stop ends in stop-drum.sh, but only /api/launch saved the running
        # kit first.  poweroff.sh and control.sh (synth start) call stop-drum.sh
        # directly, so a session that ended that way lost its kit and the next
        # start restored the one saved at the last launcher stop.  Run the two
        # save functions alone (the rest of stop-drum.sh kills processes) and
        # hold them to one rule: same field, same names, same result.
        with tempfile.TemporaryDirectory() as d:
            base = pathlib.Path(d)
            saved = base / "drum-kit.last"
            state = base / "state.json"
            funcs = self.kit_memory_functions(str(state))
            shells = [["sh"], ["bash"]]
            if shutil.which("busybox"):
                shells.append(["busybox", "ash"])  # what the device runs
            cases = [
                ('{"kit":"r909","vol":100,"presets":[{"kit":"tom"}]}', "r909"),
                ('{"kit":"tom","presets":[{"kit":"r909"}]}', "tom"),
                # Padwolf's kit is not remembered; see save_running_kit().
                ('{"kit":"pw-trap1"}', "dmx"),
                ("not json", "dmx"),
                (None, "dmx"),
            ]
            env = {"PATH": os.environ["PATH"], "BASE": d, "DRUM_STATE_FILE": str(state)}
            for body, want in cases:
                for name, fn in funcs:
                    saved.write_text("dmx\n")
                    if body is None:
                        state.unlink(missing_ok=True)
                    else:
                        state.write_text(body + "\n")
                    for shell in shells:
                        subprocess.run(
                            shell + ["-eu", "-c", fn + name + "\n"], env=env,
                            capture_output=True, timeout=15, check=True,
                        )
                        self.assertEqual(saved.read_text(), want + "\n",
                                         f"{name} under {shell} for {body}")
        # The save must run while the state file still exists: before anything
        # is killed or removed.
        stop = (REPO / "e1web" / "stop-drum.sh").read_text(encoding="utf-8")
        call = stop.index("\nsave_running_kit\n")
        self.assertLess(call, stop.index("kill -TERM"))
        self.assertLess(call, stop.index("rm -f"))

    def test_control_play_writer_is_bounded(self):
        text = (REPO / "e1web" / "control.sh").read_text()
        self.assertIn("play_done=$BASE/.play0.done.$$", text)
        self.assertIn("sleep 4", text)
        self.assertIn("kill -KILL", text)
        self.assertIn('setsid sh -c \'sleep 1; printf "play 0\\n"', text)

    def test_qml_reports_a_timeout_as_busy(self):
        # A missing reply is not proof the engine is down: it may well be up, so
        # the row must say 引擎忙 and offer the retry that /api/launch answers
        # instantly, instead of the old "启动失败" that invited another start.
        block = self.qml_launch_block()
        m = re.search(r'x\.timeout = \d+;.*?x\.ontimeout = function \(\) \{(.*?)\};',
                      block, re.S)
        self.assertIsNotNone(m, "x.ontimeout is missing from the launch request")
        handler = m.group(1)
        self.assertIn("busy", handler)
        self.assertIn("引擎忙", handler)
        cn = re.search(r"var cn = \{.*?\};", self.qml, re.S)
        self.assertIsNotNone(cn, "status wording table missing from main.qml")
        self.assertRegex(cn.group(0), r'busy: "[^"]*引擎忙[^"]*"')


class EngineDispatchTests(unittest.TestCase):
    """/drum serves the repo page; / follows whichever engine is alive."""

    def setUp(self):
        self.base = pathlib.Path(tempfile.mkdtemp(prefix="e1dispatch-"))
        (self.base / "token").write_text(TOKEN + "\n")
        (self.base / "status.sh").write_text("#!/bin/sh\nprintf 'x=1\\n'\n")
        shutil.copyfile(DRUM_HTML, self.base / "drum.html")
        self.env = dict(os.environ)
        self.stub = None

    def tearDown(self):
        if self.stub:
            self.stub.close()
        shutil.rmtree(self.base, ignore_errors=True)

    def no_engine(self):
        """Hide any host engine: launch_mode() must report idle."""
        self.env = with_funcs(self.env, pidof="return 1")

    def test_drum_page_serves_repo_html(self):
        status, headers, body = run_api(self.base, get(b"/drum"), env=self.env)
        self.assertEqual(status, 200)
        self.assertIn("text/html", headers["content-type"])
        self.assertIn("<title>E1 DRUM</title>", body)
        self.assertIn('id="pads"', body)
        self.assertIn('id="kitprev"', body)
        self.assertIn('id="kitnext"', body)
        self.assertIn('id="plist"', body)
        self.assertIn("/api/drum/state", body)

    def test_drum_page_missing_file_is_explicit(self):
        (self.base / "drum.html").unlink()
        status, _, body = run_api(self.base, get(b"/drum"), env=self.env)
        self.assertEqual(status, 200)
        self.assertIn("drum.html missing", body)

    def test_root_serves_stage_console_when_idle(self):
        self.no_engine()
        status, _, body = run_api(self.base, get(b"/"), env=self.env)
        self.assertEqual(status, 200)
        self.assertIn("E1 Stage", body)

    def test_root_follows_drum_engine(self):
        self.stub = DrumStub(self.base)
        status, _, body = run_api(self.base, get(b"/"), env=self.env)
        self.assertEqual(status, 200)
        self.assertIn("<title>E1 DRUM</title>", body)
        # /synth stays explicit regardless of the active engine
        status, _, body = run_api(self.base, get(b"/synth"), env=self.env)
        self.assertEqual(status, 200)
        self.assertIn("E1 Stage", body)


class DrumApiValidationTests(unittest.TestCase):
    """/api/drum parameter bounds, observed on the FIFO line drumd receives."""

    def setUp(self):
        self.base = pathlib.Path(tempfile.mkdtemp(prefix="e1drum-"))
        (self.base / "token").write_text(TOKEN + "\n")
        self.work = self.base / "work"
        self.work.mkdir()
        self.stub = DrumStub(self.work)
        self.fifo = self.base / "drum.cmd"
        os.mkfifo(self.fifo)
        self._fifo_n = 0
        self.state_file = self.base / "drum-state.json"
        self.env = dict(os.environ)
        self.env["E1_DRUM_CMD_FIFO"] = str(self.fifo)
        self.env["E1_DRUM_STATE_FILE"] = str(self.state_file)

    def tearDown(self):
        self.stub.close()
        shutil.rmtree(self.base, ignore_errors=True)

    def drum(self, query: str):
        """Send one /api/drum request and capture the command line drumd gets.

        Each call gets a fresh FIFO so a reader left blocked by an earlier
        non-writing request can never capture this request's line.
        """
        self._fifo_n += 1
        fifo = self.base / f"drum.{self._fifo_n}.cmd"
        os.mkfifo(fifo)
        env = dict(self.env)
        env["E1_DRUM_CMD_FIFO"] = str(fifo)
        path = b"/api/drum?" + query.encode()
        (status, _, body), line = read_fifo_line(
            fifo, lambda: run_api(self.base, post(path), env=env)
        )
        return status, body, line

    def test_hit_velocity_is_clamped(self):
        for query, want in (
            ("hit=3&vel=50", "hit 3 50"),
            ("hit=3&vel=0", "hit 3 110"),
            ("hit=3&vel=200", "hit 3 127"),
            ("hit=3&vel=127", "hit 3 127"),
            ("hit=3", "hit 3 110"),
            ("hit=3&vel=abc", "hit 3 110"),
        ):
            status, body, line = self.drum(query)
            self.assertEqual(status, 200, query)
            self.assertTrue(json.loads(body)["ok"], query)
            self.assertEqual(line, want, query)

    def test_overflowing_velocity_does_not_escape_the_clamp(self):
        # `test` on an out-of-range literal errors out (rc 2), which reads as
        # false and would skip both clamps: bound the digit count first.
        status, _, line = self.drum("hit=3&vel=" + "9" * 40)
        self.assertEqual(status, 200)
        self.assertEqual(line, "hit 3 127")

    def test_overflowing_volume_does_not_escape_the_clamp(self):
        status, _, line = self.drum("vol=" + "9" * 40)
        self.assertEqual(status, 200)
        self.assertEqual(line, "vol 127")

    def test_volume_bounds(self):
        for query, want in (("vol=0", "vol 0"), ("vol=110", "vol 110"), ("vol=127", "vol 127")):
            status, _, line = self.drum(query)
            self.assertEqual(status, 200, query)
            self.assertEqual(line, want, query)
        status, body, _ = self.drum("vol=abc")
        self.assertEqual(status, 400)
        self.assertIn("bad_vol", body)

    def test_hit_pad_bounds(self):
        for query in ("hit=16", "hit=-1", "hit=abc"):
            status, body, _ = self.drum(query)
            self.assertEqual(status, 400, query)
            self.assertIn("bad_hit", body)

    def test_learn_argument_is_whitelisted(self):
        status, _, line = self.drum("learn=prev")
        self.assertEqual(status, 200)
        self.assertEqual(line, "learn prev")
        for query in ("learn=garbage", "learn=16", "learn=-1"):
            status, body, _ = self.drum(query)
            self.assertEqual(status, 400, query)
            self.assertIn("bad_learn", body)

    def test_ctrl_binding_reaches_drumd(self):
        status, _, line = self.drum("ctrl=next&keys=cc%3A26")
        self.assertEqual(status, 200)
        self.assertEqual(line, "ctrl next cc:26")
        status, _, line = self.drum("ctrl=prev&keys=-")
        self.assertEqual(status, 200)
        self.assertEqual(line, "ctrl prev -")

    def test_ctrl_rejects_bad_shape(self):
        for query in ("ctrl=middle&keys=cc:25", "ctrl=prev&keys=25", "ctrl=prev&keys=cc:x"):
            status, body, _ = self.drum(query)
            self.assertEqual(status, 400, query)
            self.assertIn("bad_ctrl", body)

    def test_map_key_range_is_rejected(self):
        status, body, _ = self.drum("map=0&keys=cc%3A128")
        self.assertEqual(status, 422)
        self.assertIn("key_out_of_range", body)

    def test_map_key_list_length_is_bounded(self):
        keys = ",".join(["note:5"] * 8)  # 47 chars > the 39-char field budget
        self.assertGreater(len(keys), 39)
        status, body, _ = self.drum("map=0&keys=" + keys.replace(":", "%3A").replace(",", "%2C"))
        self.assertEqual(status, 400)
        self.assertIn("keys_too_long", body)

    def test_map_pad_bounds_and_clear(self):
        status, body, _ = self.drum("map=16&keys=note:5")
        self.assertEqual(status, 400)
        self.assertIn("bad_map_pad", body)
        status, _, line = self.drum("map=2&keys=-")
        self.assertEqual(status, 200)
        self.assertEqual(line, "map 2 -")

    def test_state_snapshot_is_served(self):
        self.state_file.write_text('{"running":1,"kit":"r808","hits":9}')
        (status, _, body), line = read_fifo_line(
            self.fifo, lambda: run_api(self.base, get(b"/api/drum/state"), env=self.env)
        )
        self.assertEqual(status, 200)
        self.assertEqual(line, "state")
        self.assertEqual(json.loads(body)["hits"], 9)

    def test_no_engine_is_explicit(self):
        env = with_funcs(self.env, pidof="return 1")
        status, _, body = run_api(self.base, post(b"/api/drum?hit=0"), env=env)
        self.assertEqual(status, 503)
        self.assertIn("drum_not_running", body)
        status, _, body = run_api(self.base, get(b"/api/drum/state"), env=env)
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body), {"running": 0, "events": []})


class ApiFilesPathTests(unittest.TestCase):
    """/api/drum/files: the token directory is never listed, JSON stays valid."""

    def setUp(self):
        self.base = pathlib.Path(tempfile.mkdtemp(prefix="e1files-"))
        (self.base / "token").write_text(TOKEN + "\n")

    def tearDown(self):
        shutil.rmtree(self.base, ignore_errors=True)

    def files(self, path: str):
        return run_api(self.base, get(b"/api/drum/files?path=" + path.encode()))

    def test_token_directory_is_denied(self):
        for path in (
            "/mnt/sdcard/e1-linux/e1web",
            "/mnt/sdcard/e1-linux/e1web/",
            "/mnt/sdcard/e1-linux/e1web/presets",
        ):
            status, _, body = self.files(path)
            self.assertEqual(status, 403, path)
            self.assertIn("forbidden", body)

    def test_denied_directory_cannot_be_reached_by_spelling(self):
        # "//" and a trailing "/" resolve to the same directory; the deny check
        # must run on the normalized path, not on the literal request string.
        for path in (
            "/mnt/sdcard/e1-linux//e1web",
            "/mnt/sdcard/e1-linux//e1web/",
            "/mnt/sdcard///e1-linux/e1web//presets//",
        ):
            status, _, body = self.files(path)
            self.assertEqual(status, 403, path)
            self.assertIn("forbidden", body)

    def test_traversal_and_relative_paths_are_rejected(self):
        for path in ("/mnt/sdcard/../etc", "etc", "/mnt/sdcard/e1-linux/e1web/.."):
            status, _, body = self.files(path)
            self.assertEqual(status, 400, path)
            self.assertIn("bad_path", body)

    def test_missing_allowed_directory_is_404(self):
        status, _, body = self.files("/no/such/dir/here")
        self.assertEqual(status, 404)
        self.assertIn("no_dir", body)

    def test_filenames_with_control_chars_yield_valid_json(self):
        work = pathlib.Path(tempfile.mkdtemp(prefix="e1files-data-"))
        try:
            (work / "bad\nname.wav").write_bytes(b"RIFF")
            (work / 'quote"back\\slash.wav').write_bytes(b"RIFF")
            (work / "plain.wav").write_bytes(b"RIFF")
            (work / "notes.txt").write_bytes(b"x")
            status, _, body = self.files(str(work))
            self.assertEqual(status, 200)
            data = json.loads(body)  # raises if a raw control byte leaked
            self.assertEqual(data["path"], str(work))
            names = [pathlib.Path(f).name for f in data["files"]]
            self.assertIn("plain.wav", names)
            self.assertNotIn("notes.txt", names)
            self.assertTrue(any("bad" in n and "\n" not in n for n in names))
            self.assertTrue(any('quote' in n for n in names))
            for name in names:
                self.assertNotIn("\n", name)
                self.assertNotIn("\r", name)
                self.assertNotIn("\t", name)
        finally:
            shutil.rmtree(work, ignore_errors=True)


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
        # api.sh prepends the system dirs, so a real /usr/bin/bluetoothctl would
        # shadow the stub on PATH. An exported function wins regardless.
        self.env = with_funcs(self.env, bluetoothctl=f'"{stub}" "$@"')
        self.env["E1_BT_MAC"] = self.TARGET
        self.env["E1_BT_DEVICE_FILE"] = str(self.base / "bt-device.conf")
        self.env["E1_BT_SCAN_PID"] = str(self.base / "bt-scan.pid")
        self.env["E1_BT_SCAN_LOG"] = str(self.base / "bt-scan.log")

    def tearDown(self):
        shutil.rmtree(self.base, ignore_errors=True)

    def api(self, request: bytes):
        return run_api(self.base, request, env=self.env)

    def test_devices_is_lan_open(self):
        status, _, body = self.api(get(b"/api/bt/devices"))
        self.assertEqual(status, 200)
        self.assertIn("devices", json.loads(body))

    def test_devices_lists_all_discovered_types(self):
        status, _, body = self.api(get(b"/api/bt/devices"))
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

    def test_device_name_with_control_chars_yields_valid_json(self):
        stub = self.base / "bin" / "bluetoothctl"
        stub.write_text(
            "#!/bin/sh\n"
            "cat <<'XEOF'\n"
            f"Device {self.TARGET} Tab\tPad\n"
            "XEOF\n"
        )
        stub.chmod(0o755)
        status, _, body = self.api(get(b"/api/bt/devices"))
        self.assertEqual(status, 200)
        data = json.loads(body)
        name = {d["mac"]: d["name"] for d in data["devices"]}[self.TARGET]
        self.assertNotIn("\t", name)
        self.assertIn("Tab", name)

    def test_device_name_never_reaches_a_shell_parser(self):
        # The scan rows used to be carried into the read loop by an unquoted
        # here-doc. A here-doc expands the text it carries but never re-scans an
        # expanded value, so a hostile name was not command substitution there --
        # pin that fact, and pin the new file-fed loop, so the next edit that puts
        # peer data somewhere a shell *does* parse has to fail here first.
        marker = self.base / "pwned"
        stub = self.base / "bin" / "bluetoothctl"
        hostile = "Pad`%s`x$(touch %s)z" % (marker, marker)
        stub.write_text(
            "#!/bin/sh\n"
            "cat <<'XEOF'\n"
            f"Device {self.TARGET} {hostile}\n"
            "XEOF\n"
        )
        stub.chmod(0o755)
        status, _, body = self.api(get(b"/api/bt/devices"))
        self.assertEqual(status, 200)
        data = json.loads(body)
        name = {d["mac"]: d["name"] for d in data["devices"]}[self.TARGET]
        self.assertEqual(name, hostile)
        self.assertFalse(marker.exists(), "device name was executed by the CGI")

    def test_status_reports_selected_mac_and_scanning(self):
        status, _, body = self.api(get(b"/api/bt"))
        self.assertEqual(status, 200)
        data = json.loads(body)
        self.assertEqual(data["mac"], self.TARGET)
        self.assertIn("scanning", data)

    def test_connect_with_mac_persists_target(self):
        # bt_ctl verifies a connect by polling `bluetoothctl info` for
        # "Connected: yes" and bt_services_resolved (a gdbus D-Bus query).
        # Neither a real adapter nor org.bluez exists on the test host, so
        # report the link up from the stub and intercept gdbus; this exercises
        # the real persist + verified:true contract without hardware.
        stub = self.base / "bin" / "bluetoothctl"
        stub.write_text(
            "#!/bin/sh\n"
            "cat <<'XEOF'\n"
            f"Device {self.OTHER} (public)\n"
            "\tName: Other Box\n"
            "\tPaired: yes\n"
            "\tTrusted: yes\n"
            "\tConnected: yes\n"
            "XEOF\n"
        )
        stub.chmod(0o755)
        env = with_funcs(self.env, gdbus="printf '(<true>,)'")
        payload = f"action=connect&mac={self.OTHER}".encode()
        status, _, body = run_api(self.base, post(b"/api/bt", payload), env=env)
        self.assertEqual(status, 200)
        data = json.loads(body)
        self.assertEqual(data["mac"], self.OTHER)
        self.assertTrue(data["verified"])
        conf = (self.base / "bt-device.conf").read_text()
        self.assertIn(f"mac={self.OTHER}", conf)
        # status/GET must follow the persisted selection
        status, _, body = run_api(self.base, get(b"/api/bt"), env=env)
        self.assertEqual(json.loads(body)["mac"], self.OTHER)

    def test_connect_rejects_injected_mac(self):
        payload = b"action=connect&mac=AA:BB:CC:DD:EE:01;reboot"
        status, _, body = self.api(post(b"/api/bt", payload))
        self.assertEqual(status, 400)
        self.assertIn("bad_mac", body)
        self.assertFalse((self.base / "bt-device.conf").exists())

    def test_connect_without_lan_headers_is_forbidden(self):
        payload = f"action=connect&mac={self.OTHER}".encode()
        status, _, body = self.api(post(b"/api/bt", payload, b""))
        self.assertEqual(status, 403)
        self.assertIn("bad_origin_or_request", body)
        self.assertFalse((self.base / "bt-device.conf").exists())

    def test_scan_without_adapter_reports_bt_off(self):
        # The HTTP scan handler gates on a literal /sys/class/bluetooth/hci0.
        # Without an adapter it must report bt_off explicitly, not a silent
        # no-op (the launcher-mode defect this gate was added to fix). On a
        # host with a real adapter the success path needs a real exec'd
        # bluetoothctl, so it is covered by the harness test below instead.
        if pathlib.Path("/sys/class/bluetooth/hci0").exists():
            self.skipTest("host has a BT adapter; no-adapter gate not exercised")
        status, _, body = self.api(post(b"/api/bt", b"action=scan&seconds=3"))
        self.assertEqual(status, 503)
        data = json.loads(body)
        self.assertFalse(data["ok"])
        self.assertEqual(data["error"], "bt_off")
        self.assertEqual(data["detail"], "no_hci0_after_bt_up")

    def test_scan_background_job_is_detected_and_pid_reuse_defended(self):
        # bt_scan_start backgrounds a real `bluetoothctl ... scan on` and
        # bt_scanning confirms it via /proc/<pid>/cmdline, which also defeats
        # pid reuse. An exported-function stub cannot exercise this (a
        # backgrounded function does not exec, so its cmdline stays "bash"),
        # so source the two functions verbatim and drive them with a real
        # exec'd stub on a controlled PATH -- no adapter, no sysfs needed.
        text = API_SH.read_text()
        lines = text.splitlines(keepends=True)
        funcs = []
        for name in ("bt_scan_start", "bt_scanning"):
            start = next(i for i, l in enumerate(lines) if l.startswith(name + "() {"))
            end = next(i for i in range(start, len(lines)) if lines[i].rstrip() == "}")
            funcs.append("".join(lines[start:end + 1]))
        d = pathlib.Path(tempfile.mkdtemp(prefix="e1btscan-"))
        try:
            (d / "bin").mkdir()
            stub = d / "bin" / "bluetoothctl"
            stub.write_text("#!/bin/sh\nsleep 3\n")
            stub.chmod(0o755)
            (d / "funcs.sh").write_text("\n".join(funcs))
            harness = d / "harness.sh"
            harness.write_text(
                f'export PATH="{d}/bin:$PATH"\n'
                f'BT_SCAN_ACTIVE="{d}/active"\n'
                f'BT_SCAN_PID="{d}/pid"\n'
                f'BT_SCAN_LOG="{d}/log"\n'
                f'. "{d}/funcs.sh"\n'
                'bt_scan_start 3\n'
                'sleep 1\n'
                'if bt_scanning; then echo SCANNING=yes; else echo SCANNING=no; fi\n'
                'sp=$(cat "$BT_SCAN_PID")\n'
                'echo "CMDLINE=$(tr "\\0" " " < /proc/$sp/cmdline)"\n'
                'kill "$sp" 2>/dev/null\n'
                'sleep 30 & reuse=$!\n'
                'printf "%s\\n" "$reuse" > "$BT_SCAN_PID"\n'
                ': > "$BT_SCAN_ACTIVE"\n'
                'if bt_scanning; then echo REUSE=yes; else echo REUSE=no; fi\n'
                'kill "$reuse" 2>/dev/null\n'
            )
            out = subprocess.run(
                ["bash", str(harness)], stdout=subprocess.PIPE,
                stderr=subprocess.PIPE, timeout=30,
            ).stdout.decode()
            self.assertIn("SCANNING=yes", out)
            self.assertIn("scan on", out)
            # A live pid that is not a bluetoothctl scan must not read as scanning.
            self.assertIn("REUSE=no", out)
        finally:
            shutil.rmtree(d, ignore_errors=True)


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


class HereDocHygieneTests(unittest.TestCase):
    """A page template must not be text that a shell parses.

    api.sh runs under set -eu and builds its HTML here. With an unquoted
    delimiter, every $, backquote and backslash in the carried markup is shell
    syntax: an unset name makes the whole request die instead of rendering, and a
    pasted snippet can execute inside the CGI. The gate is static because the
    damage only shows up on the edit that comes after the one that looks harmless.
    """

    def setUp(self):
        self.base = pathlib.Path(tempfile.mkdtemp(prefix="e1hd-"))
        (self.base / "token").write_text(TOKEN + "\n")
        (self.base / "status.sh").write_text("#!/bin/sh\nprintf 'x=1\\n'\n")
        shutil.copyfile(DRUM_HTML, self.base / "drum.html")
        # No engine process may be visible: launch_mode() has to report idle.
        self.env = with_funcs(dict(os.environ), pidof="return 1")

    def tearDown(self):
        shutil.rmtree(self.base, ignore_errors=True)

    def test_api_sh_has_no_unquoted_heredoc(self):
        offenders = []
        src = API_SH.read_text(encoding="utf-8", errors="replace").splitlines()
        for no, line in enumerate(src, 1):
            code = line.split("#", 1)[0]
            for m in re.finditer(r"<<-?[ \t]*([\"']?)([A-Za-z_][A-Za-z0-9_]*)\1", code):
                if not m.group(1):
                    offenders.append((no, line.strip()))
        self.assertEqual(offenders, [], f"unquoted here-docs in api.sh: {offenders}")

    def test_launch_page_pins_the_mode_line(self):
        status, _, body = run_api(self.base, get(b"/launch"), env=self.env)
        self.assertEqual(status, 200)
        self.assertIn("<!doctype html>", body)
        self.assertIn("</script>", body)
        m = re.search(r"^var MODE='([a-z]*)', EXP=([0-9]+);$", body, re.M)
        self.assertIsNotNone(m, f"MODE/EXP line missing or malformed: {body[:200]}")
        self.assertIn(m.group(1), ("drum", "synth", "idle"))
        self.assertEqual(m.group(2), "0")

    def test_root_and_tone_pages_still_render(self):
        status, _, body = run_api(self.base, get(b"/"), env=self.env)
        self.assertEqual(status, 200)
        self.assertIn("E1 Stage", body)
        status, _, body = run_api(self.base, get(b"/tone"), env=self.env)
        self.assertEqual(status, 200)
        self.assertIn('<textarea id="t" rows="8" cols="60">', body)
        status, _, body = run_api(self.base, get(b"/map"), env=self.env)
        self.assertEqual(status, 200)
        self.assertIn('<textarea id="t" rows="12">', body)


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


class ApApiTests(unittest.TestCase):
    """Standalone AP control: /api/ap mirrors /api/ftp gates and never leaks passphrase."""

    def setUp(self):
        self.base = pathlib.Path(tempfile.mkdtemp(prefix="e1ap-"))
        (self.base / "token").write_text(TOKEN + "\n")
        (self.base / "apctl.sh").write_text(
            "#!/bin/sh\n"
            "case \"${1:-status}\" in\n"
            "  start) echo running=1; echo ssid=E1-Audio; echo ip=172.31.240.1; "
            "echo port=18080; echo url=http://172.31.240.1:18080/; echo clients=1; "
            "echo error= ;;\n"
            "  *) echo running=0; echo ssid=E1-Audio; echo ip=; echo port=18080; "
            "echo url=; echo clients=0; echo error= ;;\n"
            "esac\n")
        (self.base / "apctl.sh").chmod(0o755)

    def tearDown(self):
        shutil.rmtree(self.base, ignore_errors=True)

    def test_get_status_and_no_passphrase(self):
        st, hdr, body = run_api(self.base, b"GET /api/ap?token=" + TOKEN.encode() + b" HTTP/1.1\r\n\r\n")
        self.assertEqual(st, 200)
        d = json.loads(body)
        self.assertFalse(d["running"])
        self.assertEqual(d["port"], 18080)
        self.assertNotIn("pass", body)
        self.assertNotIn("e1audio2026", body)

    def test_post_csrf_and_start(self):
        st, _, body = run_api(self.base, b"POST /api/ap HTTP/1.1\r\n" + PLAIN_HEADERS +
                              b"Content-Length: 12\r\n\r\naction=start")
        self.assertEqual(st, 403)
        st, _, body = run_api(self.base, b"POST /api/ap?csrf=" + TOKEN.encode() + b" HTTP/1.1\r\n" +
                              LAN_HEADERS + b"Content-Length: 12\r\n\r\naction=start")
        self.assertEqual(st, 200)
        d = json.loads(body)
        self.assertTrue(d["ok"])
        self.assertTrue(d["running"])
        self.assertNotIn("e1audio2026", body)

    def test_apctl_contract(self):
        ctl = (REPO / "e1web" / "apctl.sh").read_text()
        self.assertIn("preflight", ctl)
        self.assertIn("umask 077", ctl)
        self.assertIn("ap.conf", ctl)
        self.assertIn("tools/ap-start.sh", ctl)
        self.assertIn("tools/ap-stop.sh", ctl)
        self.assertIn("e1-act-ap", ctl)
        self.assertIn("toolKey: \"ap\"", (REPO / "launcher" / "qml" / "main.qml").read_text())
        self.assertIn("S21 ap_wiring", (REPO / "e1web" / "selfcheck.sh").read_text())
        self.assertIn("e1web/apctl.sh|", (REPO / "launcher" / "install" / "targets.conf").read_text())


class ApHalfStartedRecoveryTests(unittest.TestCase):
    """I9 (2027-01-01): a half-started AP (dead daemon, lingering pid file and
    route) used to make `apctl.sh start` fail preflight on route_conflict until
    the next reboot.  apctl.sh runs for real against stub daemons/scripts."""

    def setUp(self):
        self.base = pathlib.Path(tempfile.mkdtemp(prefix="e1aprec-"))
        (self.base / "token").write_text(TOKEN + "\n")
        shutil.copy(REPO / "e1web" / "apctl.sh", self.base / "apctl.sh")
        (self.base / "tools").mkdir()
        (self.base / "bin").mkdir()
        for name in ("hostapd", "dnsmasq"):          # preflight only needs them on PATH
            f = self.base / "bin" / name
            f.write_text("#!/bin/sh\nexit 0\n")
            f.chmod(0o755)
        ip = self.base / "bin" / "ip"
        ip.write_text('#!/bin/sh\n'
                      '[ "$(cat "$E1_AP_BASE/route" 2>/dev/null)" = 1 ] && echo "172.31.240.0/24 dev p2p0"\n'
                      'exit 0\n')
        ip.chmod(0o755)
        (self.base / "tools" / "ap-start.sh").write_text(
            '#!/bin/sh\n'
            'echo start >> "$E1_AP_BASE/calls.log"\n'
            'mkdir -p "$E1_AP_BASE/ap"\n'
            # detached like the real script (a child holding the pipe open
            # would block apctl.sh's $(...) capture)
            'bash -c \'exec -a hostapd sleep 60\' </dev/null >/dev/null 2>&1 &\n'
            'echo $! > "$E1_AP_BASE/ap/hostapd.pid"\n'
            'bash -c \'exec -a dnsmasq sleep 60\' </dev/null >/dev/null 2>&1 &\n'
            'echo $! > "$E1_AP_BASE/ap/dnsmasq.pid"\n'
            'echo 1 > "$E1_AP_BASE/route"\n'
            'echo "AP started: $1"\n')
        (self.base / "tools" / "ap-stop.sh").write_text(
            '#!/bin/sh\n'
            'echo stop >> "$E1_AP_BASE/calls.log"\n'
            'for f in hostapd dnsmasq; do\n'
            '  p=$(cat "$E1_AP_BASE/ap/$f.pid" 2>/dev/null || :)\n'
            '  [ -n "$p" ] && kill "$p" 2>/dev/null || :\n'
            '  rm -f "$E1_AP_BASE/ap/$f.pid"\n'
            'done\n'
            'echo 0 > "$E1_AP_BASE/route"\n')
        self.env = dict(os.environ, E1_AP_BASE=str(self.base), E1_AP_IFACE="lo",
                        PATH=str(self.base / "bin") + ":" + os.environ.get("PATH", ""))

    def tearDown(self):
        self.run_ctl("stop")
        shutil.rmtree(self.base, ignore_errors=True)

    def run_ctl(self, action):
        r = subprocess.run(["sh", str(self.base / "apctl.sh"), action], env=self.env,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=60)
        return r.returncode, r.stdout

    def calls(self):
        f = self.base / "calls.log"
        return f.read_text().split() if f.exists() else []

    def test_half_started_ap_is_recovered_by_start(self):
        hostapd = subprocess.Popen(["bash", "-c", "exec -a hostapd sleep 60"])
        (self.base / "ap").mkdir()
        (self.base / "ap" / "hostapd.pid").write_text("%d\n" % hostapd.pid)
        (self.base / "ap" / "dnsmasq.pid").write_text("999999\n")   # daemon died
        (self.base / "route").write_text("1\n")                     # route lingers
        try:
            rc, out = self.run_ctl("start")
            self.assertEqual(rc, 0, out)
            self.assertIn("running=1", out)
            self.assertIn("changed=1", out)
            self.assertEqual(self.calls()[:2], ["stop", "start"], "leftovers torn down before start")
        finally:
            hostapd.kill()
            hostapd.wait()

    def test_clean_start_does_not_call_stop_first(self):
        rc, out = self.run_ctl("start")
        self.assertEqual(rc, 0, out)
        self.assertIn("running=1", out)
        self.assertEqual(self.calls(), ["start"])

    def test_rfkill_or_missing_iface_is_reported(self):
        env = dict(self.env, E1_AP_IFACE="nope0")
        r = subprocess.run(["sh", str(self.base / "apctl.sh"), "start"], env=env,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=60)
        self.assertEqual(r.returncode, 1)
        self.assertIn("error=no_iface", r.stdout)


class ApStartValidationTests(unittest.TestCase):
    """N13: SSID 1-32 / WPA passphrase 8-63 are checked before anything is written."""

    def run_start(self, ssid, password):
        return subprocess.run(["sh", str(REPO / "e1web" / "tools" / "ap-start.sh"), ssid, password],
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=30)

    def test_length_checks(self):
        for ssid, pw, msg in (("a" * 33, "e1audio2026", "invalid SSID"),
                              ("bad ssid", "e1audio2026", "invalid SSID"),
                              ("E1-Audio", "short", "invalid passphrase"),
                              ("E1-Audio", "p" * 64, "invalid passphrase")):
            r = self.run_start(ssid, pw)
            self.assertEqual((r.returncode, msg in r.stderr), (1, True), (ssid, pw, r.stderr))
        # the validation precedes every write: nothing is created on this host
        self.assertFalse(pathlib.Path("/mnt/sdcard/e1-linux/e1web/ap/hostapd.conf").exists()
                         and not os.path.ismount("/mnt/sdcard"))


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


    def test_cleanup_cc123_packet_is_complete(self):
        # P2-12: bridge cleanup must emit a full CC123 (B0 7B 00) frame.
        bridge = (REPO / "picoloop-e1" / "tools" / "e1-ble-midi-bridge.sh").read_text()
        self.assertIn(r"printf '\200\200\260\173\000'", bridge)
        sample = (
            "[CHG] Attribute /org/bluez/hci0/dev_57/service0070/char0071 Value:\n"
            "  80 80 b0 7b 00\n"
        )
        proc = subprocess.run(
            ["awk", "-v", "want=/service0070/char0071", "-f", str(BRIDGE_FILTER)],
            input=sample,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=10,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(proc.stdout.splitlines(), ["8080b07b00"])

    def test_batch_mode_is_byte_equivalent(self):
        raw = subprocess.run(
            ["awk", "-v", "want=/service0070/char0071", "-f", str(BRIDGE_FILTER)],
            input=self.SAMPLE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=10,
            check=True,
        ).stdout.splitlines()
        batch = subprocess.run(
            ["awk", "-v", "want=/service0070/char0071", "-v", "batch=1",
             "-f", str(BRIDGE_FILTER)],
            input=self.SAMPLE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=10,
            check=True,
        ).stdout.splitlines()
        self.assertEqual(len(raw), len(batch))
        for line, row in zip(raw, batch):
            hex_part, esc_part = row.split(" ", 1)
            self.assertEqual(hex_part, line)
            decoded = subprocess.run(
                ["busybox", "ash", "-c", 'printf "%b" "$1"', "ash", esc_part],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                check=True,
            ).stdout
            self.assertEqual(decoded, bytes.fromhex(line))

    def test_bridge_writes_frames_in_batch(self):
        bridge = (REPO / "picoloop-e1" / "tools" / "e1-ble-midi-bridge.sh").read_text()
        self.assertIn('awk -v want="$CHAR_SHORT" -v batch=1', bridge)
        self.assertIn("printf '%b' \"$esc\" >>\"$FIFO\"", bridge)
        self.assertIn('[ "$mirror_this" -eq 1 ] && printf \'%b\' "$esc" >&4', bridge)


class WebdavVmpcApiTests(unittest.TestCase):
    """/api/webdav and /api/vmpc: same token/csrf gate as FTP/Reader, JSON shape,
    action routing into the ctl script, and error propagation.  ctl scripts are
    stubs that record the action they received and print fixed key=value lines,
    so the test never touches a real server or the device.  FTP is re-checked
    here too, to prove the new routes did not disturb the existing one."""

    WEBDAV_STUB = r"""#!/bin/sh
d=$(CDPATH= cd "$(dirname "$0")" && pwd)
printf '%s|%s\n' "$1" "$2" >> "$d/webdav-action.log"
case "$1" in
  stop) printf 'running=0\nroot=/mnt/sdcard\nreadwrite=1\nreleased=1\n' ;;
  start) printf 'running=1\npid=4321\nhost=%s\nport=18096\nroot=/mnt/sdcard\nreadwrite=1\nurl=http://%s:18096/\n' "$2" "$2" ;;
  *) printf 'running=1\npid=4321\nhost=192.168.2.194\nport=18096\nroot=/mnt/sdcard\nreadwrite=1\nurl=http://192.168.2.194:18096/\n' ;;
esac
"""
    VMPC_STUB = r"""#!/bin/sh
d=$(CDPATH= cd "$(dirname "$0")" && pwd)
printf '%s\n' "$1" >> "$d/vmpc-action.log"
case "$1" in
  stop) printf 'running=0\nalsa=hw:0,0\nroot=/mnt/sdcard/e1-linux/vmpc/documents\nreleased=1\n' ;;
  start) printf 'running=1\npid=8765\nalsa=hw:0,0\nroot=/mnt/sdcard/e1-linux/vmpc/documents\n' ;;
  *) printf 'running=0\nalsa=hw:0,0\nroot=/mnt/sdcard/e1-linux/vmpc/documents\n' ;;
esac
"""
    FTP_STUB = r"""#!/bin/sh
d=$(CDPATH= cd "$(dirname "$0")" && pwd)
printf '%s|%s\n' "$1" "$2" >> "$d/ftp-action.log"
case "$1" in
  stop) printf 'running=0\nroot=/mnt/sdcard/e1-linux/drum/samples\nreleased=1\n' ;;
  start) printf 'running=1\npid=2222\nhost=%s\nport=2121\nroot=/mnt/sdcard/e1-linux/drum/samples\nreadwrite=1\nurl=ftp://%s:2121/\n' "$2" "$2" ;;
  *) printf 'running=0\nroot=/mnt/sdcard/e1-linux/drum/samples\nreadwrite=1\n' ;;
esac
"""

    def setUp(self):
        self.base = pathlib.Path(tempfile.mkdtemp(prefix="e1wdvm-"))
        (self.base / "token").write_text(TOKEN + "\n")
        (self.base / "webdavctl.sh").write_text(self.WEBDAV_STUB)
        (self.base / "vmpcctl.sh").write_text(self.VMPC_STUB)
        (self.base / "ftpctl.sh").write_text(self.FTP_STUB)
        self.env = dict(os.environ)
        # No DHCP grace in tests: start must not sleep waiting for a LAN address.
        self.env["E1_LAN_IP_WAIT"] = "0"

    def tearDown(self):
        shutil.rmtree(self.base, ignore_errors=True)

    def api(self, request: bytes):
        return run_api(self.base, request, env=self.env)

    def log(self, name: str) -> str:
        p = self.base / name
        return p.read_text() if p.exists() else ""

    # ---- WebDAV gate (identical to FTP/Reader) ----
    def test_webdav_get_without_token_is_denied(self):
        status, _, body = self.api(get(b"/api/webdav"))
        self.assertEqual(status, 401)
        self.assertIn("bad_token", body)

    def test_webdav_post_without_csrf_is_denied(self):
        status, _, body = self.api(post(b"/api/webdav", b"action=start"))
        self.assertEqual(status, 403)
        self.assertIn("bad_csrf", body)

    def test_webdav_other_method_is_405(self):
        status, _, _ = self.api(b"PUT /api/webdav HTTP/1.1\r\nHost: e1\r\n\r\n")
        self.assertEqual(status, 405)

    # ---- WebDAV JSON shape + routing ----
    def test_webdav_status_json_shape(self):
        status, _, body = self.api(get(b"/api/webdav?token=" + TOKEN.encode()))
        self.assertEqual(status, 200)
        data = json.loads(body)
        self.assertEqual(
            set(data),
            {"ok", "running", "host", "port", "pid", "url", "root",
             "readwrite", "released", "error", "detail", "activity"},
        )
        self.assertTrue(data["ok"])
        self.assertTrue(data["running"])
        self.assertEqual(data["port"], 18096)
        self.assertEqual(data["readwrite"], 1)
        self.assertEqual(data["url"], "http://192.168.2.194:18096/")

    def test_webdav_post_start_routes_action(self):
        status, _, body = self.api(
            post(b"/api/webdav?csrf=" + TOKEN.encode(), b"action=start")
        )
        self.assertEqual(status, 200)
        data = json.loads(body)
        self.assertTrue(data["ok"])
        self.assertTrue(data["running"])
        self.assertEqual(data["port"], 18096)
        self.assertTrue(self.log("webdav-action.log").splitlines()[-1].startswith("start|"))

    def test_webdav_post_stop_routes_action(self):
        status, _, body = self.api(
            post(b"/api/webdav?csrf=" + TOKEN.encode(), b"action=stop")
        )
        self.assertEqual(status, 200)
        data = json.loads(body)
        self.assertFalse(data["running"])
        self.assertEqual(data["released"], 1)
        self.assertTrue(self.log("webdav-action.log").splitlines()[-1].startswith("stop|"))

    def test_webdav_unknown_action_defaults_to_status(self):
        status, _, body = self.api(
            post(b"/api/webdav?csrf=" + TOKEN.encode(), b"action=bogus")
        )
        self.assertEqual(status, 200)
        self.assertTrue(json.loads(body)["ok"])
        self.assertTrue(self.log("webdav-action.log").splitlines()[-1].startswith("status|"))

    def test_webdav_error_propagates(self):
        (self.base / "webdavctl.sh").write_text(
            "#!/bin/sh\nprintf 'error=ports_busy\\n'\nexit 1\n"
        )
        status, _, body = self.api(
            post(b"/api/webdav?csrf=" + TOKEN.encode(), b"action=start")
        )
        self.assertEqual(status, 200)
        data = json.loads(body)
        self.assertFalse(data["ok"])
        self.assertEqual(data["error"], "ports_busy")

    def test_webdav_failure_without_error_gets_default(self):
        (self.base / "webdavctl.sh").write_text("#!/bin/sh\nexit 3\n")
        status, _, body = self.api(
            post(b"/api/webdav?csrf=" + TOKEN.encode(), b"action=start")
        )
        data = json.loads(body)
        self.assertFalse(data["ok"])
        self.assertEqual(data["error"], "webdav_failed")

    # ---- VMPC gate ----
    def test_vmpc_get_without_token_is_denied(self):
        status, _, body = self.api(get(b"/api/vmpc"))
        self.assertEqual(status, 401)
        self.assertIn("bad_token", body)

    def test_vmpc_post_without_csrf_is_denied(self):
        status, _, body = self.api(post(b"/api/vmpc", b"action=start"))
        self.assertEqual(status, 403)
        self.assertIn("bad_csrf", body)

    def test_vmpc_other_method_is_405(self):
        status, _, _ = self.api(b"DELETE /api/vmpc HTTP/1.1\r\nHost: e1\r\n\r\n")
        self.assertEqual(status, 405)

    # ---- VMPC JSON shape: local audio engine, NO LAN host/port/url ----
    def test_vmpc_status_json_shape(self):
        status, _, body = self.api(get(b"/api/vmpc?token=" + TOKEN.encode()))
        self.assertEqual(status, 200)
        data = json.loads(body)
        self.assertEqual(
            set(data),
            {
                "ok", "running", "pid", "alsa", "root", "released", "gain",
                "error", "activity",
            },
        )
        self.assertTrue(data["ok"])
        # gain is the engine's own output level (api.sh reads it with vmget gain
        # and defaults to 100 when the engine reports nothing usable).
        self.assertEqual(data["gain"], 100)
        self.assertEqual(data["alsa"], "hw:0,0")
        self.assertNotIn("port", data)
        self.assertNotIn("host", data)
        self.assertNotIn("url", data)

    def test_vmpc_post_start_routes_action(self):
        status, _, body = self.api(
            post(b"/api/vmpc?csrf=" + TOKEN.encode(), b"action=start")
        )
        self.assertEqual(status, 200)
        data = json.loads(body)
        self.assertTrue(data["ok"])
        self.assertTrue(data["running"])
        self.assertEqual(data["pid"], 8765)
        self.assertEqual(data["alsa"], "hw:0,0")
        self.assertEqual(self.log("vmpc-action.log").splitlines()[-1], "start")

    def test_vmpc_post_stop_routes_action(self):
        status, _, body = self.api(
            post(b"/api/vmpc?csrf=" + TOKEN.encode(), b"action=stop")
        )
        data = json.loads(body)
        self.assertFalse(data["running"])
        self.assertEqual(data["released"], 1)
        self.assertEqual(self.log("vmpc-action.log").splitlines()[-1], "stop")

    def test_vmpc_error_propagates(self):
        (self.base / "vmpcctl.sh").write_text(
            "#!/bin/sh\nprintf 'error=no_server\\n'\nexit 1\n"
        )
        status, _, body = self.api(
            post(b"/api/vmpc?csrf=" + TOKEN.encode(), b"action=start")
        )
        data = json.loads(body)
        self.assertFalse(data["ok"])
        self.assertEqual(data["error"], "no_server")

    # ---- FTP regression: the existing route still gates and routes ----
    def test_ftp_get_without_token_is_denied(self):
        status, _, body = self.api(get(b"/api/ftp"))
        self.assertEqual(status, 401)
        self.assertIn("bad_token", body)

    def test_ftp_post_start_still_routes(self):
        status, _, body = self.api(
            post(b"/api/ftp?csrf=" + TOKEN.encode(), b"action=start")
        )
        self.assertEqual(status, 200)
        data = json.loads(body)
        self.assertTrue(data["ok"])
        self.assertTrue(data["running"])
        self.assertEqual(data["port"], 2121)
        self.assertTrue(self.log("ftp-action.log").splitlines()[-1].startswith("start|"))


class ReportBaselineFixTests(unittest.TestCase):
    """Static gates for the 2026-12-14 audit baseline P0/P1 fixes."""

    def test_ftp_readonly_precedes_open_and_upload_is_atomic(self):
        src = (REPO / "e1web" / "e1ftpd.c").read_text()
        recv = src.split("static int recv_file", 1)[1]
        self.assertLess(recv.index("if (g_readonly)"), recv.index("fd = open(tmp"))
        self.assertIn("copy_fd(src_fd, fd)", src)
        self.assertIn("rename(tmp, path)", src)
        self.assertIn("426 Transfer aborted; data connection error or timeout", src)
        self.assertIn("451 Local file error", src)

    def test_webdav_put_is_atomic_and_root_copy_is_rejected(self):
        src = (REPO / "e1web" / "e1webd.c").read_text()
        self.assertIn('"%s/.e1webd.tmp.%ld.%lu"', src)
        self.assertIn("rename(tmp, fs)", src)
        self.assertNotIn("unlink(fs);", src)
        self.assertIn("if (dexisted && rename(dst, bak) < 0)", src)
        self.assertIn("if (rename(bak, dst) < 0)", src)
        self.assertIn('if (slash == dparent) snprintf(dparent, sizeof(dparent), "/");', src)
        self.assertIn("dst[sl] == '\\0'", src)
        self.assertNotIn("} else if (*in == '+') {", src)

    def test_e1rs_auth_fails_closed_and_http_body_is_exact(self):
        main_src = (REPO / "experiments" / "e1rs" / "src" / "main.rs").read_text()
        http_src = (REPO / "experiments" / "e1rs" / "src" / "http.rs").read_text()
        self.assertIn("if cfg.auth && cfg.token.is_empty()", main_src)
        self.assertIn("fn auth_config_ok", main_src)
        self.assertIn("fn body_limit_for", http_src)
        self.assertIn("if len > limit", http_src)
        self.assertIn("0 => return Ok(None)", http_src)

    def test_ws_queue_is_bounded_and_read_timeout_cleared(self):
        src = (REPO / "experiments" / "e1rs" / "src" / "ws.rs").read_text()
        self.assertIn("mpsc::sync_channel(WS_QUEUE_LIMIT)", src)
        self.assertIn("try_send(Outgoing::Text(text.to_string()))", src)
        self.assertIn("pub fn handshake_valid", src)
        self.assertIn("client frame must be masked", src)
        self.assertIn("non-minimal frame length", src)
        self.assertIn("Outgoing::Pong(payload)", src)
        self.assertIn("Outgoing::Close(payload)", src)
        self.assertIn("let _ = ctl_tx.send(Outgoing::Close(Vec::new()));", src)
        self.assertIn("set_read_timeout(None)?", src)
        self.assertIn("set_write_timeout(Some(WS_WRITE_TIMEOUT))?;", src)

    def test_webdav_dir_stream_bounded(self):
        src = (REPO / "e1web" / "e1webd.c").read_text()
        self.assertIn("#define MAX_DIR_ENTRIES 20000", src)
        self.assertIn("#define MAX_DIR_BYTES (8u * 1024u * 1024u)", src)
        self.assertIn("#define MAX_DIR_SECONDS 15", src)
        self.assertIn('".e1webd.dir.%ld.%lu"', src)
        self.assertIn("O_RDWR | O_CREAT | O_EXCL", src)
        self.assertIn('!strncmp(de->d_name, ".e1webd.dir.", 12)', src)
        self.assertIn("dir_budget_ok", src)
        self.assertIn("lseek(b->fd, 0, SEEK_SET)", src)
        self.assertIn("directory too large", src)

    def test_idle_user_activity_and_clock_step_hardening(self):
        qml = (REPO / "launcher" / "qml" / "main.qml").read_text()
        api = (REPO / "e1web" / "api.sh").read_text()
        gen = (REPO / "launcher" / "qml" / "api-gen.js").read_text()
        self.assertIn('"uptime":%s', api)
        self.assertIn('if (j.uptime !== undefined) win.noteUptime(j.uptime);', qml)
        self.assertIn("if (v > now + 2) v = now;", qml)
        self.assertIn("now - 5 > win.lastClock", qml)
        self.assertIn("win.idleConfirm < 2", qml)
        self.assertIn('if (j.uptime !== undefined', gen)
        tst = (REPO / "launcher" / "tests" / "tst_swipe.qml").read_text()
        self.assertIn("test_idle_clamps_future_activity_and_recovers_clock_jumps", tst)
        self.assertIn("test_idle_exit_confirmation_grace", tst)

    def test_qml_schema_timer_and_idle_hardening(self):
        qml = (REPO / "launcher" / "qml" / "main.qml").read_text()
        gen = (REPO / "launcher" / "qml" / "api-gen.js").read_text()
        self.assertIn("function stateSchema(j)", gen)
        self.assertIn("if (!ApiGen.stateSchema(j)) return;", qml)
        self.assertIn("onActiveFocusChanged: if (!activeFocus) volRepeat.stop()", qml)
        self.assertIn("onConfirmOpenChanged: if (confirmOpen) volRepeat.stop()", qml)
        self.assertIn("else volRepeat.stop()", qml)
        self.assertIn("idle clock jump", qml)
        self.assertIn("if (v > now + 2) v = now;", qml)

    def test_launcher_api_generation_and_keeper_tail(self):
        qml = (REPO / "launcher" / "qml" / "main.qml").read_text()
        gen = (REPO / "launcher" / "qml" / "api-gen.js").read_text()
        run = (REPO / "launcher" / "run.sh").read_text()
        self.assertIn('import "api-gen.js" as ApiGen', qml)
        self.assertIn('cp -f "$BASE/qml/api-gen.js" "$RT/api-gen.js"', run)
        self.assertIn("function getFresh(name, token)", gen)
        for name in ("vmpc", "padwolf", "ftp", "reader", "webdav", "shuffle", "radio"):
            self.assertIn('ApiGen.getToken("%s")' % name, qml)
            self.assertIn('ApiGen.getFresh("%s", gen)' % name, qml)
            self.assertIn('ApiGen.startPost("%s")' % name, qml)
        self.assertGreaterEqual(qml.count("guard.finish()"), 14)
        # P1-18: main process must not kill the watchdog tail on exit.
        self.assertNotIn('kill "$KEEP_PID"', run)
        self.assertNotIn('wait "$KEEP_PID"', run)

    def test_remote_fm1_launcher_and_api(self):
        api = (REPO / "e1web" / "api.sh").read_text()
        ctl = (REPO / "e1web" / "remotefmctl.sh").read_text()
        qml = (REPO / "launcher" / "qml" / "main.qml").read_text()
        home = (REPO / "launcher" / "qml" / "pages" / "HomePage.qml").read_text()
        targets = (REPO / "launcher" / "install" / "targets.conf").read_text()
        self.assertIn("/api/remotefm)", api)
        self.assertIn("remotefmctl.sh", api)
        self.assertIn("/api/drift", api)
        self.assertIn("driftctl.sh", api)
        self.assertIn("e1web/driftctl.sh|", (REPO / "launcher/install/targets.conf").read_text())
        self.assertIn("E1_RFM_PORT=", ctl)
        self.assertIn("function remoteFmToggle()", qml)
        self.assertIn("signal remoteFmClicked()", home)
        self.assertIn("e1web/remotefmctl.sh|", targets)
        self.assertIn("remote-fm1/web/index.html|", targets)
        self.assertIn('printf \'http://%s:%s/\'', ctl)
        self.assertIn('return ":" + win.remoteFmPort', qml)

    def test_remote_fm1_headless_build(self):
        src = (REPO / "remote-fm1" / "e1_remotefm1.c").read_text()
        core = (REPO / "remote-fm1" / "e1_core.c").read_text()
        html = (REPO / "remote-fm1" / "web" / "index.html").read_text()
        wf = (REPO / ".github" / "workflows" / "build-picoloop-e1.yml").read_text()
        self.assertIn("rfm_screen_encode", src)
        self.assertIn("rfm_tiles_apply", src)
        self.assertIn("event: tiles", src)
        self.assertIn("note_activity", src)
        self.assertIn("/tmp/e1-activity", src)
        self.assertIn('POST /stop', src)
        self.assertIn("applyTiles", html)
        self.assertIn("while (pos + 4 <= b.length)", html)
        self.assertIn("if (flags & 1) { frames++; paint(); }", html)
        self.assertNotIn("TOK", html)
        self.assertIn("e1-remotefm1", wf)
        # Review 2026-12-29: P1-04 / P2-06 / P2-07 / P2-09 / P2-10 / P0-01
        self.assertIn("e1_sha256_hex(buf, n, got)", src)
        self.assertIn("fw_select_core(id)", src)
        self.assertIn("json_esc(ver, vesc", src)
        self.assertIn("client_close(i)", src)
        self.assertIn("int cok = fclose(f) == 0", src)
        self.assertIn("rename(tmp, g_flash_path)", core)
        self.assertIn("RS_HALF_TAPS", (REPO / "drift" / "driftd.c").read_text())
        self.assertIn("PTHREAD_EXPLICIT_SCHED", (REPO / "drift" / "driftd.c").read_text())
        self.assertIn('"headers_too_large"', (REPO / "drift" / "driftd.c").read_text())
        self.assertIn("/proc/$p/cmdline", (REPO / "e1web" / "driftctl.sh").read_text())
        self.assertIn("ef126587df400e5ed7db40712cc16eda680745a9", wf)
        self.assertIn('POST /library/catalog', src)
        self.assertIn('POST /library/fw', src)
        self.assertIn('GET /library', src)
        self.assertIn('GET /library/state', src)
        self.assertIn('api_proxy("/api/bt"', src)
        self.assertIn('/library/catalog', html)
        self.assertIn('/library/fw', html)
        self.assertIn('remotefm1.com/catalog.json', html)
        self.assertIn('RemoteFM1FW/releases/latest', html)
        self.assertIn("fetch('/bt')", html)
        self.assertIn("btAction('connect'", html)
        cat = json.loads((REPO / "remote-fm1" / "web" / "catalog.json").read_text())
        self.assertGreaterEqual(len(cat["firmwares"]), 300)
        self.assertGreaterEqual(sum(1 for f in cat["firmwares"] if f.get("download", {}).get("url")), 300)
        self.assertGreaterEqual(len(cat["tiles"]), 20)
        self.assertTrue((REPO / "remote-fm1" / "web" / "tiles.png").read_bytes().startswith(b"\x89PNG"))
        self.assertGreaterEqual(len(cat.get("logos", {})), 30)
        self.assertTrue((REPO / "remote-fm1" / "web" / "logos.png").read_bytes().startswith(b"\x89PNG"))
        self.assertIn("GET /logos.png", src)
        self.assertIn("html,body{height:auto", html)
        self.assertIn("overflow:auto", html)
        self.assertIn(".e1card,.e1card:hover{height:auto", html)
        self.assertIn(".e1row{min-height:0", html)
        self.assertNotIn(".card{", html)
        self.assertNotIn(".row{", html)
        self.assertNotIn('data-view=', html)
        self.assertNotIn('id="browse"', html)
        self.assertNotIn('e1tabs', html)
        self.assertIn('<section class="view on" id="panel">', html)
        self.assertLess(html.index('id="cats"'), html.index('id="liblist"'))
        self.assertIn("row.onclick = () => selectFw(f.id);", html)
        self.assertIn("const CAT_ORDER = ['All','Groovebox','Chords','Synth','Drums','Other']", html)
        self.assertIn('id="fwproj"', html)
        self.assertIn('固件项目', html)
        self.assertIn('m3_ParseModule', core)
        self.assertIn('rfm1_layout', core)
        self.assertIn('snd_pcm_open', core)
        self.assertIn('resample_44100_48000', core)
        self.assertIn('2, 48000, 0, 300000', core)
        self.assertIn('SCHED_FIFO', core)
        self.assertIn('e1_core_xruns', src)
        self.assertIn('e1_core.c', wf)
        self.assertIn('libasound2-dev', wf)
        self.assertIn('b76c291adecb616d6e66bad3b4e080fc0e947db2', wf)
        self.assertIn('id="curfw"', html)
        self.assertLess(html.index('id="stop"'), html.index('id="fwproj"'))
        self.assertIn('id="stop">停止<', html)
        self.assertNotIn('ftiles', html)
        self.assertNotIn('e1lthumb', html)
        self.assertNotIn('miniThumb', html)
        self.assertIn("window.addEventListener('wheel'", html)
        self.assertIn('overflow-y:auto !important', html)
        self.assertIn('e1brandbox', html)
        self.assertIn('#btdev{width:100%', html)
        self.assertIn('id="btscan"', html)
        targets = (REPO / "launcher" / "install" / "targets.conf").read_text()
        self.assertIn("remote-fm1/web/catalog.json|", targets)
        self.assertIn("remote-fm1/web/tiles.png|", targets)
        self.assertIn("remote-fm1/web/logos.png|", targets)

    def test_remote_fm1_p2_05_client_deadline(self):
        """Review 2027-01-01: stalled / half-open LAN clients must free their slot."""
        src = (REPO / "remote-fm1" / "e1_remotefm1.c").read_text()
        self.assertIn("#define CLIENT_DEADLINE_S 15", src)
        self.assertIn("time_t since;", src)
        self.assertIn("SO_KEEPALIVE", src)
        self.assertIn("TCP_KEEPIDLE", src)
        self.assertIn("client_set_keepalive(fd);", src)
        self.assertIn("if (time(NULL) - c->since > CLIENT_DEADLINE_S) {", src)
        self.assertIn("c->since = time(NULL);\n                        handle_client(c);", src)
        self.assertIn("#include <netinet/tcp.h>", src)
        self.assertNotIn("close(c->fd); free(c->buf);", src)       # one teardown owner (P2-06)

    def test_driftd_review_20260101_static(self):
        """Static guards for the driftd fixes that the e2e suite cannot reach."""
        src = (REPO / "drift" / "driftd.c").read_text()
        self.assertIn("static size_t xfade_start(size_t len)", src)         # B4 underflow
        self.assertNotIn("len / 2 < len - cf", src)
        self.assertIn("static void seg_gc(void)", src)
        self.assertIn("static void seg_request_remap(Seg *s)", src)
        self.assertIn("static int seg_any_playable(const SoundDef *sd)", src)
        self.assertIn("MAX_USER_PRESETS 32", src)
        self.assertIn("static void publish_status(void)", src)
        self.assertNotIn("g_last_ids", src)                                 # HTTP-thread mixer reads
        ctl = (REPO / "e1web" / "apctl.sh").read_text()
        self.assertIn("Half-started state", ctl)
        start = (REPO / "e1web" / "tools" / "ap-start.sh").read_text()
        self.assertIn("invalid SSID (max 32 characters)", start)
        self.assertIn("invalid passphrase (8-63 characters)", start)
        stop = (REPO / "e1web" / "tools" / "ap-stop.sh").read_text()
        self.assertIn("pidof hostapd dnsmasq", stop)

    def test_drumd_alsa_avail_scheduling(self):
        src = (REPO / "drum" / "drumd.c").read_text()
        self.assertIn("snd_pcm_avail_update(pcm)", src)
        self.assertIn("avail < (snd_pcm_sframes_t)FRAMES ? 0 : 20", src)
        self.assertIn("snd_pcm_writei(pcm, out + off * 2", src)
        self.assertIn("ALSA recover failed", src)

    def test_launcher_bt_bootstrap_ownership(self):
        src = (REPO / "launcher" / "run.sh").read_text()
        self.assertIn("bt_bootstrap_cancel()", src)
        self.assertIn("BT_BOOT_PID=$!", src)
        self.assertIn("ATTACH_PID=$!", src)
        self.assertNotIn("pidof rtk_hciattach", src)
        drm_at = src.index("DRM master confirmed")
        self.assertNotIn("UI_UP=1", src[:drm_at])
        self.assertIn("UI_UP=1", src[drm_at:drm_at + 200])
        tst = (REPO / "launcher" / "tests" / "test_run_guard.py").read_text()
        self.assertIn("class BootstrapOwnershipTests", tst)

    def test_installer_persistent_recovery(self):
        src = (REPO / "launcher" / "install" / "install.sh").read_text()
        tst = (REPO / "launcher" / "install" / "selftest.sh").read_text()
        self.assertIn("TXN_PENDING=$TXN_DIR/pending", src)
        self.assertIn("recover_pending()", src)
        self.assertIn("E1_TEST_KILL_AFTER", src)
        self.assertIn("old_sha", src)
        self.assertIn("E1_TEST_KILL_AFTER=", tst)
        self.assertIn("install.sh\" --recover", tst)

    def test_build_environment_digest_and_manifest(self):
        docker = (REPO / "tools" / "Dockerfile").read_text()
        wf = (REPO / ".github" / "workflows" / "build-picoloop-e1.yml").read_text()
        self.assertIn("FROM ubuntu@${UBUNTU_DIGEST}", docker)
        self.assertIn("sha256:541f4bc68ba6724c7bbf055e3f8e9fd1be134f690a5521a22e7904249ed82f09", docker)
        self.assertIn("/opt/e1-build-manifest.txt", docker)
        self.assertIn("arm64v8/ubuntu@sha256:f4c51ba054967fd4b06715f1b67078efbe9ca152e8be98d8f3c1f4d08c6042f8", wf)
        self.assertIn("E1_BUILD_MANIFEST.txt", wf)
        self.assertIn("E1_DRUMD_BUILD_MANIFEST.txt", wf)

    def test_lan_usb_adb_recovery_endpoint(self):
        src = (REPO / "e1web" / "api.sh").read_text()
        self.assertIn("usbdiag_reply()", src)
        self.assertIn("usb_adb_reply()", src)
        self.assertIn("/sys/class/udc/ff400000.usb/soft_connect", src)
        self.assertIn("lan_write_ok ||", src)
        self.assertIn("has_csrf \"$query\" || has_csrf \"$body_in\"", src)

    def test_launcher_adb_guard_enforces_function(self):
        src = (REPO / "launcher" / "run.sh").read_text()
        self.assertIn("grep -Eq '^usb_adb_en$' \"$oem\"", src)
        self.assertIn("*/ffs.adb) adb_function=1 ;;", src)
        self.assertIn("/etc/init.d/S50usbdevice start adb", src)

    def test_ticket_delete_failure_and_atomic_reclaim(self):
        src = (REPO / "experiments" / "e1rs" / "src" / "ticket.rs").read_text()
        self.assertIn("Consume::Io", src)
        self.assertIn("fs::rename(lock, &quarantine)", src)

    def test_drumd_exit_and_command_buffer(self):
        src = (REPO / "drum" / "drumd.c").read_text()
        self.assertIn('push_event_locked("sys", "stop")', src)
        self.assertIn("char cmdline[256]", src)
        self.assertIn("spec_copy[512]", src)

    def test_readonly_status_does_not_kill(self):
        for rel in ("e1web/shufflectl.sh", "e1web/ftpctl.sh"):
            src = (REPO / rel).read_text()
            block = src.split("cmd=${1:-status}", 1)[1].split("start)", 1)[0]
            self.assertIn("state=degraded", block)
            self.assertNotIn("kill -TERM", block)

    def test_deploy_script_captures_adb_rc_and_hashes_tmp(self):
        src = (REPO / "launcher" / "install" / "host-deploy.sh").read_text()
        self.assertIn("REMOTE=${E1_REMOTE_STAGE:-/tmp/e1-stage-$TS-$$}", src)
        self.assertIn("rc=${PIPESTATUS[0]}", src)
        self.assertIn("tmp_sha=", src)
        self.assertIn("trap cleanup_remote EXIT", src)

    def test_vmpc_fifo_writes_propagate_wait_status(self):
        src = (REPO / "e1web" / "vmpcctl.sh").read_text()
        self.assertIn("ctl_write \"$sg_cmd\" ||", src)
        self.assertIn("ctl_write \"hit $h_note $h_vel\" ||", src)
        self.assertIn("ctl_write \"panic\" ||", src)
        self.assertIn("mw_timed=0", src)
        self.assertIn("error=fifo_write_failed", src)

    def test_installer_space_and_lock_recovery(self):
        src = (REPO / "launcher" / "install" / "install.sh").read_text()
        self.assertIn("need_u=$((payload_u + backup_u + backup_s + MIN_KB))", src)
        self.assertIn("need_s=$((payload_s + NSD_KB))", src)
        self.assertIn("lock_publish ||", src)
        self.assertIn('q="$LOCKDIR.quarantine.$$.$(date +%s)"', src)
        self.assertIn('sed -n \'s/^nonce //p\'', src)

    def test_ticket_lock_shell_owner_matches_rust(self):
        src = (REPO / "e1web" / "shufflectl.sh").read_text()
        self.assertIn("nonce %s", src)
        self.assertIn("tk_q=\"$tk_lock.quarantine.$$.$tk_now\"", src)
        self.assertIn('sed -n \'s/^nonce //p\'', src)

    def test_ci_covers_push_and_checks(self):
        src = (REPO / ".github" / "workflows" / "build-picoloop-e1.yml").read_text()
        self.assertIn("push:", src)
        self.assertIn("pull_request:", src)
        self.assertIn("cargo test --offline", src)
        self.assertIn("run-drumd-units.sh", src)
        self.assertIn("gcc -fsyntax-only e1-dev/e1web/e1ftpd.c", src)
        self.assertIn("name: e1-aarch64-binaries", src)
        self.assertIn("arm64v8/ubuntu:16.04", src)


class OfflineOptimizationTests(unittest.TestCase):
    """Static gates for device-independent optimizations and boundary fixes."""

    def test_webdav_rejects_truncation_without_routing(self):
        src = (REPO / "e1web" / "e1webd.c").read_text()
        self.assertIn("if (len >= cap - 1)\n            return -1;", src)
        self.assertIn("if (o >= cap - 1)\n            return -1;", src)
        self.assertIn("static int normalize_path", src)
        self.assertIn("static int dest_path", src)
        self.assertIn('simple_resp(fd, 414, "URI Too Long", "path too long")', src)
        self.assertIn('simple_resp(fd, 431, "Request Header Fields Too Large"', src)

    def test_ftp_containment_and_data_peer(self):
        src = (REPO / "e1web" / "e1ftpd.c").read_text()
        self.assertIn("static char g_root_real[PATH_MAX]", src)
        self.assertIn("chdir(root) < 0 || !getcwd(g_root_real, sizeof(g_root_real))", src)
        self.assertIn("strcmp(fip, s->peer)", src)
        self.assertIn("dport < 1024 || strcmp(dip, s.peer)", src)
        self.assertIn("a > 255 || b > 255 || c > 255 || d > 255", src)

    def test_drum_map_covers_all_16_pads(self):
        lines = (REPO / "drum" / "drum.map.conf").read_text().splitlines()
        notes = {}
        for ln in lines:
            if ln.startswith("pad"):
                k, v = ln.split("=", 1)
                notes[k] = v
        self.assertEqual(len(notes), 16)
        self.assertEqual(
            [notes.get(f"pad{i}") for i in range(16)],
            [f"note:{52 + i}" for i in range(16)],
        )

    def test_sysroot_stamp_covers_all_inputs(self):
        src = (REPO / "tools" / "build-all.sh").read_text()
        self.assertIn("sysroot_input_digest()", src)
        self.assertIn("stamp=$(sysroot_input_digest \"$crt\" \"$dev\")", src)
        self.assertIn("find \"$src\" -type f", src)
        self.assertIn("printf 'recipe=v2", src)


if __name__ == "__main__":
    unittest.main()