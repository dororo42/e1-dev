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

设备路径：`/mnt/sdcard/e1-linux/e1web`

GET 控制接口已移除，避免控制动作和 token 留在浏览器历史中。状态 API 仍使用 query token；整体仍建议只在隔离局域网/AP 内使用。
