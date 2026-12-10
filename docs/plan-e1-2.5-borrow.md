# E1 2.5 借鉴项实施方案

- 日期：2026-12-05
- 状态：方案，仅文档；不包含代码改动，不含设备部署
- 基线：`~/E1-dev` 当前代码（`experiments/e1rs`、`e1web`、`launcher`、`drum`）
- 设备：E1 192.168.2.194，RK3308 / 512MB / kernel 4.4.143 / glibc 2.26
- 端口：e1web 18080（inetd + `api.sh`），e1rs 18090，FTP 2121（按需启动）
- 约束：不重启设备；不碰 init/inittab/SogouLunch.sh；不修改不改部署 ShuffleDrummer 原版 webroot 与域名校验；所有改动可开关、可回滚

## 0. 现状一句话

一次性票据、`X-E1-Status`、70 s 控制口 deadline 都已有可用雏形；真正缺的是“并发/失效/重发”的边界、统一的契约文本、CSRF 与幂等、单控制者、统一状态、白名单下载和可安装 PWA 的前置条件。PWA 在纯 HTTP + 局域网 IP 下不具备“可安装 + 离线”条件，这一点必须如实降级，不能用自签证书硬凑。

现状基线：

| 组件 | 已有 | 主要缺口 |
| --- | --- | --- |
| e1rs 票据 | 48 hex、300 s、temp+rename、lock 目录原子消费、失效页可重新生成 | 无 stale-lock 回收、重发会顶掉有效票、无频控、mint 与 consume 未共用锁、无并发测试 |
| e1rs 控制 | `/api/cmd` 写 FIFO，`ok`/`busy`，`X-E1-Status` 部分路由有 | 状态头不统一；无 CSRF/Origin；无命令票据/幂等；无 6 s 入队 deadline；无单控制者 |
| e1web 控制 | `/api/cmd` 70 s deadline、`X-E1-Status` 全响应、CSRF 参数 | 契约未文档化；QML 无超时；错误码语义未固定 |
| 状态 | e1web `/api/status`（shell 拼 JSON）、e1rs `/api/state` | 字段/类型不统一；无 schema；页面各自拼 |
| 下载 | e1rs 静态目录、e1web `/api/drum/files` 只读列目录、FTP | 无固定白名单下载；`reply()` 整包进内存，不能直接传大文件 |
| PWA | manifest、sw.js、图标、HTML 注入 | HTTP 非安全上下文，SW 注册失败；根页面属于 Shuffle UI；无独立壳 |
| 自检 | 进程/端口/首页/webroot/启动器/BT/磁盘余量 | 无 API 级、drum、FTP 拒绝、票据、日志/备份预算检查 |

---

## 1. 一次性扫码票据的完整化

### 现在有什么

- `experiments/e1rs/src/ticket.rs`
  - 文件格式单行 `<48 lowercase hex> <unix-exp>`；`mint()` 读 `/dev/urandom` 24 字节，`exp = now + ttl.max(30)`，temp+rename，chmod 600。
  - `consume()` 用 `create_dir(<ticket>.lock)` 做原子闸门，持锁后重读文件；过期删文件返回 `Expired`，匹配删文件返回 `Ok`，不匹配 `Invalid`，拿不到锁 `Busy`。
- `src/main.rs`
  - `POST /api/ticket`（第 163 行起）无需鉴权即 mint，TTL 常量 300；返回 `{ok,ticket,exp,ttl,url}`。
  - `/t/<code>/`（第 237 行起）先消费再 302；成功时若 token 非空设置 `e1rs` cookie；`Busy` 409、`Expired/Invalid` 410，页面内“重新生成链接”按钮会 `fetch('/api/ticket',{method:'POST'})`。
- `e1web/shufflectl.sh do_ticket`：32 随机字节 → sha256 前 48 hex，TTL 夹在 30–3600，temp+rename，输出 `ticket/exp/ttl`，供启动器控制口调用。

### 缺什么

1. **stale lock 永久 Busy**：进程在 `create_dir` 与 `remove_dir` 之间被杀，`.lock` 目录会永久留下，之后所有扫码都 409，只有重启 e1rs 或手工删目录能恢复。
2. **重发顶掉有效票**：mint 直接 rename 覆盖；启动器再点一次、或页面上任何人 POST `/api/ticket`，都会让已展示的二维码立刻失效。
3. **无频控**：`/api/ticket` 未鉴权，同一局域网任意主机可高频 mint，写盘 + 让所有二维码失效（DoS）。
4. **mint 与 consume 不共用锁**：consume 持锁读旧文件后，mint rename 新文件，consume 再 unlink——会把新票删掉。
5. **TTL 自然过期只在 consume 时处理**：过期票文件一直留在盘上；无清理；`read()` 不判断过期。
6. **失效页体验**：410 页只能手动点按钮；409 没有“谁在占用/多久后再试”；无 `Retry-After`；重试仍可能撞上同一把 stale lock。
7. **控制口重发流程**：`shufflectl ticket` 每次都换票，没有“有效则复用”，启动器重复点击会造成扫码失败；也没有审计（谁、何时、mint/consume 结果）。
8. **无测试**：没有并发消费、过期、锁残留的自动化用例。

### 怎么做

按以下顺序改，全部在 `ticket.rs` + `main.rs` + `shufflectl.sh`：

1. **统一锁**：抽出 `with_lock(path, timeout, f)`。`mint` 与 `consume` 都先 `create_dir(<path>.lock)`；锁目录内写 `pid <pid>\nstart <starttime>\nowner <unix-ts>\n`。
2. **stale lock 回收**：拿锁失败时读取 owner；若 `/proc/<pid>/stat` 不存在，或 starttime 不匹配（PID 复用），且 `owner` 超过 10 s，则 `remove_dir_all(lock)` 后重试一次。活着的同进程锁**不回收**，避免把正在消费的请求踢掉。
3. **保留上一张票**：mint 时若当前票仍有效且剩余 > 60 s，先把它原子复制到 `<ticket>.prev`；新票写主文件。`consume` 依次查主文件、`.prev`；命中即删除对应文件。这样重发后 60 s 内旧二维码仍可用。
4. **TTL 自然过期**：`read_checked()` 在 `exp <= now` 时删文件并返回 `Expired`；mint 开始时清掉过期的 `.prev`；不需要后台线程。
5. **未鉴权 mint 只允许“无有效票”**：若主票有效且剩余 > 30 s，`POST /api/ticket` 返回 409 `ticket_active`（带 `exp`、`retry_after`），不再覆盖。启动器走控制口 `shufflectl ticket`，可显式 `--reuse` 复用有效票；只有控制口/带 token 的请求允许强制换票。
6. **频控**：进程内全局令牌桶（`Mutex<TokenBucket>`），未鉴权 mint 2 次/秒、突发 5、每分钟 30；超限 429 + `Retry-After: 2` + `X-E1-Status: busy`。只对 `/api/ticket` 生效，不影响扫码。
7. **失效页**：410 保留“重新生成”按钮，增加 `<noscript>` 文案；409 增加“另一台设备正在打开，约 2 秒后重试”，不自动轮询；两种页面都带 `Cache-Control: no-store`。
8. **审计**：日志只记 6 位票据前缀、peer、动作（mint/reuse/consume ok/expired/busy）、耗时；不记完整票据；不写 token。
9. **`shufflectl ticket --reuse`**：先 `read_checked`，有效且剩余 > 60 s 直接输出；否则走统一锁 mint。默认无参数保持旧行为（强制新票），避免改坏现有启动器调用。

### 接口与数据结构

```text
ticket file v1（保持）:  "<48hex> <exp>\n"
sidecar:                 "<ticket>.prev"     同格式
lock dir:                "<ticket>.lock/owner"  "pid <n>\nstart <n>\nowner <epoch>\n"

mint(path, ttl, mode) -> Result<Ticket, MintError>
  mode = Force | Reuse | Unauthenticated
  MintError = Active{exp} | RateLimited{retry_after} | Io

POST /api/ticket
  200 {ok:true,ticket,exp,ttl,url}                  （字段不变）
  409 {ok:false,error:"ticket_active",exp,retry_after}
  429 {ok:false,error:"rate_limited",retry_after}
  503 {ok:false,error:"ticket_unconfigured"|"ticket_write_failed"}
  Header: X-E1-Status: ok|busy|denied|error

GET /t/<code>/
  302 Location: <dest>   Set-Cookie: e1rs=...（token 非空时）
  409 页面 + X-E1-Status: busy
  410 页面 + X-E1-Status: denied
```

### 兼容与回滚

- 文件格式、响应字段、路径全部保持向后兼容；`.prev` 是新增旁路文件，旧二进制忽略。
- 新增环境变量 `E1RS_TICKET_REUSE_WINDOW`（默认 60 s）、`E1RS_TICKET_RATE`（默认 `2/5/30`）；设 0 可关闭复用/频控。
- 回滚：删掉 `.prev`、恢复旧 `ticket.rs/main.rs` 即可；已在盘上的票格式不变，不需要迁移。
- 若 stale-lock 回收出问题，设 `E1RS_TICKET_LOCK_RECLAIM=0`，退回“只能重启恢复”的旧行为。

### 怎么验

1. 单元测试（`ticket.rs` 内 `#[cfg(test)]`，临时目录）：
   - mint → consume Ok → 再 consume Invalid；
   - `exp = now-1` → Expired 且文件被删；
   - 32 线程同时 consume 同一 code → 恰好 1 个 Ok，其余 Invalid/Busy；
   - 手工 `mkdir <ticket>.lock` 写入已死 pid + 旧 owner → 10 s 后可回收并成功；
   - 活进程锁不被回收。
2. 并发 shell：`seq 20 | xargs -P20 -I{} curl -s -o /dev/null -w '%{http_code}\n' http://192.168.2.194:18090/t/$T/ | sort | uniq -c` → `1×302`，其余 410/409。
3. 重发：mint A，扫码前再 mint B（控制口 `--reuse`）→ A 仍 302、B 也可 302；普通未鉴权第二次 POST → 409。
4. 失效页：手机扫已消费的链接，页面出现 410 文案与按钮；点按钮在 5 s 内跳到新链接。
5. 频控：`for i in $(seq 40); do curl -s -X POST .../api/ticket & done` → 部分 429，已有有效票不被清掉。
6. 设备侧：改 `E1RS_TICKET_TTL=35` 起一个测试实例（另一个端口），等 36 s 扫码 → 410，不重启主服务。

### 预计工作量

2 天（代码 1.5，测试/上机 0.5）。

### 风险

- stale-lock 回收是“打破原子性”的操作；判定条件必须包含 pid 存活 + starttime，不能只看 mtime，否则可能双消费。
- 复用窗口让“一次性”变成“60 s 内两次”，需要在文档和页面文案里明确；对高安全场景可设 0。
- 频控是进程内的，e1rs 重启即清零；不是对抗公网攻击的方案，只用于局域网误触/轻量 DoS。

---

## 2. 控制口 `X-E1-Status` + 70 s deadline 契约文档化

### 现在有什么

- `e1web/api.sh` 的 `reply()`（第 50–67 行）对**所有**响应统一加 `X-E1-Status`，按 HTTP 码映射：2xx/3xx→`ok`，400/401/403/404/405/413→`denied`，409/503→`busy`，504→`timeout`，其余→`error`。
- `/api/cmd`（第 1810 行起）：`E1_CMD_DEADLINE` 默认 70，非法值回落 70；后台写 FIFO，主进程每秒轮询，超时 `kill -KILL` 写者并返回 504 `{"ok":false,"status":"timeout","error":"timeout"}`；写失败返回 503 `engine_not_running`。
- e1rs `/api/cmd`：`O_NONBLOCK` 打开 FIFO，无读端立即 `ENXIO` → 503 `busy`；成功只表示“写入管道”，不代表执行。
- e1rs 只在部分路由设置 `X-E1-Status`（`/api/cmd`、`/api/ticket`、`/t/`、错误页）；`/api/ping`、`/api/state`、静态文件没有。
- 启动器 QML 的 `post()`（`launcher/qml/main.qml:235`）没有 `x.timeout`，也没有读 `X-E1-Status`。

### 缺什么

- 一份**规范性契约**：状态枚举语义、HTTP 码映射、body 形状、header 大小写、缺失时的兼容规则。
- e1rs 全路由统一 header；否则调用方无法用同一套逻辑判断。
- QML 超时与状态解释；当前 70 s deadline 对启动器等于不存在（浏览器默认无限等）。
- 明确“入队/执行/完成”的语义边界：e1web 的 200 只代表写进 FIFO，不代表 drumd/picoloop 已执行。
- 错误码清单与调用方兼容矩阵（旧客户端只看 HTTP 码，新客户端看 header）。
- 504 之后的重试语义（非幂等命令不能自动重试）。

### 怎么做

1. 新增 `docs/control-contract.md`（规范正文），本方案只保留摘要；版本号 `X-E1-Contract: 1`（新增，旧调用方忽略）。
2. 在 `e1rs/src/http.rs` 增加 `status_for(code)` 与 `write_simple` 的默认注入：调用方未显式给 `X-E1-Status` 时按 HTTP 码补；显式值优先。所有 e1rs 响应（含 `/api/ping`、`/api/state`、静态、404）都带该头。
3. e1web 保持 `reply()` 现状，补两处：`/api/cmd` 成功时 body 增加 `"status":"ok"`；所有错误 body 统一为 `{ok:false,status,error,detail?}`（保留旧 `error` 值）。
4. QML 增加统一 `rpc()`：`x.timeout = 75000`；`ontimeout` → `abort()` + 页面提示“控制口 70 s 未响应”；`onload` 读 `getResponseHeader('X-E1-Status')`，映射到 UI；对非幂等命令禁止自动重试。
5. 契约里写清 deadline 的起止：**从请求体读完开始，到 FIFO 写者退出/被杀为止**；`E1_CMD_DEADLINE` 夹在 1–300；e1rs 后续的 6 s 入队 deadline（第 3 项）是它的子集。

   > 实施修正（2026-12-10，风险清单 P1-4）：第 4 项的 `x.timeout = 75000` 与第 5 项的「夹在 1–300」都没照搬。启动器请求的是 `/api/launch`（受 `E1_LAN_IP_WAIT` 约束），75 s 只让 320×320 上的按钮看起来像死机；一个不被读取的 FIFO 等多久都不会变成能执行。现值：`E1_CMD_DEADLINE` 默认 10 夹 1–15，`E1_LAN_IP_WAIT` 默认 8 夹 1–12，QML `x.timeout` 20 s，超时按 `busy` 显示。三个数由 `tests/test_e1web.py::CmdDeadlineContractTests` 绑在一起校验，规范正文见 `docs/control-contract.md` §5/§7。
6. 明确 `/api/ping` 永远 `ok`（服务活着），`/api/state` 读不到状态是 `error` 而不是 `busy`。

### 接口与数据结构

状态枚举（header 值，大小写敏感小写）：

| 值 | 含义 | 典型 HTTP | 调用方动作 |
| --- | --- | --- | --- |
| `ok` | 已接受/已执行/只读成功 | 200/201/202/204/302 | 继续 |
| `busy` | 资源占用：引擎未读 FIFO、另一控制者、队列满 | 409/423/429/503 | 可短暂重试（幂等命令） |
| `timeout` | 入队或执行超过 deadline | 504 | 不自动重试；提示用户 |
| `denied` | 鉴权/CSRF/参数/方法/路径拒绝 | 400/401/403/404/405/413/422 | 修正请求，不重试 |
| `error` | 服务端故障（未分类 5xx） | 500/502/其他 | 上报，指数退避 |

错误 body（JSON 端点）：

```json
{"ok":false,"status":"timeout","error":"timeout","detail":"cmd_deadline=70"}
```

兼容矩阵：

| 调用方 | 现在依赖 | 改造后行为 |
| --- | --- | --- |
| 启动器 QML `post()` | HTTP 码 | 加 75 s 超时；优先读 header；缺失按 HTTP 码回退 |
| `/drum` 页面 fetch | HTTP 码 + JSON | 读 header 显示状态；缺失不报错 |
| e1web 内置页面 | reply 已带头 | 不变 |
| Shuffle 原版页面 | 不读 header | 不变（注入标签不影响） |
| curl/脚本 | 各自 | 文档给出 `-D -` 取头示例 |

### 兼容与回滚

- 纯增量：新 header、新 body 字段；旧字段保留。没有 header 的旧服务，客户端按 HTTP 码回退。
- `X-E1-Contract` 缺失视为 0；调用方只在值 ≥1 时启用严格语义。
- 回滚：删掉 QML 超时改动即可恢复旧行为；e1rs 的默认头注入可设 `E1RS_STATUS_HEADER=0` 关闭。

### 怎么验

1. 矩阵脚本：对 `/api/ping`、`/api/state`、`/api/cmd`（无读端）、`/api/ticket`（GET/POST）、`/t/过期`、静态 404 逐个 `curl -sD - -o /dev/null`，断言 header 存在且值符合表。
2. e1web：`curl -sD - -X POST --data 'x'` 到 `/api/cmd`（停 drumd）→ 503 + `busy`；`E1_CMD_DEADLINE=2` 且 FIFO 无读端 → 504 + `timeout`（约 2 s）。
3. QML：用一个只写不读的测试 FIFO 指向 e1rs，点按钮，75 s 内出现超时提示，UI 不冻结。
4. 兼容：旧版 QML（无超时）对同一服务仍工作；新版 QML 对旧服务（无 header）按 HTTP 回退。

### 预计工作量

1.5 天（契约文档 0.5，e1rs 统一头 0.5，QML 超时/状态 0.5）。

### 风险

- 504 返回后，后台写者已被 kill，但 FIFO 里可能已有半条命令；要求命令以单行 `<200 字节` 写入，利用 `PIPE_BUF` 原子性。
- 若 QML 超时小于服务 deadline，会出现“客户端已放弃、服务仍在写”；固定 75 s > 70 s。
- header 注入不能影响 `HEAD`/`304` 的 Content-Length 计算。

---

## 3. CSRF（`X-E1-Request` + Origin）与一次性命令票据、6 s 入队 deadline、幂等键

### 现在有什么

- e1rs 鉴权：`auth::authorized()` 支持 `?k=`、`e1rs` cookie、`X-E1RS-Token`；默认 `E1RS_AUTH=0`（局域网开放），`=1` 才启用。
- e1rs `/api/cmd` 直接读 body、补换行、`write_cmd()`；无 CSRF、无 Origin、无幂等。
- e1web 的 CSRF 是表单字段 `csrf` 等于 token（`has_csrf`），不是 header；只对 POST 生效。
- e1web `/api/cmd` 有 70 s deadline，但没有 6 s 入队子 deadline。
- `http::Request` 已解析 headers，可取 `Origin`、`Host`；`write_simple` 支持任意响应头。

### 缺什么

- 浏览器跨站 POST 防护：`Origin` 校验 + 自定义头（自定义头会触发预检，简单跨站表单无法伪造）。
- 适用于 e1rs 的会话/CSRF 令牌；当前默认无鉴权时，CSRF 本身没有安全意义（任何 LAN 客户端都能直接拿 token），必须和“开启鉴权 + 单控制者”一起做。
- 一次性命令票据与幂等键：重试/双击不会重复下发。
- 6 s 入队 deadline：FIFO 有读端但不消费时，`write` 可能阻塞到 70 s；需要单独上限。
- 审计与拒绝原因（`origin_mismatch`、`missing_request_header`、`idempotency_conflict`）。

### 怎么做

新增 `experiments/e1rs/src/guard.rs`，在 `main.rs` 鉴权通过后、`route()` 之前调用：

1. **Origin 校验（所有 POST）**：
   - 取 `Host`（必须存在，取第一个值）；允许的 origin 集合 = `http://<host>`、`https://<host>`；
   - `Origin` 存在且不在集合 → 403 `denied`，`error=origin_mismatch`；
   - `Origin` 缺失：浏览器同源 `fetch` 通常会带；对无 Origin 的非浏览器客户端，要求 `X-E1-Request: 1` 且 CSRF 令牌正确（见下）；
   - `/api/ticket` 也做 Origin 校验（它是未鉴权 POST，最容易被跨站触发）；不要求 CSRF。
2. **CSRF 令牌**：
   - 仅当 `E1RS_AUTH=1` 时启用严格模式；`GET /api/session`（需鉴权）生成 32 hex `csrf`，绑定当前 `e1rs` cookie 值（`HMAC-SHA256(token, csrf_seed)` 或进程内 map），返回 `{csrf, contract:1}`；
   - 所有状态变更请求要求 `X-E1-Request: 1` + `X-E1-CSRF: <csrf>`；不匹配 403 `denied`；
   - `E1RS_AUTH=0` 时只做 Origin + 自定义头（防止浏览器跨站），不宣称防住同网段直连。
3. **一次性命令票据 + 幂等**：
   - 客户端生成 `X-E1-Command: <32 hex>`；服务端 `Mutex<HashMap<[u8;16], CmdRecord>>`，上限 128，TTL 60 s，LRU 淘汰；
   - 首见：执行写 FIFO，记录 `(status, code, body_hash, exp)`；
   - 重见且 body hash 相同：**不再写 FIFO**，返回记录的 HTTP 码/body（`X-E1-Idempotent: replay`）；
   - 重见但 body 不同：409 `busy`，`error=idempotency_conflict`；
   - 记录为 `timeout` 的票据在 TTL 内重试仍返回 timeout，逼迫客户端换新键。
4. **6 s 入队 deadline**：
   - `write_cmd` 改为 `open(O_NONBLOCK|O_WRONLY)`；`ENXIO` → 立即 503 `busy/engine_not_running`（现状）；
   - 写循环：`write` 返回 `EAGAIN` 时 `poll(POLLOUT, 剩余时间)`；总预算 `E1_CMD_ENQUEUE_DEADLINE`（默认 6 s）；超时 504 `timeout/enqueue_timeout`，不写半条（单行 ≤ PIPE_BUF 保证原子）；
   - 与 e1web 的 70 s 关系：e1rs 6 s 是入队上限，后续执行不由 HTTP 等待；e1web 保持 70 s 总上限。两者不混用。
5. **body 限制**：`/api/cmd` 最多 200 字节（e1web 同值），超限 413 `denied`；去掉尾部 `\r`，禁止内嵌 `\n`（只允许结尾一个）。
6. **handler 落点**：`main.rs` 的 `/api/cmd` 分支（第 480 行）先 `guard::check_command(req, cfg, &state)`，通过后再写 FIFO；`/api/ticket` 分支（第 163 行）先 `guard::check_origin(req)`；未来 `/api/control*` 全部走同一 guard。PHP stub 路由保持不动，避免打断 Shuffle 页面。

### 接口与数据结构

```rust
struct GuardState {
    csrf: Option<[u8;32]>,                 // 仅 AUTH=1
    cmds: Mutex<HashMap<[u8;16], CmdRecord>>,
}
struct CmdRecord {
    body_hash: [u8;32],
    code: u16,
    status: &'static str,
    body: Vec<u8>,
    exp: Instant,
}

POST /api/cmd
  Header  X-E1-Request: 1
          X-E1-CSRF: <32hex>            （AUTH=1 必填）
          X-E1-Command: <32hex>         （可选；缺省则不去重）
          Origin: http://<host>         （浏览器必带；缺失按非浏览器处理）
  Body    <=200 bytes, 单行
  200/503/504/403/409/413
  Header  X-E1-Status, X-E1-Idempotent: replay|new

POST /api/ticket
  Header  Origin 必须同源（存在时）；无需 CSRF（票据本身是一次性）
```

### 兼容与回滚

- 开关：`E1RS_GUARD=0|1`（默认 0，先观察）；`E1RS_AUTH=1` 才启用 CSRF 严格模式；`E1RS_CMD_IDEMPOTENCY=0` 可关去重；`E1RS_CMD_ENQUEUE_DEADLINE` 默认 6。
- 旧页面（不带 `X-E1-Request`）在 `E1RS_GUARD=0` 下完全不受影响；开启后，内置页面需同步改 JS（一次发布，原子切换）。
- e1web 不改：它已有表单 CSRF + 70 s deadline；6 s 入队只落在 e1rs，避免 shell 无共享内存做幂等。
- 回滚：设 `E1RS_GUARD=0` 并重启 e1rs（或换回旧二进制）；命令票据 map 是内存态，丢失不影响设备。

### 怎么验

1. `E1RS_GUARD=1`：
   - 无 Origin、无 `X-E1-Request` 的 `curl -X POST /api/cmd` → 403 `denied`；
   - `Origin: http://evil` → 403；`Origin: http://192.168.2.194:18090` → 通过；
   - `E1RS_AUTH=1` 下无 CSRF → 403；正确 CSRF → 通过。
2. 幂等：起一个把每行写入计数的假 FIFO 读端；同一 `X-E1-Command` 连发 3 次 → 计数只 +1，第 2/3 次带 `X-E1-Idempotent: replay`；同键不同 body → 409。
3. 6 s：读端 `sleep 600` 不读；发 64 KB body（先绕过 200 限制的测试构建）→ ~6 s 返回 504 `enqueue_timeout`；无读端 → 立即 503。
4. 原子性：超时后检查 FIFO 读端未收到半行（读端按 `\n` 分帧）。
5. 回归：旧 QML、`/drum` 页面、Shuffle 页面在 `E1RS_GUARD=0` 下全部正常。

### 预计工作量

3–4 天（guard 1，幂等 1，6 s poll 1，测试/回归 0.5–1）。

### 风险

- **默认无鉴权时 CSRF 是伪安全**：必须在文档和实现里标明“只有 E1RS_AUTH=1 才有意义”，否则会误导。
- 幂等 map 与票据 map 都是进程内，重启丢失；客户端重试跨重启会重复执行——对非幂等命令要求客户端换键并提示。
- `poll` 在 FIFO 上对端关闭会 `POLLERR`，需要映射为 503 而不是 504。
- 单行 ≤ PIPE_BUF（Linux 4096）才能保证原子；200 字节上限满足，但测试构建放大时要注意。

---

## 4. 控制权锁 + 15 s 心跳 + takeover

### 现在有什么

- 没有任何控制者概念；任意持有 token/cookie 的客户端都能 POST。
- e1rs 是每连接一线程；`hub` 已有客户端计数（WebSocket），但没有身份/租约。
- e1web 18080 是单人局域网模型，token 即权限；启动器本地控制不经过它。

### 缺什么

- 服务器端单一控制者状态机、租约过期、心跳、接管与冲突返回。
- 页面只读态/横幅/接管按钮。
- 与命令、保存、停止等长操作的互斥（不能在有 pending 时接管）。
- 明确作用域：只锁 e1rs 18090 的控制类 POST，不锁只读状态、不锁 Shuffle 原版页面。

### 怎么做

1. `src/control.rs`：`Mutex<Option<Controller>>`，`Controller { id:[u8;16], csrf:[u8;16], acquired:Instant, last_seen:Instant, pending:u32, epoch:u64, label:String }`；全局 `epoch` 每次 acquire/takeover +1。
2. 端点（均在 e1rs）：
   - `POST /api/control/acquire`：无人或已过期 → 200，`Set-Cookie: e1ctl=<id>; Path=/; HttpOnly; SameSite=Strict; Max-Age=...`，返回 `{ok,controller_id,epoch,ttl:15}`；有人 → 423 `{ok:false,status:"busy",owner_hint:"…a1b2",since,ttl}`。
   - `POST /api/control/heartbeat`：凭 cookie；匹配 → 204 并刷新 `last_seen`；不匹配 → 423。
   - `POST /api/control/release`：匹配 → 204 清空；不匹配 → 423。
   - `POST /api/control/takeover`：仅当 `now-last_seen >= 15 s` 且 `pending == 0`；成功换主、epoch+1，旧客户端下次请求 409 `revoked`；否则 409 `{reason:"active"|"pending"}`。
   - `GET /api/control`：只读 `{owner:"none"|hint, epoch, ttl_left, pending}`，不泄露 IP。
3. 所有控制类 POST（`/api/cmd`、未来 drum/kit 保存、stop）在 guard 之后检查：无 cookie 或非当前 owner → 423（除非 `E1RS_CONTROL=0`）。
4. 心跳策略：页面 5 s 一次；`visibilitychange` 隐藏时停止，重新可见立即 beat；15 s 过期给 3 倍余量。手机锁屏/后台被节流时，服务端超时释放是预期行为。
5. 页面提示：顶部横幅三态——绿“本机控制”、黄“另一台设备控制（剩 N s）”、灰“无人控制，点击获取”；只读时禁用写入按钮；接管按钮在 `ttl_left=0` 后出现，点击二次确认。
6. 与扫码票据的关系：扫码成功后 `e1rs` cookie 是身份；控制锁的 `e1ctl` 是租约，两者独立；同一 cookie 多标签共享一个 owner id（允许），不同手机不同 id。
7. 与 e1web 18080 的关系：**不合并**。18080 仍由 token 保护、单人使用；e1rs 只锁 18090。文档明确两者边界，避免出现“锁了却还能从另一个口控制”的假象。

### 接口与数据结构

```text
Controller { id, csrf, acquired, last_seen, pending, epoch, label }
TTL = 15 s（E1RS_CONTROL_TTL）
acquire  -> 200 {ok,controller_id,epoch,ttl} | 423 {owner_hint,since,ttl}
heartbeat-> 204 | 423
release  -> 204 | 423
takeover -> 200 {ok,epoch} | 409 {reason} | 423
GET      -> 200 {owner,epoch,ttl_left,pending}
所有控制 POST -> 423 X-E1-Status: busy 或 409 revoked
```

### 兼容与回滚

- `E1RS_CONTROL=0`（默认）完全关闭；开启后仅影响 e1rs 控制 POST，只读接口不变。
- 旧客户端（无 acquire）在开启后会收到 423；因此必须与页面/启动器同批发布，或提供 `E1RS_CONTROL_SOFT=1`（无主时自动授予首个 POST，不强制 acquire）。
- 回滚：设 0 或换旧二进制；锁是内存态，重启即清。

### 怎么验

1. 两个 `curl -c jarA/-b jarA`、`jarB`：A acquire 200；B acquire 423；B takeover 409 `active`。
2. A 心跳后 `sleep 16`；B takeover 200，epoch 增加；A 再 POST `/api/cmd` → 409 `revoked`。
3. A 有待执行命令（`pending>0`，用测试注入）→ B takeover 409 `pending`。
4. 页面：两手机同开，只读端按钮灰、横幅显示剩余秒数；接管后原端 3 s 内变只读。
5. 重启 e1rs → `GET /api/control` 为 none，页面自动重新 acquire。

### 预计工作量

2–3 天（状态机/端点 1，页面 1，测试 0.5）。

### 风险

- 手机后台节流导致频繁掉锁；用 15 s TTL + 可见性心跳 + 明确横幅缓解，不要无限延长 TTL。
- 同一手机多标签共享 cookie 是特性也是风险（一个标签接管会顶掉另一个）；文档说明。
- 不要按 IP 绑定（NAT/漫游/双栈会误伤）；id 足够。
- 接管瞬间旧客户端可能已发出一个命令；用 epoch 在响应里返回，旧端收到 409 后停止，不做服务端回滚。

---

## 5. `/api/status` 统一状态契约

### 现在有什么

- e1web `/api/status`：`status.sh` 输出 `k=v` 行（`picoloop_pid/bridge_pid/inetd_pid/pcm_state/midi_packets/trigger_events/last_midi/last_trigger/uptime_s/addrs`），`api.sh` 用 awk 拼成 JSON**字符串值**；token 通过 query 校验。
- e1rs `/api/state`：`{ok,clients,midi_seq,uptime,demo}`。
- `/api/drum/state`（e1web）读 `STATE_FILE`，字段由 drumd 写。
- `/drum` 页面自己轮询多个端点；启动器 `run.sh` 调 `ctlcheck.sh`/selfcheck，不消费统一状态。

### 缺什么

- 字段清单、类型、采样来源、缺失/错误语义没有定义；现在全是字符串，页面需要自己 `parseInt`。
- 没有 schema 版本，无法安全演进。
- 页面各自拼状态，出现“引擎在跑但页面显示 idle”这类不一致。
- 没有控制者、票据剩余、磁盘余量、FTP 根等 2.5 需要的字段。
- awk 序列化会丢掉值里的 `"`/`\`，且不转义；`last_midi` 含空格/引号时 JSON 可能坏。

### 怎么做

1. 定义 v2 契约（**新增**，不改旧默认）：`GET /api/status?format=v2`；无 `format` 时保持旧字符串键，避免打断 2.5 包和现有页面。
2. 字段来源：
   - 进程/ALSA/网络：`status.sh` 扩展；
   - drum：读 `drum/state.json`（drumd 原子写）；
   - FTP：读 `ftp.pid` + 端口，不主动探测；
   - 控制者/票据：e1rs 自己提供，页面客户端合并；e1web 不跨进程读 e1rs。
   - 磁盘：`df -k /userdata /mnt/sdcard`；
   - 错误：各段采集失败进入 `errors[]`，不让整包 500。
3. 采样方式：单次请求内跑一次聚合；`status.sh` 已经有 ~10 次 fork，512MB 上 3 s 轮询可接受；页面隐藏时停轮询。若实测 >200 ms，再加 2 s 文件缓存（`/tmp/e1-status.json` + mtime），不引入常驻进程。
4. 序列化：用 `awk` 逐键转义（`\`、`"`、控制字符）或改由一个小的 `sh` 函数 `json_kv` 输出；数字字段由 `case` 校验后不加引号。禁止把 shell 变量直接拼进 JSON。
5. 页面使用：一个 `StatusStore`，3 s 轮询，失败 1→2→5 s 退避；`mode` 驱动按钮可用性；`control` 驱动横幅；`errors` 显示 toast；`ts` 超过 10 s 视为过期显示灰点。
6. 版本：`schema:2`；旧字段保留在顶层（`picoloop_pid` 等），新字段放嵌套对象；`schema` 缺失按 1 处理。

### 接口与数据结构

```json
{
  "schema": 2,
  "ts": 1764900000,
  "uptime_s": 12345,
  "mode": "idle|drum|synth|shuffle|unknown",
  "engine": {"picoloop_running": true, "pid": 123, "pcm_state": "RUNNING"},
  "drum": {"running": true, "pid": 0, "kit": "acoustic", "pads": 16, "seq": 42, "last_error": ""},
  "shuffle": {"running": false, "url": ""},
  "ftp": {"running": false, "port": 0, "root": "/mnt/sdcard", "readwrite": true},
  "midi": {"packets": 10, "last": "..."},
  "net": {"addrs": ["192.168.2.194"]},
  "disk": {"userdata_free_kb": 800000, "sdcard_free_kb": 20000000},
  "legacy": {"picoloop_pid": "123", "bridge_pid": "0", "inetd_pid": "456"},
  "errors": []
}
```

字段规则：布尔用 `true/false`；计数/秒/字节用整数；未知数值用 `0` 且 `errors` 里记原因；未知文本用 `""`；`mode` 只允许枚举值。

### 兼容与回滚

- 默认响应完全不变；`format=v2` 是加法。页面按 `schema` 选择渲染。
- e1rs `/api/state` 保持原字段；后续只加不改，页面合并时以 e1web 为设备事实源。
- 回滚：页面去掉 `format=v2` 即回到旧格式；服务端删除分支即可。

### 怎么验

1. `curl -s '.../api/status?format=v2' | jq -e '...'`：断言每个字段存在、类型正确、枚举合法；停 drumd/FTP/引擎各跑一次，确认 `errors` 与默认值。
2. 旧格式回归：不带 `format` 的 JSON 键与现在完全一致（diff 基线）。
3. 转义：构造 `last_midi='"\\<ctrl>'` 的 hex 日志行，`jq .` 不报错。
4. 性能：设备上 `for i in $(seq 100); do curl -s ... >/dev/null; done` 计时，p95 < 300 ms；页面 3 s 轮询 10 分钟无内存增长。
5. 页面：拔网线/停 e1web，页面进入退避并显示“状态过期”，恢复后自动回绿。

### 预计工作量

2 天（采集/序列化 1，页面接入 0.5，测试 0.5）。

### 风险

- `status.sh` fork 多，频繁轮询会抢 512MB 设备的 CPU；必须允许 3 s 并做缓存兜底。
- 字段一多容易变成“什么都塞”，需要严格白名单；不要把 token、票据 code、IP 全量暴露给页面。
- e1web（shell）和 e1rs（Rust）各自实现，schema 漂移风险高；用同一份 `docs/status-schema.json` 和测试脚本约束。

---

## 6. 固定白名单下载接口

### 现在有什么

- e1rs 静态文件：`safe_join` 防穿越，但**只要在 root 下就能读**；root 是 Shuffle webroot 时，任何静态文件可被匿名 GET（受 `E1RS_AUTH` 控制）。
- e1web `/api/drum/files`：列目录/浏览，只读，参数是路径；没有下载端点。
- FTP：`e1ftpd` chroot 到配置根，匿名读写；新版本根 `/mnt/sdcard` 并拒绝 `e1-linux/e1web`。
- `reply()` 把 body 作为单个 shell 变量/`printf` 输出，大文件会整包进内存。

### 缺什么

- 一个“只允许已知目录、已知类型、限大小、可审计”的下载接口；不能用任意路径参数。
- e1rs 的静态兜底不应成为通用文件服务器；需要把下载与静态页面分开。
- 大文件流式输出（e1web 当前做不到）。
- 审计日志、限速/并发限制、符号链接与 TOCTOU 防护。

### 怎么做

1. 目录白名单（服务端固定映射，客户端只给 `dir` 枚举 + `name` 单段文件名）：
   - `samples` → `/mnt/sdcard/e1-linux/drum/samples`
   - `kits` → `/mnt/sdcard/e1-linux/drum/kits`（若存在）
   - `recordings` → `/mnt/sdcard/recordings`（若存在）
   - 显式拒绝：`/mnt/sdcard/e1-linux/e1web`、`/userdata`、`/`、任何 `..`。
2. 端点：`GET /api/download?dir=samples&name=kick.wav`，`HEAD` 同路径；`name` 只允许 `[A-Za-z0-9._-]{1,128}`，拒绝 `/`、`\`、以 `.` 开头；扩展名白名单 `.wav/.flac/.mp3/.ogg/.mid/.json/.txt`。
3. 打开方式：`openat(dirfd, name, O_RDONLY|O_NOFOLLOW)`；`fstat` 必须是普通文件；`realpath` 再校验前缀（双保险）；打开后只用 fd，不再按路径读，避免 TOCTOU。
4. 大小与流式：默认上限 32 MB（`E1_DOWNLOAD_MAX_MB`），超限 413；e1rs 每连接一线程，按 64 KB `read/write` 流式输出，`Content-Length` 用 fstat；支持 `Range`（单区间）可选，先不做。
5. 鉴权：要求已扫码的 `e1rs` cookie（或 `E1RS_AUTH=1` 的 token），未授权 401；每 IP 同时最多 2 个下载（进程内计数），超限 429。
6. 审计：追加 `/mnt/sdcard/e1-linux/e1web/logs/download.log`（FTP 已拒绝该目录），字段 `ts peer session_prefix dir name bytes status ms`；单文件 256 KB 轮转 2 份；启动时确保目录存在。
7. 不扩展现有静态兜底：`safe_join` 继续只服务页面资源；下载走独立 handler，避免把 webroot 变成下载站。
8. e1web 不实现下载：它的 `reply()` 整包内存模型不适合；如果 2.5 包需要，先用 e1rs。

### 接口与数据结构

```text
GET /api/download?dir=samples&name=kick.wav
  200  application/octet-stream; Content-Length; Content-Disposition: attachment
  400  denied/bad_name|bad_dir
  401  denied/auth_required
  403  denied/not_allowed（symlink/realpath 越界）
  404  denied/not_found
  413  denied/too_large
  429  busy/too_many
  500  error/io
Header: X-E1-Status
Audit: <ts> <peer> <sess8> <dir> <name> <bytes> <status> <ms>
```

### 兼容与回滚

- 新增路由，旧路径不变；`E1RS_DOWNLOAD=0` 默认关闭，开启后才有该端点。
- 不改变 FTP 根与拒绝规则；不改变 e1rs 静态 root。
- 回滚：设 0 或删路由；审计日志可保留（只增不删，轮转）。

### 怎么验

1. 正常：`curl -sD - -o /tmp/k.wav '.../api/download?dir=samples&name=kick.wav' -b jar` → 200，`sha256sum` 与设备侧一致。
2. 穿越：`name=../e1web/token`、`name=/etc/passwd`、`dir=..` → 400；在 samples 放一个指向 token 的 symlink → 403（O_NOFOLLOW）。
3. 大小：`truncate -s 40M big.wav` → 413，且未开始传输。
4. 鉴权：无 cookie → 401；错误 token → 401。
5. 审计：每次成功/失败都有行，文件名与状态正确；日志超过 256 KB 轮转。
6. 并发：同 IP 3 个并发 → 第三个 429；不同 IP 不受影响（若按 IP 限制）。

### 预计工作量

2.5 天（handler/流式 1，白名单/安全 0.5，审计/轮转 0.5，测试 0.5）。

### 风险

- 符号链接与路径穿越是主风险；必须 `O_NOFOLLOW` + openat + fstat，不能只 `realpath`。
- 512MB 设备上并发大文件会拖慢音频线程；限 2 并发、32 MB 上限，必要时限速。
- 日志写 sdcard 可能因拔卡/满盘失败；失败不能影响下载，只丢审计并记 `errors`。
- 文件名进入日志要转义，避免日志注入。

---

## 7. PWA 壳真正可安装的前置条件

### 现在有什么

- e1rs 提供 `/manifest.webmanifest`、`/sw.js`、`/e1-pwa.js`、`/offline.html`、图标；`inject_pwa()` 在 `</head>` 前注入 manifest/图标/SW 注册标签；不改 webroot 文件。
- `sw.js` 缓存名 `e1-shuffledrummer-v1`，导航 network-first，离线回退；manifest `start_url:"/"`、`scope:"/"`、`display:"standalone"`。
- 根页面归属：若 `E1RS_ROOT` 下有 `index.html`（Shuffle 原版 webroot），返回的是 Shuffle UI + 注入标签；否则返回内置 `PAGE`。

### 缺什么（关键事实）

- **Service Worker 与安装提示要求安全上下文**：`https://` 或 `localhost`。手机访问 `http://192.168.2.194:18090` 不是安全上下文，`navigator.serviceWorker.register('/sw.js')` 会失败；Chrome 不会给“安装应用”，最多是“添加到主屏幕”的快捷方式（无离线、无 standalone 保证）。
- 没有 `isSecureContext` 检测与降级文案；页面会静默失败，用户以为离线可用。
- 根页面是 Shuffle UI，不是独立应用壳；manifest 名称/图标/起始页与应用边界不一致。
- 没有 HTTPS 终止方案；e1rs 是 std-only Rust，没有 TLS。
- 没有证书分发/信任方案（自签、IP SAN、Android 用户 CA）。

### 怎么做（结论：先降级，不硬上 HTTPS）

**方案 A（推荐，1.5 天）**：同端口、路径级应用壳 + 明确降级。
- e1rs 新增 `/app/` 路由，返回独立 HTML 壳（可先复用内置 PAGE），manifest `/app/manifest.webmanifest`，`start_url:"/app/"`、`scope:"/app/"`，`/app/sw.js`；不影响根页面归属，不碰 Shuffle webroot。
- `e1-pwa.js` 检测 `window.isSecureContext`：false 时不注册 SW，页面显示“当前为 HTTP，离线安装不可用；可用浏览器菜单 → 添加到主屏幕”。true 时正常注册。
- manifest 仍保留；Android 的“添加到主屏幕”快捷方式可用（不是 PWA 安装），iOS Safari 的“添加到主屏幕”也可用（无 SW 离线）。
- 不改 18080：e1web 仍返回原页面；PWA 壳只在 18090 `/app/`。

**方案 B（隔离，2 天）**：另开 18091 端口，专用壳 + 独立 manifest/SW/缓存。
- 优点：源（origin）独立，缓存/权限互不污染；根页面争议彻底消失。
- 缺点：多一个监听端口与启动脚本；手机要记两个地址/二维码；防火墙/服务管理多一处；HTTP 下仍不可安装。

**方案 C（HTTPS，5–10 天，不建议现在做）**：
- 三条路：Rust 引入 TLS 库（破坏 std-only、体积/构建复杂）；外挂 stunnel/openssl s_server（需交叉编译、常驻进程、内存）；上游反向代理（手机必须能访问另一台主机，失去独立音箱形态）。
- 自签证书：需要为 IP 生成 SAN=IP 的证书；手机安装用户 CA；Chrome 信任用户 CA 后 SW 才可能工作。代价：每台手机手工装 CA、恢复出厂/换机重来、证书过期、安全提示；且“安装 CA”对普通用户是高门槛。
- 公共 CA 不能给私有 IP 签发；用域名 + DNS-01 需要本地 DNS 覆盖，手机改 hosts 不可行。
- 结论：真 PWA 安装在当前“HTTP + 局域网 IP”形态下不具备条件；不要用“自签 + 忽略警告”冒充可安装。

**根页面归属对比**：

| 方案 | 根页面 | SW scope | 改动面 | 安装性 |
| --- | --- | --- | --- | --- |
| 现状 | Shuffle UI | `/` | 无 | HTTP 下不可安装 |
| A `/app/` | 不变 | `/app/` | e1rs 路由 + 壳 | 快捷方式；HTTPS 后才可安装 |
| B 18091 | 专用壳 | `/`（新源） | 新端口/启动 | 同上 |
| 换根页面 | 专用壳 | `/` | 改 webroot，**禁止** | 同上 |

### 接口与数据结构

```text
GET /app/                     -> 壳 HTML（200, X-E1-Status: ok）
GET /app/manifest.webmanifest -> start_url=/app/, scope=/app/, display=standalone
GET /app/sw.js                -> 仅 /app/ scope
GET /app/offline.html
JS: if (!window.isSecureContext) { showHttpHint(); } else { register('/app/sw.js',{scope:'/app/'}) }
```

### 兼容与回滚

- 新增路径/端口，不影响 `/`、`/drum`、Shuffle 页面；`E1RS_APP_SHELL=0` 可关闭。
- SW 缓存名带版本（`e1-app-v1`），升级 bump；离线页只缓存壳与图标，不缓存 API。
- 回滚：删路由/关开关；已安装的快捷方式只是书签，无残留服务端状态。
- 证书方案若将来做，必须独立开关、独立端口，绝不改 18090 的 HTTP 行为。

### 怎么验

1. 手机 Chrome 打开 `/app/`：地址栏无安装图标（HTTP 预期）；菜单有“添加到主屏幕”；页面显示 HTTP 降级提示；Console 无 SW 注册成功日志。
2. 强制 HTTPS（本地测试用 `openssl s_server` 或桌面反代）打开同一页：SW 注册成功、DevTools Application 可见 manifest/SW；离线刷新显示壳。
3. `curl -s .../app/manifest.webmanifest | jq`：`start_url`/`scope` 正确；`curl -sI .../app/sw.js` 的 `Content-Type: application/javascript`。
4. 回归：`/` 仍是 Shuffle 页面（或内置 PAGE），注入标签仍在；`/drum` 正常。
5. 不在设备上装 CA、不改系统证书；只做桌面/测试环境验证。

### 预计工作量

- 文档与降级（A）：1.5 天。
- 方案 B：2 天。
- 方案 C：5–10 天，且不建议。

### 风险

- 用户预期管理是最大风险：HTTP 下“装了但离线打不开”会被当成 bug；必须在页面和文档写清。
- SW 缓存旧壳导致更新不生效；用版本化 cache + `skipWaiting`/`clients.claim` 策略并测试。
- 18090/18080 两个源容易混淆 cookie/权限；PWA 壳只走 18090，文档明确。
- 自签证书一旦过期，所有已装设备同时失效；维护成本高。

---

## 8. 安装后自检与空间预算的进一步补齐

### 现在有什么

- `e1web/selfcheck.sh`：e1rs 进程、18090/18080 监听、两个首页 200、webroot 完整性、启动器 qmlscene、Bluetooth hci0/bluetoothd、磁盘余量（userdata ≥2048 KB、sdcard ≥10240 KB）；支持 `--json`。
- `launcher/install/install.sh`：单实例锁 → 固件身份 → 空间检查（payload + 被替换文件备份 + reserve）→ manifest 校验 → 原子替换 → 验证；`E1_MIN_USERDATA_KB` 默认 2048。
- `launcher/tools/ondevice-deploy-d.sh`/`-bt.sh`：时间戳 `.bak`，每个文件保留一代。

### 缺什么

1. **自检没有 API 级检查**：18090 首页 200 不等于 `/api/ping`、`/api/ticket`、`/api/cmd` 正常；18080 首页 200 不等于 `/api/status`、`/api/drum/files` 正常。
2. **没有业务检查**：`/drum` 16 pad、`drumd` 进程/状态、`drum.pads.conf` 16 行、MIDI 0–15 映射、preset 目录可读。
3. **没有安全回归**：FTP `PWD=/`、`CWD /mnt/sdcard` 550、`cd e1-linux/e1web` 550、`SITE` 502；token 文件权限 600；e1web 目录不可下载。
4. **没有票据检查**：mint → 200 且 48 hex；重复 POST 在“有效票”下应 409（第 1 项落地后）。
5. **空间预算只看 userdata 总量**：没有按目标文件系统拆分（`/userdata` vs `/mnt/sdcard`），没有备份总量/代数上限、没有 inode、没有 `/tmp`（RAM）日志上限。
6. **日志无上限**：BLE hex 日志、drumd 日志、e1web 日志只增不减；`/tmp` 是 tmpfs，会吃 RAM。
7. **自检失败分级**：现在多为 fail/通过，缺少 WARN（如 FTP 未启动是正常态）与 FAIL 区分；退出码没有约定。
8. **token 出现在命令行**：若用 `?k=<token>` 调 API，`ps` 可见；需要 `X-E1RS-Token`/本机文件读取，或至少不打印。

### 怎么做

1. **检查项编号化**：`S01 e1rs_process`、`S02 port_18090`、`S03 api_ping`、`S04 api_ticket_mint`、`S05 port_18080`、`S06 api_status_v2`、`S07 drum_state_16`、`S08 drum_pads_conf`、`S09 midi_map_0_15`、`S10 launcher_running`、`S11 launcher_idle_conf`、`S12 bluetooth`、`S13 ftp_root_deny`、`S14 token_perm`、`S15 disk_budget`、`S16 log_budget`、`S17 backup_budget`、`S18 pwa_files`。每项输出 `PASS/WARN/FAIL` + 证据一行。
2. **只读原则**：自检不 start/stop 服务、不 mint 会顶掉用户二维码的票。S04 用 `E1RS_TICKET_FILE` 指向 `/tmp` 的测试实例（或 `format=probe` 的只读端点），不在生产票文件上 mint；若做不到，S04 标 SKIP。
3. **API 检查**：优先 `X-E1RS-Token` 头（e1rs）和 `X-E1-Token`（e1web，新增支持）避免 token 进 `ps`；没有头支持时读 token 文件、用 `--config -` 方式传给 curl（curl 在设备上可能没有；busybox wget 不支持头 → 用 `printf` 走 `nc` 本机回环）。
4. **空间预算**：
   - install 前分别计算 `/userdata` 与 `/mnt/sdcard` 的目标文件、备份、reserve；两个 fs 分别判定，输出 `need_userdata_kb/need_sdcard_kb`；
   - 自检 `S15`：userdata ≥ 8 MB、sdcard ≥ 32 MB 为 PASS，2–8 MB / 10–32 MB 为 WARN，低于旧阈值 FAIL；
   - `S17`：`.bak` 总大小 > 32 MB 或代数 > 2 → WARN；
   - `S16`：`/tmp` 使用 > 8 MB、单个日志 > 1 MB → WARN，并建议轮转。
5. **日志轮转**：在启动脚本里对 `ble-midi-hex.log`、`drumd.log`、`download.log` 做 256 KB–1 MB × 2 的轮转；不新增常驻进程。
6. **退出码**：0 全 PASS/WARN；1 有 FAIL；2 自检自身错误（命令缺失/权限）。`--json` 输出 `{schema,ts,checks:[{id,state,detail}],summary}`。
7. **不重复造轮子**：FTP 检查复用 `ftpctl.sh status` 的 pid/port/root；不主动 start FTP；S13 若 FTP 未运行标 SKIP，运行中用 `curl ftp://127.0.0.1:2121/` + `-Q "CWD /mnt/sdcard"` 断言 550。
8. **文档**：`docs/selfcheck.md` 列出每项含义、FAIL 的处置、哪些是 WARN 可忽略。

### 接口与数据结构

```text
selfcheck.sh [--json] [--fast]
  exit 0 | 1 | 2
  JSON: {"schema":1,"ts":...,"summary":{"pass":n,"warn":n,"fail":n,"skip":n},
         "checks":[{"id":"S03","state":"pass|warn|fail|skip","detail":"..."}]}

空间预算（install 前）:
  need_userdata_kb = payload_userdata + backup_userdata + E1_MIN_USERDATA_KB
  need_sdcard_kb   = payload_sdcard   + backup_sdcard   + E1_MIN_SDCARD_KB
  两者分别与 df 比较，任一不足即 fail，并输出分解
```

### 兼容与回滚

- 自检只读，无回滚问题；新增检查默认 WARN 不 FAIL，观察一版后再收紧。
- 空间阈值用环境变量覆盖；旧设备/旧布局不会因新阈值直接失败。
- 日志轮转是启动脚本行为，保留旧日志改名，不删除；可关 `E1_LOG_ROTATE=0`。

### 怎么验

1. 正常设备：`selfcheck.sh --json | jq` 全 PASS/WARN，退出 0；逐项与手工命令对照。
2. 故障注入：停 e1rs → S01/S02/S03 FAIL；停 drumd → S07 WARN/FAIL；FTP 启动后 `cd e1-linux/e1web` → S13 FAIL；`chmod 644 token` → S14 FAIL。
3. 空间：把 sdcard 填到剩 20 MB → install 前拒绝并给出 `need_sdcard_kb`；自检 S15 WARN。
4. 日志：把 BLE 日志写到 2 MB，跑轮转，确认两份且总量受控。
5. token 不泄露：`ps w` 看不到 token；`--json` 输出不含 token/票据 code。

### 预计工作量

1.5 天（检查项 1，空间/日志 0.5）。

### 风险

- 自检调用 API 可能改变状态（mint 顶票、FTP 启停）；必须坚持只读，S04 用测试票文件或 SKIP。
- 阈值收紧会造成“正常设备报 FAIL”；先 WARN 一版，按实测调。
- busybox 工具能力有限（无 curl 头、无 python），实现要用 `nc`/`wget` 兼容路径，并在缺工具时标 SKIP 而不是 FAIL。

---

## 9. 建议实施顺序（分批次）

依赖关系：第 2 项（契约）是第 3/5 项的前置；第 4 项（控制者）是第 3 项严格 CSRF 的身份基础；第 1、8 项相互独立。

| 批次 | 内容 | 依赖 | 预计 | 退出标准 |
| --- | --- | --- | --- | --- |
| 0 | 第 2 项：只写 `docs/control-contract.md`，冻结状态枚举/HTTP 映射 | 无 | 0.5 天 | 文档评审通过；不改代码 |
| 1 | 第 1 项票据完整化 + 第 8 项只读自检/预算 | 无 | 3–4 天 | 并发 1 次消费、stale lock 可恢复、重发不顶票；selfcheck 全项可跑 |
| 2 | 第 5 项状态 v2 + 第 6 项白名单下载 | 2 | 4–5 天 | v2 schema 测试通过；下载穿越/超限/审计全过；旧格式不变 |
| 3 | 第 3 项 guard（Origin/CSRF/幂等/6 s）+ 第 4 项控制者锁 | 2、4 | 5–7 天 | 双手机锁冲突/接管/心跳全过；FIFO 无半行；旧页面回归 |
| 4 | 第 7 项 `/app/` 壳 + HTTP 降级文案（HTTPS 仅文档） | 2 | 1.5 天 | 手机可“添加到主屏幕”；明确提示不可离线；根页面不变 |

总计约 14–18 个工作日（不含设备部署与现场排障）。

**先决条件（不属于以上 8 项）**：当前设备只有 18080 HTTP 可达，adb/SSH/FTP 写通道都不足以部署项目目录。任何一项落地前，先恢复 USB adb 或可控的部署通道；否则代码只能停在仓库，无法上机验证。不要把“方案完成”当成“已部署”。

---

## 10. 明确不建议做

1. **为 PWA 安装上自签 HTTPS（第 7 项方案 C）**：需要每台手机装 CA、IP SAN、证书续期；收益是离线壳，成本与安全风险不成比例。当前形态改用“添加到主屏幕”快捷方式，并在页面明说 HTTP 限制。
2. **替换 18090 根页面为专用 PWA 壳**：根页面属于 Shuffle UI/域名校验范围，换根会破坏既有入口；用 `/app/` 或独立端口。
3. **把 e1web 和 e1rs 合并成一个控制面**：18080 是 shell/inetd，18090 是 Rust；合并要么重写 inetd，要么让 Rust 起 shell，都会扩大故障面。保持两个口、各自契约、页面合并状态即可。
4. **在 `E1RS_AUTH=0` 时宣称 CSRF 防护**：无鉴权时任何 LAN 客户端都能直接调用；只做 Origin/自定义头用于挡浏览器跨站，不当作安全边界。
5. **任意路径下载 / 复用静态 `safe_join` 做下载**：必须固定白名单 + `O_NOFOLLOW` + 大小上限；否则等于把 webroot/token 暴露成下载站。
6. **在 e1web shell 里实现幂等/命令票据**：inetd 每请求一个进程，没有共享内存；用文件锁做会引入新的并发故障。幂等只落在 e1rs。
7. **把 70 s deadline 缩到 6 s 全局**：drum 保存/停止等操作需要更长；6 s 只作为 e1rs 的入队子 deadline，e1web 保留 70 s。
8. **为每个功能加常驻守护进程**：512MB 设备上常驻进程的收益低于风险；用请求内聚合 + 文件缓存 + 页面轮询。

---

## 附：落地时的统一约定

- 所有新能力用环境变量开关，默认关闭或保持旧行为：`E1RS_TICKET_*`、`E1RS_STATUS_HEADER`、`E1RS_GUARD`、`E1RS_CONTROL`、`E1RS_DOWNLOAD`、`E1RS_APP_SHELL`、`E1_CMD_ENQUEUE_DEADLINE`。
- 不修改 ShuffleDrummer 原版 webroot 文件与域名校验；PWA 只注入响应，不改盘上文件。
- 改动前时间戳 `.bak` + 旧→新 md5；部署不重启设备，服务用 `shufflectl stop && start`。
- 二进制/样本不进 git；文档与脚本进 git。
- 每批完成后按“已验证（贴命令输出）/ 未验证（待设备在线）”分开回报，不把未实测写成已证实。
