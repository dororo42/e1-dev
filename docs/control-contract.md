# E1 控制口契约（X-E1-Contract: 1）

- 状态：冻结（批次 0），2026-12-05
- 适用：e1web `api.sh`（18080）、e1rs（18090）、启动器 QML、`/drum` 页面
- 原则：本文只统一口径，不改变任何路由、参数或既有状态码；新增响应头/字段对旧调用方无害

## 1. 响应头

所有 HTTP 响应都带：

```text
X-E1-Status: ok | busy | timeout | denied | error
X-E1-Contract: 1
```

- 值大小写敏感，固定小写；未知值按 `error` 处理。
- 旧服务没有这两个头时，客户端回退为只看 HTTP 状态码（见 §3）。
- `X-E1-Contract` 缺失视为 0；调用方只在值 `>= 1` 时启用本文的严格语义。

## 2. 状态枚举

| 值 | 含义 | 调用方动作 |
| --- | --- | --- |
| `ok` | 已接受 / 已执行 / 只读成功 | 继续 |
| `busy` | 资源占用：引擎未读 FIFO、另一控制者、票据有效中、频控 | 仅幂等请求可短暂重试；带 `Retry-After` 时按其等待 |
| `timeout` | 入队或执行超过 deadline | 不自动重试（命令可能已部分写入），提示用户。e1web 已改为按 `busy` 报（见 §5）；此值保留给仍返回 504 的服务 |
| `denied` | 鉴权 / CSRF / 参数 / 方法 / 路径拒绝 | 修正请求，不重试 |
| `error` | 服务端故障（未分类 5xx / 内部错误） | 上报，指数退避 |

## 3. HTTP 状态码映射（服务端默认）

服务端未显式指定 `X-E1-Status` 时按此表补：

| HTTP | X-E1-Status |
| --- | --- |
| 200 / 201 / 202 / 204 / 3xx | `ok` |
| 304 / 206 / 101 | `ok`（协议成功，无业务含义） |
| 400 / 401 / 403 / 404 / 405 / 413 / 416 / 422 | `denied` |
| 409 / 423 / 429 / 503 | `busy` |
| 504 | `timeout` |
| 500 / 502 / 其他 | `error` |

显式值优先。例：`410` 票据失效页显式给 `denied`；`409` 双设备扫码显式给 `busy`。

## 4. 错误响应体

JSON 端点：

```json
{"ok":false,"status":"busy","error":"engine_busy","detail":"cmd_write_timeout"}
```

- `ok` 恒为 `false`；`status` 与响应头一致；`error` 为稳定的机器码；`detail` 可选、仅排障用。
- 旧字段保留：只有 `{"error":"..."}` 的老响应仍合法，客户端应先看 `status`，缺失再看 `error`。
- 成功响应可带 `"status":"ok"`（`/api/cmd` 已加）；旧客户端忽略该字段。

常用错误码：

| 错误码 | 位置 | 含义 / 处置 |
| --- | --- | --- |
| `bad_csrf` | e1web `/api/*` POST | 缺 token/csrf 参数 → 检查页面 Token |
| `bad_token` | e1web GET API | 缺 token → 重新从启动器进入 |
| `engine_not_running` | e1web `/api/cmd` 503 | 命令通道不是 FIFO（`detail`=`cmd_fifo_missing`，立即返回）或写入失败 → 先启动引擎；不得当成已下发 |
| `engine_busy` | e1web `/api/cmd` 503 | deadline 秒内未入队，`detail` 为 `cmd_write_timeout` → 不重试，查引擎 |
| `ticket_active` | e1rs `/api/ticket` 409 | 已有有效票 → 等 `retry_after` 或走控制口 `--reuse` |
| `ticket_busy` | e1rs `/api/ticket` 423 | 票据锁被活进程占用 → 约 2 s 后重试 |
| `rate_limited` | e1rs `/api/ticket` 429 | 未鉴权签票过频 → 按 `Retry-After` 等待 |
| `ticket_unconfigured` | e1rs `/api/ticket` 503 | 未配置票文件（手动测试实例）→ 用启动器 |
| `ticket_write_failed` | e1rs `/api/ticket` 500 | 写盘失败 → 查 `/tmp` 与权限 |
| `busy` / `no_engine` / `bad_mode` | e1web `/api/launch` | 启动锁占用 / 无引擎 / 参数错 |

## 5. deadline 语义

`/api/cmd`（e1web）：

- 起点：请求体读完；终点：后台 FIFO 写者退出（成功）或被 `kill -KILL`（超时）。
- `E1_CMD_DEADLINE` 默认 10，非法值回落 10，按秒计，上界夹到 15（`[ "$cmd_deadline" -le 15 ]`）；不再有 70 s 默认，因为一个不被读取的 FIFO 只说明引擎没在跑，等多久都不会变。
- 前置条件：`CMD_FIFO` 必须是 FIFO（`[ ! -p "$CMD_FIFO" ]` → 503 `engine_not_running` + `detail: cmd_fifo_missing`）。没有引擎时这个路径根本不存在，未加判断的 `>` 会创建一个没人读的普通文件并回 200 —— 真机上出现过，比 `busy` 更糟的是假成功。`control.sh` / `start-drum.sh` 都以 `rm -f` + `mkfifo` 重建，所以残留不会活过下一次启动。
- 200 只表示“命令已写入 FIFO”，**不表示** drumd / picoloop 已执行。
- 超时返回 503 + `{"ok":false,"status":"busy","error":"engine_busy","detail":"cmd_write_timeout"}`：引擎不读命令就是 busy，客户端只需要一个词；`detail` 保留原因供排障。
- 命令必须是单行、< 200 字节，利用 `PIPE_BUF` 原子性。

e1rs `/api/cmd`：`O_NONBLOCK` 打开 FIFO，无读端立即 `ENXIO` → 503 `busy`；成功同样只表示“写入管道”。其 6 s 入队 deadline 是本节 10 s 的子集（批次 3）。

启动器侧（`launcher/qml/main.qml`）对 `/api/launch` 的等待上限是 20 s（`x.timeout`），依据是 `E1_LAN_IP_WAIT`（默认 8，夹在 1–12）+ 引擎启动 sleep（约 3 s，stop 另有 5 s 等待）；客户端超时按 `busy` 文案显示（"引擎忙：控制口 20 秒未响应…"），因为它只说明响应没回来，不说明引擎没起来——再点一次由服务端立刻回已有实例。

两个上限都不允许只改一侧：`tests/test_e1web.py::CmdDeadlineContractTests` 会把 `E1_CMD_DEADLINE` 的默认/夹取值、`E1_LAN_IP_WAIT` 的夹取值和 QML 的 `x.timeout` 绑在一起校验。

## 6. 端点清单

| 端点 | 方法 | 成功 | 失败 | 备注 |
| --- | --- | --- | --- | --- |
| `/api/ping` | GET | 200 `ok` | — | 服务活着即为 `ok`；不得回 `busy` |
| `/api/state` | GET | 200 `ok` | — | 读不到状态是 `error` 不是 `busy` |
| `/api/cmd` | POST | 200 `ok` | 503 `busy`（未运行 / deadline 内未入队） | 见 §5 |
| `/api/ticket` | POST | 200 `ok` + `{ticket,exp,ttl,url}` | 409 `busy` / 423 `busy` / 429 `busy` / 500 `error` / 503 `denied` | 未鉴权只允许“无有效票”时签票 |
| `/t/<code>/` | GET | 302 `ok` | 409 `busy` / 410 `denied` | 一次性；410 页面提供“重新生成” |
| `/api/status` | GET | 200 `ok` | 401 `denied` | e1web |
| `/api/drum/state` | GET | 200 `ok` | 401 `denied` | e1web |

## 7. 客户端规则

- 启动器 QML：控制口请求 20 s 超时（覆盖 `/api/launch` 的 12 s 等地址 + 启动 sleep）；先读 `X-E1-Status`，缺失按 HTTP 回退；超时/504/503 一律按 `busy`（"引擎忙（稍后重试）"）显示；非幂等命令（start/stop/restart）不自动重试。
- `/drum` 页面：轮询失败只降级显示，不弹阻塞框。
- 票据失效页：410 提供“重新生成链接”按钮；409 提示“另一台设备正在打开，约 2 秒后重试”，不自动轮询。
- 任何页面不得把完整 token 写进 URL 之外的日志/标题。

## 8. 一次性票据（批次 1 冻结）

- 文件：`<ticket>` 单行 `<48 hex> <unix-exp>`；旁路 `<ticket>.prev` 同格式；锁目录 `<ticket>.lock/owner`。
- 原子性：锁目录 `mkdir` 是唯一闸门；`owner` 内容 `pid N / start N / owner EPOCH`；owner 已死或 starttime 变化且锁龄 ≥ 10 s 才回收，活进程锁不回收。
- 写盘：temp + rename + chmod 600；读取时过期即删（`read_checked`）。
- TTL：e1rs `E1RS_TICKET_TTL`（默认 300，夹 30–3600）；`shufflectl.sh ticket [--reuse] [TTL]` 默认 300 同样夹 30–3600。
- 频控：`E1RS_TICKET_RATE=rate/burst/per_min`（默认 `2/5/30`，rate=0 且 per_min=0 关闭）；只作用于 `/api/ticket`。
- 复用窗口：`E1RS_TICKET_REUSE_WINDOW`（e1rs 侧保留旧票到 `.prev` 的阈值）与 `E1_SHUFFLE_TICKET_REUSE`（shufflectl `--reuse` 的返回阈值）默认均为 60 s。
- `--reuse`：当前票剩余 > 60 s 时原样返回（`reused=1`），启动器刷新二维码不会顶掉屏幕上已有的码；强制换票时旧票（剩余 > 60 s）进 `.prev`，e1rs 仍接受一次。
- 未鉴权 `POST /api/ticket`：主票剩余 > 30 s 时 409 `ticket_active`（带 `exp`、`retry_after`），不覆盖。
- 410 页面文案包含实际 TTL 秒数，并提供“重新生成链接”（`<noscript>` 提示回启动器）；409 提示约 2 秒后重试。

## 9. 兼容与回滚

- 新增头/字段均为增量；旧二进制/旧页面忽略未知头。
- `X-E1-Contract` 缺失 = 0：旧客户端按 §3 的 HTTP 映射自行判定。
- 回滚：e1web 恢复旧 `reply()`、e1rs 恢复旧 `http.rs` 即可；票据文件格式不变。
- 本契约不涉及 ShuffleDrummer 原版 webroot 与域名校验。
