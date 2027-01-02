#!/usr/bin/env python3
"""End-to-end protocol tests for driftd (drift/): compile for the host,
boot against the ALSA null device with a tiny sine fixture, and exercise the
HTTP surface: auth gates, CSRF gate, catalog contract, layer lifecycle,
user-sound uploads, presets and the status JSON shape.  Needs gcc +
libasound2-dev + the fixture MP3 (ffmpeg only for the sample-rate test)."""
import json
import os
import re
import shutil
import socket
import subprocess
import tempfile
import time
import unittest
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = os.environ.get("DRIFTD_SRC", os.path.join(ROOT, "drift", "driftd.c"))
PORT = 18099
PORT2 = 18137                      # throw-away instance (SIGTERM / upload deadline)
TOKEN = "testtok"
FIX = os.path.join(ROOT, "tests/fixtures/drift-audio")
MP3 = None


def load_mp3():
    global MP3
    if MP3 is None:
        with open(os.path.join(FIX, "aud_monotest_0.mp3"), "rb") as f:
            MP3 = f.read()
    return MP3


def req(path, data=None, headers=None, method=None, port=PORT):
    r = urllib.request.Request("http://127.0.0.1:%d%s" % (port, path),
                               data=data, headers=headers or {}, method=method)
    try:
        with urllib.request.urlopen(r, timeout=5) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as e:
        body = e.read()
        e.close()
        return e.code, body


def build(binp, sanitize=True):
    flags = ["-O1", "-g", "-std=gnu11", "-fno-omit-frame-pointer"]
    if sanitize:
        # OPT-04: sanitizer gate catches stack overflows in decode and HTTP parsing.
        flags += ["-fsanitize=address,undefined"]
    cmd = ["gcc"] + flags + ["-I", os.path.join(ROOT, "drift/vendor"),
                             "-o", binp, SRC, "-lasound", "-lm", "-lpthread"]
    try:
        subprocess.run(cmd, check=True, cwd=ROOT, stderr=subprocess.PIPE)
    except (OSError, subprocess.CalledProcessError):
        if not sanitize:
            raise
        subprocess.run(["gcc", "-O1", "-std=gnu11", "-I", os.path.join(ROOT, "drift/vendor"),
                        "-o", binp, SRC, "-lasound", "-lm", "-lpthread"], check=True, cwd=ROOT)


def driftd_env(work, port, user_dir=None, **extra):
    env = dict(os.environ)
    env.update({
        "E1_DRIFT_PCM": "null", "E1_DRIFT_TOKEN": TOKEN,
        "E1_DRIFT_PORT": str(port),
        "E1_DRIFT_CACHE": os.path.join(work, "pcm%d" % port),
        "E1_DRIFT_AUDIO": FIX,
        "E1_DRIFT_WEB": os.path.join(ROOT, "drift/web"),
        "ASAN_OPTIONS": "detect_leaks=0:halt_on_error=1",
    })
    env.pop("E1_DRIFT_UPLOAD_DEADLINE", None)
    if user_dir:
        env["E1_DRIFT_USER_DIR"] = user_dir
    env.update(extra)
    return env


def boot(binp, env, port, log):
    proc = subprocess.Popen([binp], env=env, stdout=log, stderr=log)
    for _ in range(50):
        try:
            req("/status", port=port)
            return proc
        except OSError:
            time.sleep(0.1)
    stop(proc)
    raise AssertionError("driftd did not come up on %d\nlog tail:\n%s" %
                         (port, open(log.name, "rb").read()[-800:].decode(errors="replace")))


def stop(proc):
    if not proc or proc.poll() is not None:
        return
    proc.terminate()
    try:
        proc.wait(timeout=5)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait()


def read_response(s):
    """headers + body (per Content-Length) from a raw socket"""
    buf = b""
    while b"\r\n\r\n" not in buf:
        chunk = s.recv(4096)
        if not chunk:
            break
        buf += chunk
    head, _, rest = buf.partition(b"\r\n\r\n")
    m = re.search(rb"Content-Length: (\d+)", head, re.I)
    want = int(m.group(1)) if m else 0
    while len(rest) < want:
        chunk = s.recv(4096)
        if not chunk:
            break
        rest += chunk
    return head + b"\r\n\r\n" + rest


def wait_for(pred, timeout=5, step=0.1):
    deadline = time.time() + timeout
    while time.time() < deadline:
        v = pred()
        if v:
            return v
        time.sleep(step)
    return pred()


class TestDriftd(unittest.TestCase):
    proc = None
    work = None
    log = None
    udir = None
    asan = True

    @classmethod
    def setUpClass(cls):
        cls.work = tempfile.mkdtemp(prefix="driftd-test.")
        cls.udir = os.path.join(cls.work, "user")
        os.makedirs(cls.udir, exist_ok=True)
        binp = os.path.join(cls.work, "driftd")
        try:
            build(binp)
        except (OSError, subprocess.CalledProcessError):
            build(binp, sanitize=False)
            cls.asan = False
        cls.log = open(os.path.join(cls.work, "log"), "wb")
        cls.proc = boot(binp, driftd_env(cls.work, PORT, cls.udir), PORT, cls.log)

    @classmethod
    def tearDownClass(cls):
        stop(cls.proc)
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

    def upload(self, name, data=None, port=PORT, headers=None):
        h = {"X-E1-Request": "1", "Content-Type": "application/octet-stream"}
        if headers:
            h.update(headers)
        st, body = req("/upload?name=" + name, data=load_mp3() if data is None else data,
                       headers=h, method="POST", port=port)
        try:
            return st, json.loads(body)
        except ValueError:
            return st, body

    def status(self):
        st, body = req("/status")
        self.assertEqual(st, 200)
        return json.loads(body)

    def layers(self):
        return self.status()["layers"]

    def quiet(self):
        """stop everything and wait until the mixer is empty"""
        self.post("stop=1")
        wait_for(lambda: not self.layers(), 4)
        self.assertEqual(self.layers(), [])

    # ---- reads / gates -------------------------------------------------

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

    def test_csrf_header_lookup_is_line_anchored(self):
        """N8: the header must be a real header line with the exact value 1."""
        st, _ = self.post("stop=1", csrf=False,
                          headers={"Referer": "http://x/X-E1-Request: 1"})
        self.assertEqual(st, 403)                       # value that merely looks like a header
        st, _ = self.post("stop=1", csrf=False, headers={"X-E1-Request": "1;x"})
        self.assertEqual(st, 403)                       # not exactly "1"
        st, _ = self.post("stop=1", csrf=False, headers={"X-E1-Request": "01"})
        self.assertEqual(st, 403)

    def test_empty_post_body(self):
        """N1: an empty body used to be parsed through an uninitialised kv[0]."""
        st, body = self.post("")
        self.assertEqual((st, json.loads(body)), (200, {"ok": True}))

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

    # ---- layers -------------------------------------------------------

    def test_add_rejects_missing_audio(self):
        """fixture has rain only: fire has no MP3 -> nothing decoded -> 503, no layer"""
        st, body = self.post("add=fire&vol=0.5")
        self.assertEqual(st, 503)
        self.assertEqual(json.loads(body), {"ok": False, "error": "audio_unavailable"})
        time.sleep(0.3)
        self.assertEqual(self.layers(), [])

    def test_add_unknown_sound_json_error(self):
        st, body = self.post("add=nosuchsound&vol=0.5")
        self.assertEqual(st, 404)
        self.assertEqual(json.loads(body), {"ok": False, "error": "unknown_sound"})

    def test_layer_lifecycle(self):
        self.quiet()
        st, body = self.post("add=rain&vol=0.5")
        self.assertEqual((st, json.loads(body)), (200, {"ok": True}))
        layers = wait_for(lambda: [l for l in self.layers() if l.get("rms", 0) > 0], 6) or []
        self.assertEqual([l["id"] for l in layers], ["rain"])
        # rms is a per-poll window; poll until the sine fixture is audible.
        self.assertGreater(layers[0]["rms"], 0, "status=" + json.dumps(self.status()))
        # vol is in USER units everywhere (add, vol, presets): the catalog
        # gainTrim (rain 0.75) is applied once, inside the mixer.
        st, _ = self.post("vol=rain&v=0.9")
        self.assertEqual(st, 200)
        wait_for(lambda: self.layers() and abs(self.layers()[0]["vol"] - 0.675) < 0.02, 2)
        self.assertAlmostEqual(self.layers()[0]["vol"], 0.9 * 0.75, delta=0.02)

        st, _ = self.post("remove=rain")
        self.assertEqual(st, 200)
        wait_for(lambda: not self.layers(), 4)
        self.assertEqual(self.layers(), [])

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
        self.quiet()
        self.post("add=rain&vol=0.5")
        wait_for(lambda: self.layers(), 4)
        self.assertEqual([l["id"] for l in self.layers()], ["rain"])
        self.post("remove=rain")
        time.sleep(0.2)
        self.post("add=rain&vol=0.7")
        time.sleep(1.2)                         # past the 800 ms fade-out
        self.assertEqual([l["id"] for l in self.layers()], ["rain"])
        # Preset that contains rain while rain is active must keep rain alive.
        self.post("preset=Hull Storm")
        time.sleep(1.2)
        ids = [l["id"] for l in self.layers()]
        self.assertIn("rain", ids)
        self.quiet()

    def test_max_us_reported(self):
        """I2: clock delta underflowed -> max_us/slow were always 0."""
        self.quiet()
        self.post("add=rain&vol=0.5")
        wait_for(lambda: self.status()["blocks"] > 50 and self.status()["max_us"] > 0, 6)
        d = self.status()
        self.assertGreater(d["max_us"], 0, json.dumps(d))
        self.assertLess(d["max_us"], 100000, "one block render must stay far below 100 ms")
        self.assertGreater(d["blocks"], 0)
        self.quiet()

    def test_non_finite_values_stay_finite(self):
        """N6: NaN/inf from atof() must not reach the mixer or the EQ."""
        self.quiet()
        self.post("add=rain&vol=0.5")
        wait_for(lambda: self.layers(), 4)
        st, _ = self.post("vol=rain&v=nan")
        self.assertEqual(st, 200)
        time.sleep(0.3)
        v = self.layers()[0]["vol"]
        self.assertTrue(0 <= v <= 1, "vol=%r" % v)
        self.post("vol=rain&v=inf")
        time.sleep(0.3)
        v = self.layers()[0]["vol"]
        self.assertTrue(0 <= v <= 1, "vol=%r" % v)
        self.post("eq=nan,inf,-inf")
        time.sleep(0.3)
        eq = self.status()["eq"]
        for k, val in eq.items():
            self.assertTrue(-24 <= val <= 12, "eq=%r" % (eq,))
        self.post("eq=4,0,-3")
        self.quiet()

    # ---- presets ------------------------------------------------------

    def test_preset_round_trip_keeps_user_volume(self):
        """I4: presets store user units; reloading must not apply gainTrim twice."""
        self.quiet()
        self.post("add=rain&vol=0.5")
        wait_for(lambda: self.layers(), 4)
        st, body = self.post("preset_save=HalfRain")
        saved = json.loads(body)
        self.assertEqual((st, saved["ok"], isinstance(saved.get("evicted"), str)),
                         (200, True, True), body)
        self.quiet()
        self.post("preset_load=HalfRain")
        wait_for(lambda: self.layers(), 4)
        self.assertAlmostEqual(self.layers()[0]["vol"], 0.5 * 0.75, delta=0.02)
        self.quiet()
        # a preset saved with nothing playing loads again as silence (N5)
        st, body = self.post("preset_save=Silence")
        self.assertEqual(st, 200)
        st, _ = self.post("preset_load=Silence")
        self.assertEqual(st, 200)
        wait_for(lambda: not self.layers(), 4)
        self.assertEqual(self.layers(), [])
        st, body = req("/user_presets.json")
        names = [p["name"] for p in json.loads(body)["presets"]]
        self.assertIn("HalfRain", names)
        self.assertIn("Silence", names)
        self.assertLess(names.index("Silence"), names.index("HalfRain"))   # newest first

    def test_preset_save_reports_failure_and_bad_name(self):
        """I6: save used to answer ok:true even when nothing was written."""
        os.chmod(self.udir, 0o555)
        try:
            st, body = self.post("preset_save=CannotWrite")
        finally:
            os.chmod(self.udir, 0o755)
        self.assertEqual(st, 500)
        self.assertEqual(json.loads(body), {"ok": False, "error": "preset_write_failed"})
        st, body = req("/user_presets.json")
        self.assertNotIn("CannotWrite", [p["name"] for p in json.loads(body)["presets"]])
        st, body = self.post("preset_save=bad%7Cname")     # '|' is the file separator
        self.assertEqual(st, 400)
        self.assertEqual(json.loads(body), {"ok": False, "error": "bad_preset_name"})

    def test_preset_eviction_reports_oldest(self):
        """at most 32 user presets: the oldest is evicted and named in the reply
        (the file is newest-first)."""
        st, body = req("/user_presets.json")
        existing = [p["name"] for p in json.loads(body)["presets"]]
        evicted = ""
        n = 0
        for n in range(33 - len(existing)):
            st, body = self.post("preset_save=Auto%02d" % n)
            self.assertEqual(st, 200)
            evicted = json.loads(body).get("evicted", "")
        # 33 saves over `existing` older ones: the oldest overall is dropped
        order = existing + ["Auto%02d" % i for i in range(n + 1)]   # oldest .. newest
        self.assertEqual(evicted, order[0], "the save beyond the cap evicts the oldest")
        st, body = req("/user_presets.json")
        names = [p["name"] for p in json.loads(body)["presets"]]
        self.assertEqual(len(names), 32)
        self.assertEqual(names, list(reversed(order[1:])))  # newest first

    def test_presets_consistent_across_sources(self):
        """N11: C PRESETS, catalog.json and the launcher page must agree."""
        with open(os.path.join(ROOT, "drift", "driftd.c")) as f:
            src = f.read()
        with open(os.path.join(ROOT, "drift", "web", "catalog.json")) as f:
            cat = json.load(f)
        with open(os.path.join(ROOT, "launcher", "qml", "pages", "DriftPresetsPage.qml")) as f:
            qml = f.read()
        names = [p["name"] for p in cat["presets"]]
        for n in names:
            self.assertIn('"%s"' % n, src, "preset missing in C PRESETS: " + n)
            self.assertIn('"%s"' % n, qml, "preset missing in DriftPresetsPage.qml: " + n)
        self.assertEqual(len(names), 7)
        self.assertEqual(len(set(names)), 7)
        # every preset layer id is a catalog sound
        ids = {s["id"] for s in cat["sounds"]}
        for p in cat["presets"]:
            for l in p["layers"]:
                self.assertIn(l["id"] if isinstance(l, dict) else l.split(":")[0], ids)

    # ---- user sounds --------------------------------------------------

    def test_user_sounds_upload_and_play(self):
        """Backend user-sounds module: POST /upload, GET /user_sounds.json, add/remove."""
        self.quiet()
        st, up = self.upload("myclip")
        self.assertEqual((st, up), (200, {"ok": True, "id": "user:myclip"}))
        st, up2 = self.upload("myclip2")
        self.assertEqual((st, up2), (200, {"ok": True, "id": "user:myclip2"}))
        st, body = req("/user_sounds.json")
        ids = {x["id"] for x in json.loads(body)["sounds"]}
        self.assertTrue({"user:myclip", "user:myclip2"} <= ids, ids)
        self.post("add=user:myclip&vol=0.5")
        wait_for(lambda: self.layers(), 5)
        self.assertEqual(self.layers()[0]["id"], "user:myclip")
        self.post("add=user:myclip2&vol=0.6")
        wait_for(lambda: len(self.layers()) == 2, 5)
        self.post("eq=2,0,-6")
        wait_for(lambda: self.status()["eq"] == {"low": 2, "mid": 0, "high": -6}, 3)
        self.assertEqual(len(self.layers()), 2)
        self.assertEqual(self.status().get("preset"), "")
        self.post("preset_save=MyMix")
        st, body = req("/user_presets.json")
        self.assertIn("MyMix", [x["name"] for x in json.loads(body)["presets"]])
        self.quiet()
        self.post("preset_load=MyMix")
        wait_for(lambda: {l["id"] for l in self.layers()} == {"user:myclip", "user:myclip2"}, 5)
        self.assertEqual(self.status()["eq"], {"low": 2, "mid": 0, "high": -6})
        self.post("remove=user:myclip")
        self.post("remove=user:myclip2")
        self.post("preset=Hull Storm")
        wait_for(lambda: self.status().get("preset") == "Hull Storm", 3)
        self.assertEqual(self.status().get("preset"), "Hull Storm")
        self.quiet()

    def test_upload_rejects_bad_names_and_non_mp3(self):
        for name in ("bad%20name", "x" * 21, "nope/../x"):
            st, up = self.upload(name)
            self.assertEqual(st, 400, name)
            self.assertFalse(os.path.exists(os.path.join(self.udir, name + ".mp3")))
        st, up = self.upload("notmp3", data=b"ID3" + b"\x00" * 64)
        self.assertEqual(st, 415)
        self.assertEqual(up["error"], "not_an_mp3")
        self.assertFalse(os.path.exists(os.path.join(self.udir, "notmp3.mp3")))
        st, up = self.upload("tiny", data=b"ID3")
        self.assertEqual(st, 400)
        st, _ = req("/upload?name=myclip", data=load_mp3(), method="POST",
                    headers={"Content-Type": "application/octet-stream"})
        self.assertEqual(st, 403)                       # upload is a write: same-origin gate

    def test_upload_truncated_body_rejected(self):
        """I5: a body shorter than Content-Length used to be written as a sound."""
        data = load_mp3()
        with socket.create_connection(("127.0.0.1", PORT), timeout=5) as s:
            s.sendall(("POST /upload?name=trunc HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n"
                       "X-E1-Request: 1\r\nContent-Length: %d\r\n\r\n" % (PORT, len(data) + 100)).encode())
            s.sendall(data[:len(data) // 2])
            s.shutdown(socket.SHUT_WR)
            resp = read_response(s)
        self.assertIn(b"400", resp.split(b"\r\n")[0])
        self.assertIn(b"truncated_upload", resp)
        self.assertFalse(os.path.exists(os.path.join(self.udir, "trunc.mp3")))

    def test_upload_rejects_other_sample_rates(self):
        """I5: 32 kHz MP3s were accepted and only failed at play time."""
        ffmpeg = shutil.which("ffmpeg")
        if not ffmpeg:
            self.skipTest("ffmpeg not available")
        out = os.path.join(self.work, "mono32k.mp3")
        subprocess.run([ffmpeg, "-loglevel", "error", "-y", "-f", "lavfi", "-i",
                        "sine=frequency=440:sample_rate=32000", "-t", "0.5",
                        "-ac", "1", "-b:a", "48k", out], check=True)
        with open(out, "rb") as f:
            data = f.read()
        st, up = self.upload("mono32k", data=data)
        self.assertEqual((st, up["error"]), (415, "unsupported_sample_rate"))
        self.assertFalse(os.path.exists(os.path.join(self.udir, "mono32k.mp3")))

    def test_upload_sound_limit_409(self):
        """I5: the 13th sound was stored but invisible to listing and add."""
        st, body = req("/user_sounds.json")
        have = {x["id"][5:] for x in json.loads(body)["sounds"]}
        stem = "s%02d"
        n = 0
        while len(have) < 12 and n < 12:
            name = stem % n
            st, up = self.upload(name)
            self.assertEqual((st, up.get("ok")), (200, True), up)
            have.add(name)
            n += 1
        self.assertEqual(len(have), 12)
        st, up = self.upload("one_too_many")
        self.assertEqual(st, 409)
        self.assertEqual(up["error"], "sound_limit_reached")
        self.assertFalse(os.path.exists(os.path.join(self.udir, "one_too_many.mp3")))
        # replacing an existing sound stays possible at the limit
        st, up = self.upload("s00")
        self.assertEqual((st, up), (200, {"ok": True, "id": "user:s00"}))
        st, body = req("/user_sounds.json")
        self.assertEqual(len(json.loads(body)["sounds"]), 12)
        # cleanup so later tests start from a small registry
        for name in list(have):
            if name.startswith("s"):
                os.unlink(os.path.join(self.udir, name + ".mp3"))
        req("/user_sounds.json")                       # refresh + mark slots garbage
        self.quiet()

    def test_replacement_upload_reloads_layer(self):
        """re-upload of a playing sound: old cache invalidated, new file plays."""
        self.quiet()
        self.upload("swap")
        self.post("add=user:swap&vol=0.5")
        wait_for(lambda: self.layers(), 5)
        self.assertEqual([l["id"] for l in self.layers()], ["user:swap"])
        st, up = self.upload("swap")                   # same bytes, new cache
        self.assertEqual((st, up), (200, {"ok": True, "id": "user:swap"}))
        time.sleep(1.5)                                # fade out (0.8 s) + fade in
        self.assertEqual([l["id"] for l in self.layers()], ["user:swap"])
        wait_for(lambda: self.layers() and self.layers()[0].get("rms", 0) > 0, 5)
        self.assertGreater(self.layers()[0]["rms"], 0, json.dumps(self.status()))
        self.quiet()

    # ---- status / web -------------------------------------------------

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

    def test_mixer_regressions(self):
        """C harness for the mixer state machine (single-segment silence,
        segment table exhaustion, user registry bounds, replaced uploads)."""
        binp = os.path.join(self.work, "driftd_mixer")
        subprocess.run(
            ["gcc", "-O1", "-g", "-std=gnu11", "-fsanitize=address,undefined",
             "-fno-omit-frame-pointer", "-I", os.path.join(ROOT, "drift/vendor"),
             "-I", os.path.join(ROOT, "drift"),
             "-Dmain=driftd_main", "-o", binp,
             os.path.join(ROOT, "tests/test_drift_mixer.c"),
             "-lasound", "-lm", "-lpthread"],
            check=True, cwd=ROOT, stderr=subprocess.PIPE)
        env = dict(os.environ, ASAN_OPTIONS="detect_leaks=0:halt_on_error=1")
        r = subprocess.run([binp], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                           text=True, timeout=120, cwd=ROOT, env=env)
        self.assertEqual(r.returncode, 0, r.stdout[-2000:])
        self.assertIn("mixer regressions: ok", r.stdout)

    def test_upstream_gain_trim_and_stereo(self):
        """Upstream Mixer: layer gain = volume * gainTrim, stereo output (no downmix)."""
        with open(SRC) as f:
            src = f.read()
        self.assertIn("vol *= sd->gain_trim", src)
        self.assertNotIn("float m = (l + r) * 0.5f", src)
        self.quiet()
        self.post("add=rain&vol=0.5")
        wait_for(lambda: self.layers(), 4)
        self.assertEqual(len(self.layers()), 1)
        # catalog rain gainTrim = 0.750 -> 0.5 * 0.750 = 0.375
        self.assertAlmostEqual(self.layers()[0]["vol"], 0.375, delta=0.01)
        self.quiet()

    def test_report_20261230_fixes(self):
        """Report A-G: sinc resampler, bus headroom, EQ factory curve, RT sched,
        fadein order and per-sample volume ramp."""
        with open(SRC) as f:
            src = f.read()
        self.assertIn("rs_table_init", src)
        self.assertIn("headroom = active > 1", src)
        self.assertIn("PTHREAD_EXPLICIT_SCHED", src)
        self.assertIn("g0 + g_step * i", src)
        self.assertIn("L->cur_s = seg_get(sd, L->cur);\n"
                      "    seg_refresh(L->cur_s);               /* replacement upload while idle */\n"
                      "    L->fin_len = fadein_len(L->cur_s);", src)
        self.post("output=phones")
        wait_for(lambda: self.status()["eq"] == {"low": 0, "mid": 0, "high": 0}, 3)
        self.assertEqual(self.status()["eq"], {"low": 0, "mid": 0, "high": 0})
        self.post("output=speaker")
        wait_for(lambda: self.status()["eq"] == {"low": 4, "mid": 0, "high": -3}, 3)
        self.assertEqual(self.status()["eq"], {"low": 4, "mid": 0, "high": -3})
        self.quiet()

    def test_review_20260101_fixes_present(self):
        """Static guards for the 2027-01-01 review fixes in driftd.c."""
        with open(SRC) as f:
            src = f.read()
        self.assertIn("if (L->cur_s != L->nxt_s) seg_unmap(L->cur_s)", src)   # B1
        self.assertIn("if (!s) return 0;", src)                               # seg_map(NULL)
        self.assertIn("sa_flags = 0", src)                                    # SIGTERM not restarted
        self.assertNotIn("signal(SIGTERM", src)
        self.assertIn("static void publish_status(void)", src)                # P2-01 snapshot
        self.assertIn("rename(tmp, dest)", src)                               # atomic upload
        self.assertIn('"sound_limit_reached"', src)
        self.assertIn('"unsupported_sample_rate"', src)
        self.assertIn("char kv[8][80] = {{0}}", src)
        self.assertIn("static void seg_gc(void)", src)
        self.assertIn("pthread_sigmask(SIG_BLOCK, &block, NULL)", src)

    def test_web_ui_merged_toggle_and_tray(self):
        """Report 202612301129: catalog card toggles add/remove, tray + health."""
        with open(os.path.join(ROOT, "drift", "web", "index.html")) as f:
            html = f.read()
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

    def test_web_ui_node_harness(self):
        """I10: page script behaviour under stubs (upload batch, error toasts,
        user-unit volumes, preset eviction)."""
        node = shutil.which("node")
        if not node:
            self.skipTest("node not available")
        r = subprocess.run([node, os.path.join(ROOT, "tests", "drift_web_harness.js")],
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=60)
        self.assertEqual(r.returncode, 0, r.stdout[-1500:])
        self.assertIn("web ui harness: ok", r.stdout)

    def test_status_shape(self):
        self.quiet()
        self.post("add=rain&vol=0.5")
        wait_for(lambda: self.layers(), 4)
        d = self.status()
        for k in ("v", "muted", "output", "eq", "xruns", "cache_bytes",
                  "layers", "playing", "timer_remaining_s", "max_us", "blocks", "preset"):
            self.assertIn(k, d)
        self.assertEqual(set(d["eq"]), {"low", "mid", "high"})
        self.assertIn(d["output"], ("speaker", "phones"))
        self.assertGreater(d["cache_bytes"], 0, "cache_bytes was never computed (always 0)")
        self.assertTrue({"id", "variant", "vol", "rms"} <= set(d["layers"][0]))
        self.quiet()


class TestDriftdLifecycle(unittest.TestCase):
    """A separate non-sanitized instance: process-level behaviour (signals,
    upload deadline) that must not disturb the shared mixer."""

    def test_sigterm_exits_while_idle_and_upload_deadline(self):
        work = tempfile.mkdtemp(prefix="driftd-lc.")
        udir = os.path.join(work, "user")
        os.makedirs(udir)
        binp = os.path.join(work, "driftd")
        build(binp, sanitize=False)
        log = open(os.path.join(work, "log"), "wb")
        env = driftd_env(work, PORT2, udir, E1_DRIFT_UPLOAD_DEADLINE="1")
        proc = boot(binp, env, PORT2, log)
        try:
            # I7: a client that sends fewer bytes than Content-Length and then
            # stalls must be answered within the deadline, not parked forever.
            t0 = time.time()
            with socket.create_connection(("127.0.0.1", PORT2), timeout=10) as s:
                s.sendall(("POST /upload?name=slow HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n"
                           "X-E1-Request: 1\r\nContent-Length: 200000\r\n\r\n" % PORT2).encode())
                s.sendall(b"ID3" + b"\x00" * 10)
                resp = read_response(s)
            took = time.time() - t0
            self.assertIn(b"408", resp.split(b"\r\n")[0], resp)
            self.assertIn(b"upload_timeout", resp)
            self.assertLess(took, 5, "upload deadline not honoured (%.1fs)" % took)
            self.assertFalse(os.path.exists(os.path.join(udir, "slow.mp3")))
            st, _ = req("/status", port=PORT2)         # accept loop is free again
            self.assertEqual(st, 200)
            # SIGTERM while idle: accept() used to restart (SA_RESTART), so
            # driftctl.sh stop waited 6 s and then SIGKILLed.
            proc.terminate()
            t0 = time.time()
            proc.wait(timeout=2)                       # TimeoutExpired = still alive
            self.assertLess(time.time() - t0, 2)
            self.assertEqual(proc.returncode, 0)
        finally:
            stop(proc)
            log.close()
            shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    unittest.main()
