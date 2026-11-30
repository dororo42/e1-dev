# e1web

第一阶段浏览器控制面，纯 shell + `inetd`，无编译依赖。

- 默认监听：`0.0.0.0:18080`
- 首次启动生成 token：`/mnt/sdcard/e1-linux/e1web/token`
- 访问格式：`http://<E1-IP>:18080/?token=<TOKEN>`
- 首页：`/?token=...`
- JSON 状态：`/api/status?token=...`
- 控制：
  - `/api/control?action=start&token=...`
  - `/api/control?action=stop&token=...`
  - `/api/control?action=restart&token=...`

设备路径：`/mnt/sdcard/e1-linux/e1web`

仍建议只在隔离局域网/AP 内使用；token 是查询参数，浏览器历史可能记录 URL。生产版应改 Basic Auth 或 POST + CSRF。
