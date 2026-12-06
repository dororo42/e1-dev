# e1web

第一阶段浏览器控制面，纯 shell + `inetd`，无编译依赖。

- 默认监听：`0.0.0.0:18080`
- 首次启动生成 token：`/mnt/sdcard/e1-linux/e1web/token`
- 访问格式：`http://<E1-IP>:18080/?token=<TOKEN>`
- 首页：`/?token=...`
- JSON 状态：`GET /api/status?token=...`
- 控制：仅 `POST /api/control`，body 必须包含 `csrf=<TOKEN>` 和 `action=start|stop|restart`；首页表单已自动带上 CSRF
- 示例：

```sh
curl -sS -X POST \
  -d "csrf=$TOKEN&action=start" \
  "http://<E1-IP>:18080/api/control"
```

## 蓝牙（通用 BLE 设备）

Web 首页先扫描、列出蓝牙设备，再由用户点选目标设备连接，不再只针对 SMC-PAD：

- `GET /api/bt`：当前目标设备状态（`mac/connected/paired/trusted/name/rssi/scanning`）
- `GET /api/bt/devices`：已发现设备列表（`mac/name/paired/trusted/connected/selected`）
- `POST /api/bt?csrf=<TOKEN>`：
  - `action=scan[&seconds=3..30]`：后台扫描，默认 10 秒
  - `action=connect&mac=<MAC>`：保存目标并后台连接（含 3 次回读重试）
  - `action=disconnect|trust|untrust[&mac=<MAC>]`

目标设备写入 `$BASE/bt-device.conf` 的 `mac=` 行；BLE MIDI 桥接脚本读取该文件并按标准 BLE MIDI 特征 UUID `7772e5db-3868-4112-a1a9-f2669d106bf3` 自动发现 GATT 路径。未选择过设备时回退到 `E1_BT_MAC`（默认 SMC-PAD）。

设备路径：`/mnt/sdcard/e1-linux/e1web`

GET 控制接口已移除，避免控制动作和 token 留在浏览器历史中。状态 API 仍使用 query token；整体仍建议只在隔离局域网/AP 内使用。
