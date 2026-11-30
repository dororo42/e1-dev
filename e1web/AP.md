# E1 AP 模式（已准备，未启用）

当前 E1 的 `wlan0` 作为 STA 连接局域网，`p2p0` 空闲且为 managed 模式。为了不打断现有 STA，AP 脚本只使用 `p2p0`。

## 启用

```sh
sh /mnt/sdcard/e1-linux/e1web/tools/ap-start.sh <SSID> <PASSPHRASE>
```

默认：

```text
SSID=E1-Audio
PASS=e1audio2026
AP IP=172.31.240.1/24
Web=http://172.31.240.1:18080/?token=<TOKEN>
```

## 停止

```sh
sh /mnt/sdcard/e1-linux/e1web/tools/ap-stop.sh
```

## 说明

- 不改变 `/etc/hostapd.conf`、`/etc/dnsmasq.conf`；
- 不禁用 `wlan0` STA；
- 仅在 `p2p0` 上增加 `172.31.240.1/24`；
- 停止时删除 AP 地址并恢复原先 `p2p0` 地址；
- 启用前需当前网络无 `172.31.240.0/24` 路由冲突。

## 当前状态

脚本已写入仓库，但**尚未在真机执行**，因为启动 AP 会改变 E1 网络状态。
