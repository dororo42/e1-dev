# Headless wrapper（已准备，未安装）

作用：让 E1 开机后不进入原厂 `SogouE1` UI，而是启动 `e1web` + picoloop + BLE MIDI 桥接。

启动链：

```text
/etc/inittab
  → SogouLunchProbe.sh
    → SogouLunch.sh
      → /userdata/system/SogouE1（wrapper）
        → headless-launch.sh
          → e1web/start.sh
          → e1web/control.sh start
```

## 安装（需用户明确批准）

```sh
sh /mnt/sdcard/e1-linux/e1web/tools/install-headless-wrapper.sh
```

安装脚本会：

- 校验 kernel `4.4.143` 与系统版本 `1.2.6`；
- 若已有 `/userdata/system/SogouE1`，先备份为 `SogouE1.backup.<timestamp>`；
- 写入新 wrapper；
- 不修改 `/usr/bin/SogouE1`、系统分区、GPT 或 boot。

## 回滚

```sh
sh /mnt/sdcard/e1-linux/e1web/tools/rollback-headless-wrapper.sh
```

然后重启，恢复原厂 UI 或安装前已有 wrapper。

## 当前状态

脚本已写入仓库，但**未在真机执行**。设备仍按原厂方式启动。
