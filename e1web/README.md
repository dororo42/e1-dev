# e1web

第一阶段浏览器控制面，纯 shell + `inetd`，无编译依赖。

- 默认监听：`0.0.0.0:18080`
- 首页：`/`
- JSON 状态：`/api/status`
- 控制：
  - `/api/control?action=start`
  - `/api/control?action=stop`
  - `/api/control?action=restart`

设备路径：`/mnt/sdcard/e1-linux/e1web`

注意：当前 PoC 未加认证，只能用于隔离局域网/AP。后续应加 token 或 Basic Auth。
