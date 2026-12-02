"""阶段 B 刷机/回滚脚本的本地源码级回归测试（不接触设备）。"""

import importlib.util
import pathlib
import struct
import subprocess
import unittest
import zlib

FLASH_DIR = pathlib.Path("/home/doro/sogou-e1-flash")
PARTS_DIR = FLASH_DIR / "parts"
PRIMARY = pathlib.Path("/home/doro/sogou-e1-backup/partitions/00_bootloader_region_0-4M.bin")
HELPER = FLASH_DIR / "make_backup_gpt.py"
TOTAL_SECTORS = 60620800


class FlashScriptTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        required = [FLASH_DIR, HELPER, PRIMARY, PARTS_DIR]
        missing = [str(p) for p in required if not p.exists()]
        if missing:
            raise unittest.SkipTest("local-only flash assets absent: " + ", ".join(missing))
        spec = importlib.util.spec_from_file_location("make_backup_gpt", HELPER)
        cls.helper = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cls.helper)

    def test_backup_gpt_is_structurally_valid(self):
        out = pathlib.Path("/tmp/e1_test_backup_gpt.bin")
        self.helper.build_backup_gpt(str(PRIMARY), str(out), TOTAL_SECTORS)
        data = out.read_bytes()
        self.assertEqual(len(data), 16896)

        header = data[-512:-512 + 92]
        self.assertEqual(header[:8], b"EFI PART")
        self.assertEqual(struct.unpack_from("<Q", header, 24)[0], TOTAL_SECTORS - 1)
        self.assertEqual(struct.unpack_from("<Q", header, 32)[0], 1)
        self.assertEqual(struct.unpack_from("<Q", header, 72)[0], TOTAL_SECTORS - 33)

        entries_crc = zlib.crc32(data[:16384]) & 0xFFFFFFFF
        self.assertEqual(struct.unpack_from("<I", header, 88)[0], entries_crc)

        stored_crc = struct.unpack_from("<I", header, 16)[0]
        zeroed = bytearray(header)
        struct.pack_into("<I", zeroed, 16, 0)
        self.assertEqual(stored_crc, zlib.crc32(bytes(zeroed)) & 0xFFFFFFFF)

        self.assertEqual(data[:16384], PRIMARY.read_bytes()[1024:1024 + 16384])

    def test_scripts_use_documented_rkdeveloptool_commands(self):
        for name in ("flash.sh", "rollback_original.sh", "write_probe.sh", "gpt_write_probe.sh"):
            text = (FLASH_DIR / name).read_text()
            self.assertNotIn("rkdeveloptool db ", text, name)
            self.assertNotIn("rkdeveloptool rd", text, name)
            self.assertNotIn("rkdeveloptool gpt ", text, name)
            self.assertIn("rkdeveloptool write", text, name)
        for name in ("flash.sh", "rollback_original.sh", "write_probe.sh"):
            text = (FLASH_DIR / name).read_text()
            self.assertIn("rkdeveloptool reset", text, name)

    def test_write_probe_has_confirm_gate_and_readback(self):
        text = (FLASH_DIR / "write_probe.sh").read_text()
        self.assertIn("E1_WRITE_PROBE_CONFIRM", text)
        self.assertIn("rkdeveloptool write ", text)
        self.assertIn("readback_sha", text)
        self.assertIn("RESULT=PASS", text)
        self.assertIn("/dev/mmcblk0p8", text)

    def test_all_flash_images_exist(self):
        for name in ("MiniLoaderAll.img", "parameter.img", "uboot.img", "trust.img",
                     "misc.img", "boot.img", "oem.img", "userdata.img", "rootfs.img"):
            self.assertTrue((PARTS_DIR / name).is_file(), name)

    def test_gpt_probe_is_safe_and_restorable(self):
        text = (FLASH_DIR / "gpt_write_probe.sh").read_text()
        self.assertIn("E1_GPT_PROBE_CONFIRM", text)
        self.assertIn("rkdeveloptool write 0 ", text)
        self.assertIn("RESTORE=OK", text)
        self.assertIn("rkdeveloptool read 0 17408", text)

        param = (FLASH_DIR / "original-layout-parameter.txt").read_text()
        self.assertIn("TYPE: GPT", param)
        self.assertIn("uuid:system_b=69020000-0000-4c61-8000-6c3c0000009e", param)

    def test_community_gpt_generator_layout(self):
        spec = importlib.util.spec_from_file_location(
            "make_community_gpt", FLASH_DIR / "make_community_gpt.py")
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        primary = pathlib.Path("/tmp/e1_test_comm_primary.bin")
        backup = pathlib.Path("/tmp/e1_test_comm_backup.bin")
        subprocess.run(["python3", str(FLASH_DIR / "make_community_gpt.py"),
                        str(primary), str(backup)], check=True)
        self.assertEqual(primary.stat().st_size, 17408)
        self.assertEqual(backup.stat().st_size, 16896)
        data = primary.read_bytes()
        self.assertEqual(data[512:520], b"EFI PART")
        names = [data[1024 + i * 128 + 56:1024 + i * 128 + 128]
                 .decode("utf-16-le").rstrip("\0") for i in range(8)]
        self.assertEqual(names, ["uboot", "trust", "misc", "boot",
                                 "oem", "userdata", "log", "rootfs"])

    def test_verify_script_uses_real_device_nodes(self):
        text = (FLASH_DIR / "flash_verify_adb.sh").read_text()
        self.assertIn("/dev/mmcblk0p$p", text)
        self.assertNotIn("/dev/block/mmcblk0p", text)


if __name__ == "__main__":
    unittest.main()
