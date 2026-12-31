#!/usr/bin/env python3
"""End-to-end protocol tests for driftd (drift/): compile for the host,
boot against the ALSA null device with a tiny sine fixture, and exercise the
HTTP surface: auth gates, CSRF gate, catalog contract, layer lifecycle and
the status JSON shape.  Needs gcc + libasound2-dev + the fixture MP3."""
import json
import os
import shutil
import socket
import subprocess
import tempfile
import time
import unittest
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PORT = 18099
TOKEN = "testtok"


def req(path, data=None, headers=None, method=None):
    r = urllib.request.Request("http://127.0.0.1:%d%s" % (PORT, path),
                               data=data, headers=headers or {}, method=method)
    try:
        with urllib.request.urlopen(r, timeout=5) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as e:
        body = e.read()
        e.close()
        return e.code, body


class TestDriftd(unittest.TestCase):
    proc = None
    work = None

    @classmethod
    def setUpClass(cls):
        cls.work = tempfile.mkdtemp(prefix="driftd-test.")
        binp = os.path.join(cls.work, "driftd")
        # OPT-04: sanitizer gate catches stack overflows in decode and HTTP parsing.
        flags = ["-O1", "-g", "-std=gnu11", "-fsanitize=address,undefined",
                 "-fno-omit-frame-pointer"]
        try:
            subprocess.run(
                ["gcc"] + flags + ["-I", os.path.join(ROOT, "drift/vendor"),
                 "-o", binp, os.path.join(ROOT, "drift/driftd.c"),
                 "-lasound", "-lm", "-lpthread"],
                check=True, cwd=ROOT, stderr=subprocess.PIPE)
        except (OSError, subprocess.CalledProcessError):
            subprocess.run(
                ["gcc", "-O1", "-std=gnu11", "-I", os.path.join(ROOT, "drift/vendor"),
                 "-o", binp, os.path.join(ROOT, "drift/driftd.c"),
                 "-lasound", "-lm", "-lpthread"],
                check=True, cwd=ROOT)
        cache = os.path.join(cls.work, "pcm")
        env = dict(os.environ)
        env.update({
            "E1_DRIFT_PCM": "null", "E1_DRIFT_TOKEN": TOKEN,
            "E1_DRIFT_PORT": str(PORT),
            "E1_DRIFT_CACHE": cache,
            "E1_DRIFT_AUDIO": os.path.join(ROOT, "tests/fixtures/drift-audio"),
            "E1_DRIFT_WEB": os.path.join(ROOT, "drift/web"),
            "ASAN_OPTIONS": "detect_leaks=0:halt_on_error=1",
        })
        cls.log = open(os.path.join(cls.work, "log"), "wb")
        cls.proc = subprocess.Popen([binp], env=env, stdout=cls.log, stderr=cls.log)
        for _ in range(50):
            try:
                req("/status?token=" + TOKEN)
                break
            except OSError:
                time.sleep(0.1)
        else:
            cls.proc.terminate()
            with open(os.path.join(cls.work, "log"), "rb") as f:
                tail = f.read()[-800:].decode(errors="replace")
            raise AssertionError("driftd did not come up (port %d busy?)\nlog tail:\n%s" % (PORT, tail))

    @classmethod
    def tearDownClass(cls):
        if cls.proc:
            cls.proc.terminate()
            try:
                cls.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                cls.proc.kill()
        cls.log and cls.log.close()
        shutil.rmtree(cls.work, ignore_errors=True)

    def post(self, body, csrf=True, token=True, headers=None):
        h = {"Content-Type": "application/x-www-form-urlencoded"}
        if csrf:
            h["X-E1-Request"] = "1"
        if headers:
            h.update(headers)
        url = ("/event" + ("?token=" + TOKEN if token else ""))
        return req(url, data=body.encode(), headers=h, method="POST")

    def status(self):
        st, body = req("/status?token=" + TOKEN)
        self.assertEqual(st, 200)
        return json.loads(body)

    def test_lan_read_no_token(self):
        st, _ = req("/status")
        self.assertEqual(st, 200)                       # LAN read needs no token / QR
        st, body = req("/catalog.json")
        self.assertEqual(st, 200)
        st, body = req("/")
        self.assertEqual(st, 200)
        self.assertIn(b"CAT", body)                     # index.html served from default web dir
        self.assertNotIn(b"e1tok=", body)                # no URL token stashing

    def test_csrf_gate(self):
        st, _ = self.post("stop=1", csrf=False)
        self.assertEqual(st, 403)                       # missing X-E1-Request
        st, _ = self.post("stop=1", headers={"Origin": "http://evil.example"})
        self.assertEqual(st, 403)                       # foreign origin
        st, _ = self.post("stop=1", headers={"Sec-Fetch-Site": "cross-site"})
        self.assertEqual(st, 403)                       # cross-site fetch
        st, _ = self.post("stop=1")
        self.assertEqual(st, 200)

    def test_catalog_contract(self):
        st, body = req("/catalog.json?token=" + TOKEN)
        self.assertEqual(st, 200)
        cat = json.loads(body)
        self.assertEqual(len(cat["sounds"]), 11)
        self.assertEqual(len(cat["presets"]), 7)
        ids = {s["id"] for s in cat["sounds"]}
        self.assertIn("spaceWhale", ids)
        for s in cat["sounds"]:
            self.assertIn("gainTrim", s)
            for v in s.get("variants", []):
                self.assertIn("label", v)
        for p in cat["presets"]:
            self.assertEqual(len(p["layers"]), 2)

    def test_index_served(self):
        st, body = req("/?token=" + TOKEN)
        self.assertEqual(st, 200)
        self.assertIn(b"DRIFT", body[:200])

    def test_add_rejects_missing_audio(self):
        # fixture has rain only; fire has no MP3 -> layer must be refused
        st, _ = self.post("add=fire&vol=0.5")
        self.assertEqual(st, 200)
        deadline = time.time() + 3
        while time.time() < deadline:
            if not self.status()["layers"]:
                break
            time.sleep(0.2)
        self.assertEqual(self.status()["layers"], [])

    def test_layer_lifecycle(self):
        st, _ = self.post("add=rain&vol=0.5")
        self.assertEqual(st, 200)
        deadline = time.time() + 5
        layers = []
        while time.time() < deadline:
            layers = self.status()["layers"]
            if layers and layers[0].get("rms", 0) > 0:
                break
            time.sleep(0.2)
        self.assertEqual(len(layers), 1)
        self.assertEqual(layers[0]["id"], "rain")
        # rms is a per-poll window; poll until the sine fixture is audible.
        deadline = time.time() + 5
        while time.time() < deadline:
            layers = self.status()["layers"]
            if layers and layers[0].get("rms", 0) > 0:
                break
            time.sleep(0.2)
        self.assertGreater(layers[0]["rms"], 0, "status=" + json.dumps(self.status()))

        st, _ = self.post("vol=rain&v=0.9")
        self.assertEqual(st, 200)
        deadline = time.time() + 2
        while time.time() < deadline:
            if self.status()["layers"][0]["vol"] > 0.85:
                break
            time.sleep(0.2)
        self.assertGreater(self.status()["layers"][0]["vol"], 0.85)

        st, _ = self.post("remove=rain")
        self.assertEqual(st, 200)
        deadline = time.time() + 4
        while time.time() < deadline:
            if not self.status()["layers"]:
                break
            time.sleep(0.2)
        self.assertEqual(self.status()["layers"], [])

    def test_long_header_body_bounds(self):
        """P0-02: a long header + max body must not overflow buf[4096] or kill driftd."""
        hdr = (b"POST /event HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n" % PORT
               + b"X-E1-Request: 1\r\nContent-Length: 1023\r\n"
               + b"X-Pad: " + b"A" * 3400 + b"\r\n\r\n")
        body = b"stop=1&" + b"x" * 1016
        with socket.create_connection(("127.0.0.1", PORT), timeout=5) as s:
            s.sendall(hdr + body)
            try:
                s.recv(256)
            except OSError:
                pass
        # Server must survive and still answer /status.
        st, _ = req("/status")
        self.assertEqual(st, 200)

    def test_readd_during_fadeout_and_preset_same_layer(self):
        """P1-02: re-adding a fading layer and preset overlap must revive it."""
        self.post("stop=1")
        self.post("add=rain&vol=0.5")
        deadline = time.time() + 4
        while time.time() < deadline and not self.status()["layers"]:
            time.sleep(0.1)
        self.assertEqual([l["id"] for l in self.status()["layers"]], ["rain"])
        self.post("remove=rain")
        time.sleep(0.2)
        self.post("add=rain&vol=0.7")
        time.sleep(1.2)                         # past the 800 ms fade-out
        self.assertEqual([l["id"] for l in self.status()["layers"]], ["rain"])
        # Preset that contains rain while rain is active must keep rain alive.
        self.post("preset=Hull Storm")
        time.sleep(1.2)
        ids = [l["id"] for l in self.status()["layers"]]
        self.assertIn("rain", ids)
        self.post("stop=1")

    def test_eq_stability(self):
        """No-sound root cause: shelf biquads diverged into NaN -> int16 zero."""
        binp = os.path.join(self.work, "driftd_eq")
        subprocess.run(
            ["gcc", "-O1", "-std=gnu11", "-I", os.path.join(ROOT, "drift/vendor"),
             "-I", os.path.join(ROOT, "drift"),
             "-Dmain=driftd_main", "-o", binp,
             os.path.join(ROOT, "tests/test_drift_eq.c"),
             "-lasound", "-lm", "-lpthread"],
            check=True, cwd=ROOT)
        r = subprocess.run([binp], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           text=True, timeout=10, cwd=ROOT)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("bad=0", r.stdout)

    def test_upstream_gain_trim_and_stereo(self):
        """Upstream Mixer: layer gain = volume * gainTrim, stereo output (no downmix)."""
        with open(os.path.join(ROOT, "drift", "driftd.c")) as f:
            src = f.read()
        self.assertIn("vol *= sd->gain_trim", src)
        self.assertNotIn("float m = (l + r) * 0.5f", src)
        self.post("stop=1")
        self.post("add=rain&vol=0.5")
        deadline = time.time() + 4
        layers = []
        while time.time() < deadline:
            layers = self.status()["layers"]
            if layers: break
            time.sleep(0.1)
        self.assertEqual(len(layers), 1)
        # catalog rain gainTrim = 0.750 -> 0.5 * 0.750 = 0.375 (0.38 in JSON)
        self.assertAlmostEqual(layers[0]["vol"], 0.375, delta=0.01)
        self.post("stop=1")

    def test_report_20261230_fixes(self):
        """Report A-G: sinc resampler, bus headroom, EQ factory curve, RT sched,
        fadein order and per-sample volume ramp."""
        with open(os.path.join(ROOT, "drift", "driftd.c")) as f:
            src = f.read()
        self.assertIn("rs_table_init", src)
        self.assertIn("headroom = active > 1", src)
        self.assertIn("PTHREAD_EXPLICIT_SCHED", src)
        self.assertIn("g0 + g_step * i", src)
        self.assertIn("L->cur_s = seg_get(sd, L->cur);\n    L->fin_len = fadein_len(L->cur_s)", src)
        # C: output=phones switches to flat EQ, speaker restores factory curve
        self.post("output=phones")
        for _ in range(30):
            if self.status()["eq"] == {"low": 0, "mid": 0, "high": 0}: break
            time.sleep(0.1)
        self.assertEqual(self.status()["eq"], {"low": 0, "mid": 0, "high": 0})
        self.post("output=speaker")
        for _ in range(30):
            if self.status()["eq"] == {"low": 4, "mid": 0, "high": -3}: break
            time.sleep(0.1)
        self.assertEqual(self.status()["eq"], {"low": 4, "mid": 0, "high": -3})
        self.post("stop=1")

    def test_web_ui_merged_toggle_and_tray(self):
        """Report 202612301129: catalog card toggles add/remove, tray + health."""
        html = open(os.path.join(ROOT, "drift", "web", "index.html")).read()
        self.assertIn("'ON · ×'", html)
        self.assertIn("id=tray", html)
        self.assertIn("id=health", html)
        self.assertIn("dbToLin", html)
        self.assertIn("grid-template-columns:repeat(auto-fill,minmax(156px,1fr))", html)
        self.assertNotIn("textContent='REMOVE'", html)
        self.assertNotIn("e1tok=", html)
        self.assertNotIn("Object.assign(document.createElement", html)
        self.assertIn("id=users", html)
        self.assertIn("/upload?name=", html)
        self.assertIn("MY SOUNDS", html)
        self.assertIn("MY PRESETS", html)
        self.assertIn("data-theme=daylight", html)

    def test_user_sounds_upload_and_play(self):
        """Backend user-sounds module: POST /upload, GET /user_sounds.json, add/remove."""
        import urllib.request
        udir = os.path.join(self.work, "user")
        os.makedirs(udir, exist_ok=True)
        env = dict(os.environ, E1_DRIFT_USER_DIR=udir, E1_DRIFT_PORT="18136", E1_DRIFT_TOKEN="testtok",
                   E1_DRIFT_PCM="null", E1_DRIFT_CACHE=os.path.join(self.work, "pcm_user"),
                   E1_DRIFT_AUDIO=os.path.join(ROOT, "tests/fixtures/drift-audio"),
                   E1_DRIFT_WEB=os.path.join(ROOT, "drift/web"))
        binp = os.path.join(self.work, "driftd_user")
        subprocess.run(["gcc", "-O1", "-std=gnu11", "-I", os.path.join(ROOT, "drift/vendor"),
                        "-o", binp, os.path.join(ROOT, "drift/driftd.c"),
                        "-lasound", "-lm", "-lpthread"], check=True, cwd=ROOT)
        proc = subprocess.Popen([binp], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            for _ in range(30):
                try:
                    urllib.request.urlopen("http://127.0.0.1:18136/status", timeout=1).read(); break
                except OSError: time.sleep(0.1)
            else:
                proc.terminate()
                _, err = proc.communicate(timeout=3)
                self.fail("user driftd did not start: " + err.decode(errors="replace")[-500:])
            mp3 = open(os.path.join(ROOT, "tests/fixtures/drift-audio/aud_monotest_0.mp3"), "rb").read()
            req = urllib.request.Request("http://127.0.0.1:18136/upload?name=myclip", data=mp3,
                headers={"X-E1-Request": "1", "Host": "127.0.0.1:18136",
                         "Content-Type": "application/octet-stream"})
            up = json.loads(urllib.request.urlopen(req, timeout=5).read())
            self.assertEqual(up["id"], "user:myclip")
            req2 = urllib.request.Request("http://127.0.0.1:18136/upload?name=myclip2", data=mp3,
                headers={"X-E1-Request": "1", "Host": "127.0.0.1:18136",
                         "Content-Type": "application/octet-stream"})
            up2 = json.loads(urllib.request.urlopen(req2, timeout=5).read())
            self.assertEqual(up2["id"], "user:myclip2")
            lst = json.loads(urllib.request.urlopen("http://127.0.0.1:18136/user_sounds.json", timeout=5).read())
            self.assertEqual({x["id"] for x in lst["sounds"]}, {"user:myclip", "user:myclip2"})
            def u_post(q):
                rq = urllib.request.Request("http://127.0.0.1:18136/event", data=q.encode(),
                    headers={"X-E1-Request": "1", "Host": "127.0.0.1:18136"})
                return urllib.request.urlopen(rq, timeout=5).read()
            def u_status():
                return json.loads(urllib.request.urlopen("http://127.0.0.1:18136/status", timeout=5).read())
            u_post("add=user:myclip&vol=0.5")
            deadline = time.time() + 5
            layers = []
            while time.time() < deadline:
                layers = u_status()["layers"]
                if layers: break
                time.sleep(0.1)
            self.assertEqual(layers[0]["id"], "user:myclip")
            u_post("add=user:myclip2&vol=0.6")
            time.sleep(0.5)
            u_post("eq=2,0,-6")
            time.sleep(0.5)
            st = u_status()   # refresh g_last_* snapshot before save
            self.assertEqual(len(st["layers"]), 2)
            self.assertEqual(u_status().get("preset"), "")
            u_post("preset_save=MyMix")
            pl = json.loads(urllib.request.urlopen("http://127.0.0.1:18136/user_presets.json", timeout=5).read())
            self.assertIn("MyMix", [x["name"] for x in pl["presets"]])
            u_post("preset_load=MyMix")
            time.sleep(0.8)
            st2 = u_status()
            self.assertEqual({l["id"] for l in st2["layers"]}, {"user:myclip", "user:myclip2"})
            self.assertEqual(st2["eq"], {"low": 2, "mid": 0, "high": -6})
            u_post("remove=user:myclip")
            u_post("remove=user:myclip2")
            u_post("preset=Hull Storm")
            time.sleep(0.4)
            self.assertEqual(u_status().get("preset"), "Hull Storm")
            u_post("stop=1")
        finally:
            proc.terminate()
            try: proc.wait(timeout=3)
            except subprocess.TimeoutExpired: proc.kill()

    def test_status_shape(self):
        d = self.status()
        for k in ("v", "muted", "output", "eq", "xruns", "cache_bytes",
                  "layers", "playing", "timer_remaining_s"):
            self.assertIn(k, d)
        self.assertEqual(set(d["eq"]), {"low", "mid", "high"})
        self.assertIn(d["output"], ("speaker", "phones"))


if __name__ == "__main__":
    unittest.main()
