# archive/

Files kept for the record, used by nothing in the build, the deployment matrix or the
device.  They sit here, out of the working tree root, so that a reader (or a script
scanning for configuration) does not mistake them for live input.

## rockchip/rkdevtool-rk3288.ini

Formerly `config.ini` in the repository root, added by `19cd601` ("Publish E1
headless-audio research baseline", 2026-11-30) and never referenced by anything since:
`git grep` finds no caller, and on the device none of the shell/QML scripts under
`/mnt/sdcard/e1-linux` (18 in `e1web` alone), `/mnt/sdcard/padwolf` or
`/userdata/system/launcher` mentions it.  Its name is what made it look important.

What it actually is: a Rockchip **RKDevTool / RKBatchTool** packaging parameter file.
Those Windows tools read a `config.ini` next to the loader blobs to decide how to
assemble a flashable image:

| Section | Meaning here |
|---|---|
| `[CHIP_NAME] NAME=RK320A` | chip id string the tool writes into the loader header |
| `[VERSION] MAJOR=2 MINOR=30` | loader/parameter version the tool expects |
| `[CODE471_OPTION] / [CODE472_OPTION]` | `rk3288_ddr_400MHZ_v1.01.bin` (DDR init) and `rk3288_usbplug_v2.32.bin` (maskrom USB boot) |
| `[LOADER_OPTION]` | `FlashData=` the DDR blob, `FlashBoot=u-boot.bin` |
| `[OUTPUT] PATH=rk3288_bootloader_test.bin` | the image the tool would produce |

So it describes how to build an **RK3288** bootloader image, while the E1 is an
**RK3308** (aarch64, kernel 4.4.143).  It is a leftover from the earliest bring-up
stage, when the board's bootloader path was still being explored with a generic
Rockchip recipe; the blobs it names are not in the repository and were never needed -
the E1's own loader was not rebuilt.

Keep it if the bootloader path is ever revisited; delete it if the tree's history is
enough.  Nothing has to change to move or remove it.
