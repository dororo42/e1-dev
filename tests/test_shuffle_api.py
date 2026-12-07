"""ShuffleDrummer 路由测试：api.sh ↔ shufflectl.sh 的 JSON 映射与二维码入口。

shufflectl.sh 与 e1qr 均为桩，不启动真实服务、不接触设备；
验证的是 api.sh 解析 key=value、鉴权/CSRF、以及二维码 URL 采用一次性
/t/<ticket>/ 短链（旧的持久 token 短链已废弃：复制的二维码不应永久有效）。
"""

import json
import os
import pathlib
import shutil
import subprocess
import tempfile
import unittest

REPO = pathlib.Path(__file__).resolve().parent.parent
API_SH = REPO / "e1web" / "api.sh"
TOKEN = "a1b2c3d4e5f60718293a4b5c6d7e8f90"
TICKET = "fedcba9876543210fedcba9876543210"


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


class ShuffleApiTests(unittest.TestCase):
    """ShuffleDrummer routes with shufflectl.sh and e1qr stubbed out."""

    STUB_CTL = f"""#!/bin/sh
case "$1" in
  start) cat <<'XEOF'
running=1
pid=321
host=192.168.2.50
port=18090
root=/mnt/sdcard/e1-linux/shuffle/webroot
url=http://192.168.2.50:18090/
XEOF
  ;;
  stop) printf 'running=0\nroot=/mnt/sdcard/e1-linux/shuffle/webroot\nreleased=1\n' ;;
  ticket) printf 'ticket={TICKET}\nexp=1893456000\nttl=300\n' ;;
  *) printf 'running=0\nroot=/mnt/sdcard/e1-linux/shuffle/webroot\n' ;;
esac
"""
    STUB_QR = """#!/bin/sh
cp=$(printf '%s' "$*"); printf '%s' "$cp" >"$QR_LOG"
out=
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out=$2; shift 2 ;;
    *) shift ;;
  esac
done
printf 'P1 3 3\n1 0 1 0 1 0 1 0 1\n' >"$out"
"""

    def setUp(self):
        self.base = pathlib.Path(tempfile.mkdtemp(prefix="e1web-shuffle-"))
        (self.base / "token").write_text(TOKEN + "\n")
        (self.base / "shufflectl.sh").write_text(self.STUB_CTL)
        self.drum = self.base / "drum"
        self.drum.mkdir()
        qr = self.drum / "e1qr"
        qr.write_text(self.STUB_QR)
        qr.chmod(0o755)
        self.qr_log = self.base / "qr.log"
        self.env = dict(os.environ)
        self.env["E1_DRUM_DIR"] = str(self.drum)
        self.env["QR_LOG"] = str(self.qr_log)

    def tearDown(self):
        shutil.rmtree(self.base, ignore_errors=True)

    def api(self, request: bytes):
        return run_api(self.base, request, env=self.env)

    def test_status_requires_token(self):
        status, _, _ = self.api(b"GET /api/shuffle HTTP/1.1\r\nHost: e1\r\n\r\n")
        self.assertEqual(status, 401)

    def test_status_maps_key_values_to_json(self):
        status, _, body = self.api(
            f"GET /api/shuffle?token={TOKEN} HTTP/1.1\r\nHost: e1\r\n\r\n".encode()
        )
        self.assertEqual(status, 200)
        j = json.loads(body)
        self.assertFalse(j["running"])
        self.assertEqual(j["port"], 0)
        self.assertEqual(j["root"], "/mnt/sdcard/e1-linux/shuffle/webroot")
        self.assertNotIn(TOKEN, body)

    def test_start_returns_url_and_port(self):
        payload = b"action=start"
        request = (
            b"POST /api/shuffle?csrf=" + TOKEN.encode()
            + b" HTTP/1.1\r\nContent-Length: " + str(len(payload)).encode()
            + b"\r\n\r\n" + payload
        )
        status, _, body = self.api(request)
        self.assertEqual(status, 200)
        j = json.loads(body)
        self.assertTrue(j["ok"])
        self.assertTrue(j["running"])
        self.assertEqual(j["port"], 18090)
        self.assertEqual(j["url"], "http://192.168.2.50:18090/")

    def test_start_requires_csrf(self):
        payload = b"action=start"
        request = (
            b"POST /api/shuffle HTTP/1.1\r\nContent-Length: "
            + str(len(payload)).encode() + b"\r\n\r\n" + payload
        )
        status, _, _ = self.api(request)
        self.assertEqual(status, 403)

    def test_qr_renders_one_time_ticket_link(self):
        status, headers, body = self.api(
            f"GET /api/shuffle/qr?token={TOKEN} HTTP/1.1\r\nHost: e1\r\n\r\n".encode()
        )
        self.assertEqual(status, 200)
        self.assertEqual(headers["content-type"], "image/x-portable-bitmap")
        self.assertTrue(body.startswith("P1 3 3"))
        url = self.qr_log.read_text()
        self.assertIn("/t/" + TICKET + "/", url)
        self.assertIn(":18090/", url)
        # The persistent control token must never be encoded into a shareable QR.
        self.assertNotIn(TOKEN, url)

    def test_qr_without_ticket_support_is_explicit(self):
        (self.base / "shufflectl.sh").write_text(
            "#!/bin/sh\nprintf 'running=0\\n'\n"
        )
        status, _, body = self.api(
            f"GET /api/shuffle/qr?token={TOKEN} HTTP/1.1\r\nHost: e1\r\n\r\n".encode()
        )
        self.assertEqual(status, 500)
        self.assertIn("ticket_failed", body)

    def test_qr_requires_token(self):
        status, _, body = self.api(b"GET /api/shuffle/qr HTTP/1.1\r\nHost: e1\r\n\r\n")
        self.assertEqual(status, 401)
        self.assertIn("bad_token", body)

    def test_ticket_endpoint_mints_short_lived_url(self):
        status, _, body = self.api(
            b"POST /api/shuffle/ticket?csrf=" + TOKEN.encode()
            + b" HTTP/1.1\r\nContent-Length: 0\r\n\r\n"
        )
        self.assertEqual(status, 200)
        j = json.loads(body)
        self.assertTrue(j["ok"])
        self.assertEqual(j["ticket"], TICKET)
        self.assertEqual(j["ttl"], 300)
        self.assertIn("/t/" + TICKET + "/", j["url"])
        self.assertNotIn(TOKEN, body)

    def test_ticket_requires_csrf(self):
        status, _, body = self.api(
            b"POST /api/shuffle/ticket HTTP/1.1\r\nContent-Length: 0\r\n\r\n"
        )
        self.assertEqual(status, 403)
        self.assertIn("bad_csrf", body)


if __name__ == "__main__":
    unittest.main()
