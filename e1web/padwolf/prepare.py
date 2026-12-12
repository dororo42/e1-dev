#!/usr/bin/env python3
"""Stage padwolf for the E1: inject the native-shell shim, convert the
default kit (trap-essentials-vol-1) to 44.1 kHz mono 16-bit WAV in slot order.

Run on the build host (144) where ffmpeg exists.
"""
import os, shutil, subprocess, sys, tarfile

SRC = "/home/doro/padwolf_work/padwolf-local"
STAGE = "/home/doro/padwolf_work/stage"
KIT_OUT = "/home/doro/padwolf_work/kit/pw-trap1"
SHIM = "/home/doro/E1-dev/e1web/padwolf/padwolf-e1.js"
SITE_TAR = "/home/doro/padwolf_work/padwolf-site.tar.gz"
KIT_TAR = "/home/doro/padwolf_work/pw-trap1.tar.gz"

# slot -> file, from CRATE_KITS["trap-essentials-vol-1"] (0y9g1kujqrw4e.js)
PADS = [
    "808-c.mp3", "808-ds.mp3", "808-f.mp3", "808-c-slide.mp3",
    "kick-punch-beater.mp3", "kick-boom-click.mp3", "snare.mp3", "clap.mp3",
    "rim-twin.mp3", "hat-closed.mp3", "hat-loose.mp3", "open-hat.mp3",
    "shaker.mp3", "perc-low.mp3", "perc-high.mp3", "cymbal-modal.mp3",
]
PAGES = ["index.html", "808-drum-machine/index.html"]


def inject(path, shim):
    html = open(path, encoding="utf-8").read()
    if "padwolf-e1.js" in html or "__padwolfE1" in html:
        print("already injected", path)
        return
    tag = "<script>/* padwolf-e1 */\n" + shim + "\n</script>"
    i = html.find("<head")
    if i < 0:
        raise SystemExit("no <head> in " + path)
    j = html.find(">", i) + 1
    html = html[:j] + tag + html[j:]
    open(path, "w", encoding="utf-8").write(html)
    print("injected", path)


def main():
    shim = open(SHIM, encoding="utf-8").read()
    if os.path.isdir(STAGE):
        shutil.rmtree(STAGE)
    shutil.copytree(SRC, STAGE)
    for p in PAGES:
        inject(os.path.join(STAGE, p), shim)

    os.makedirs(KIT_OUT, exist_ok=True)
    src = os.path.join(SRC, "kits", "trap-essentials-vol-1")
    for i, name in enumerate(PADS):
        out = os.path.join(KIT_OUT, "%d.wav" % i)
        subprocess.run([
            "ffmpeg", "-v", "error", "-y", "-i", os.path.join(src, name),
            "-ac", "1", "-ar", "44100", "-c:a", "pcm_s16le", out
        ], check=True)
        print("%2d.wav  %7d  <- %s" % (i, os.path.getsize(out), name))

    with tarfile.open(SITE_TAR, "w:gz") as t:
        t.add(STAGE, arcname="padwolf")
    with tarfile.open(KIT_TAR, "w:gz") as t:
        t.add(KIT_OUT, arcname="pw-trap1")
    print("site:", SITE_TAR, os.path.getsize(SITE_TAR))
    print("kit :", KIT_TAR, os.path.getsize(KIT_TAR))


if __name__ == "__main__":
    main()
