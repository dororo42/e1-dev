# E1 2.5 借用项：批次 0/1 交接（2026-12-05）

本文给接手的人用：不读聊天历史，也能知道设备现在是什么状态、这一批改了什么、
哪些已经实测、哪些还没上机、下一步做什么、常用命令怎么敲。

**最新状态以 §11（A 收尾 / B 两行去 token / C ReaderServer）为准；前面各节的进程号、md5 与验证结论是当时记录，不是当前快照。**

方案原文：`docs/plan-e1-2.5-borrow.md`（批次 2/3/4 未实施）。

---

## 1. 设备与部署通道

| 项 | 值 |
| --- | --- |
| 设计主机 | `doro@192.168.2.144`（免密 SSH；adb 只在这台机器上） |
| adb 序列号 | `9bf85236432e9459`（`adb devices` 显示 `device`） |
| E1 地址 | `192.168.2.194`；22 端口关闭，18080 / 18090 可达，FTP 2121 按需启动 |
| 系统 | RK3308 aarch64，glibc 2.26，kernel 4.4.143，512 MB |
| 分区 | `/userdata` 约 1008 MB；`/mnt/sdcard` 约 26.6 GB（`/data`+`/userdata` 不在备份范围） |
| 当前进程 | `e1rs` pid=3724（静态二进制）；原生 `SogouE1` pid=20778；启动器已按空闲退出 |
| 部署方式 | 本机编辑 → `scp` 到 144 → `adb push` 到设备；设备侧先时间戳 `.bak` 备份并记录旧→新 md5 |
| 设备路径 | `/mnt/sdcard/e1-linux/e1web/`（api.sh、shufflectl.sh、selfcheck.sh、e1rs）<br>`/userdata/system/launcher/`（run.sh、qml/） |
| 备份位置 | 部署时 `*.bak-20261205-095828`（e1web 四件 + launcher main.qml）；selfcheck 另有 `backup-20261205-1040-selfcheck.sh.bak` |

约束仍然有效：不重启设备；只允许为 UI 重启 `qmlscene`/`SogouE1`；不碰
init/inittab/SogouLunch.sh；不改 ShuffleDrummer 原版 webroot 与域名校验；
二进制与样本不进 git。

---

## 2. 仓库

- 仓库：144 上 `~/E1-dev`，分支 `main`。
- 本批开始前的最近提交：

```text
5ea90f1 docs: add E1 2.5 borrow implementation plan
69de73c drum: show the stored load error when opening a pad sound editor
28eb4bb launcher: move native exit to tools page and make idle exit unconditional
f4aa0a7 deploy: preflight free space and prune to one backup
f871364 launcher: split home/tools/QR into components with swipe preview
```

- 本批提交（批次 0/1 + 本文档）就是 `handoff.md` 所在的那次提交；用
  `git log -1 --stat` 可以看到全部文件。
- 本批涉及的文件（路径相对仓库根）：

```text
docs/control-contract.md          （新增，批次 0 契约冻结）
docs/handoff.md                   （新增，本文）
experiments/e1rs/src/main.rs      （票据签票/频控/409/423/429、契约头）
experiments/e1rs/src/http.rs      （X-E1-Status / X-E1-Contract 注入）
experiments/e1rs/src/ticket.rs    （共用锁、stale 回收、.prev、read_checked）
e1web/api.sh                      （契约头、错误体、X-E1-Token、ticket --reuse）
e1web/shufflectl.sh               （ticket --reuse/共用锁/原子写）
e1web/selfcheck.sh                （S01–S19 与 PASS/FAIL/SKIP + JSON）
launcher/install/install.sh       （按文件系统拆分的空间预算）
launcher/qml/main.qml             （X-E1-Status 优先 + 75 s 超时）
```

- 仓库里还有与本批无关的未提交改动（`e1web/README.md`、`e1web/control.sh`、
  `picoloop-e1/*`、`tests/test_e1web.py` 等），提交时**不要**一起带上；
  `experiments/e1rs/target/`、`Cargo.lock` 也不进本批提交（产物/锁文件策略沿用仓库现状）。
- 远端：`origin`（GitHub）。推送通道不稳（代理 503），本批只做一次普通
  `push`，失败不改写历史、不 force。接手前用
  `git status` 和 `git log origin/main..HEAD` 判断哪些提交还在本地。

---

## 3. 已上线（设备）与验证结果

### 3.1 部署摘要（旧→新 md5）

| 文件 | 旧 md5 | 新 md5 |
| --- | --- | --- |
| `/mnt/sdcard/e1-linux/e1web/api.sh` | `7394a33d4187aa9523c36f66b66b6fa0` | `06ef88e92da8056918fbe06055e8c3b7` |
| `/mnt/sdcard/e1-linux/e1web/shufflectl.sh` | `b6212efc9654694ac609b498f44b9693` | `5c6fb4f8322f311747649f8d93ef0b18` |
| `/mnt/sdcard/e1-linux/e1web/selfcheck.sh` | `1c13b65436315025010da969e747d7d6` | `a35bb04982a1ab9b3e8ae35284f03888` |
| `/mnt/sdcard/e1-linux/e1web/e1rs` | `950445607615dc56fa2792b11d855263` | `79b0e18a989f2408665e581d94306c20` |
| `/userdata/system/launcher/qml/main.qml` | `245ae72376e6fe5dd49d7d2493c0662e` | `461587545625a7aad20302dffba0ce6a` |

`e1rs` 为静态链接，sha256
`615bb9276f39f07601923a46d2e527db2cf7d2da78caa136a7b10a4d8e5c2c7f`。
服务用 `shufflectl stop && start` 换成新二进制（pid 3724），未重启设备。

### 3.2 selfcheck（设备实测，EXIT=0）

```text
PASS S01 e1rs_process         pid=3724
PASS S02 port_18090           LISTEN
PASS S03 api_ping             pong + status/contract headers
PASS S04 api_ticket_mint      code=48hex mode=600 ttl_left=120 reuse=same lock=clean
PASS S05 port_18080           LISTEN
PASS S06 api_status           json keys + X-E1-Contract
PASS S07 drum_state           idle (drumd not running)
PASS S08 drum_pads_conf       16 lines
PASS S09 midi_map_0_15        pads 0-15 -> notes 52-67
PASS S10 launcher_running     native SogouE1 pid=20778 (idle exit)
SKIP S11 launcher_idle_conf   launcher idle; run.sh default=300s
PASS S12 bluetooth            hci0 present
SKIP S13 ftp_root_deny        ftp stopped (root=/mnt/sdcard)
PASS S14 token_perm           token 600
PASS S15 disk_budget          userdata=932548KB sdcard=25745672KB
PASS S16 log_budget           /tmp used=996KB; logs <1MB
PASS S17 backup_budget        count=38 size=6876KB gen_gt2=7; warn
PASS S18 pwa_files            manifest+sw 200
PASS S19 webroot              files=637 index+shim+assets+main.js
SUMMARY pass=17 fail=0 skip=2
```

S11 的语义：`token.js` 在 tmpfs，启动器空闲退出时会连同 `/tmp/e1launcher`
一起被 `run.sh` 删掉；只要 S10 看到原生 `SogouE1`，S11 改为 SKIP 并核对
`run.sh` 的默认 IDLE（300 s），不再误报 FAIL。

### 3.3 批次 1 票据行为（设备实测；隔离实例端口 18190）

测试实例：`E1RS_TICKET_FILE=/tmp/b1ticket`，不碰生产票文件；每次用
`E1RS_TICKET_TTL` 控制 TTL。

| 项 | 输出 |
| --- | --- |
| 签票 200 | `HTTP/1.1 200 OK`，`X-E1-Status: ok`，`X-E1-Contract: 1`，`ttl=35`，`ticket` 长度 48 |
| 文件形态 | `-rw------- 60 bytes`，单行 `<48hex> <exp>`，`/tmp/b1ticket.lock` 不存在 |
| TTL 自然过期 | 等 36 s 后 `GET /t/<code>/` → `HTTP/1.1 410 Gone`，`X-E1-Status: denied`，页面含“重新生成链接”“有效期 35 秒”，票文件已被删除 |
| 并发消费（20 路） | `1×302`、`2×409`、`17×410`；之后票文件不存在（只有一个成功） |
| 有效票再签（未鉴权） | `HTTP/1.1 409 Conflict`，`X-E1-Status: busy`，`{"ok":false,"status":"busy","error":"ticket_active","exp":...,"retry_after":300}` |
| 410 页重新生成 | 页面含 `button id="b"`“重新生成链接”与 `fetch(`；模拟按钮 `POST /api/ticket` → 200，新 code 48 位，`GET` 新链接 → 302 |
| 频控（默认 2/5/30，40 路并发 POST） | `1×200`、`4×409`、`35×429`；429 带 `Retry-After: 1`，体 `{"ok":false,"status":"busy","error":"rate_limited","retry_after":1}` |
| 控制口签票 18080 | `POST /api/shuffle/ticket?csrf=…`（`X-E1-Token` 头）→ `HTTP/1.1 200`，`X-E1-Status: ok`、`X-E1-Contract: 1`，`ticket_len=48`，`ttl=283`（`--reuse` 复用屏幕上的票），`url_shape=ok`，host=`192.168.2.194:18090`；同一 code 消费两次 → `302` / `410` |

说明：控制口的请求体方式（`csrf` 放 body）在这台设备的 inetd 上用裸 telnet
复现时得到 403 `bad_csrf`（服务端把首包读完后再交给 CGI 的缓冲行为），
真实客户端（启动器 QML / 页面 `fetch`）用的就是 query 形式 `?csrf=`，
实测 200。body 形式的 `has_csrf` 逻辑没有改，浏览器路径不受影响。

### 3.4 启动器 QML（设备实测）

- 部署文件 md5 `461587545625a7aad20302dffba0ce6a`，含 `rpcStatus()` 与
  `x.timeout = 75000`。
- 以 `E1_LAUNCHER_IDLE=12` 跑一次 `run.sh`：退出码 **42**，日志末行
  `qml: idle 12s reached: returning to native`，无 QML 语法/运行错误；
  `/tmp/e1launcher` 已清理，原生 `SogouE1` 仍在。
- 未实测：真实 504/busy/denied 响应下的提示文案（需要制造超时或占用）；
  映射逻辑与 75 s 超时已经随本次运行加载，但没有触发失败分支。

### 3.5 FTP（本轮复验）

- 启动：`running=1 pid=27168 host=192.168.2.194 port=2121 root=/mnt/sdcard readwrite=1`。
- 顶层列举：直接看到 `GUIDE.txt`、`feedback/`、`e1_rootfs.tgz` 等（根就是 `/mnt/sdcard`）。
- 拒绝子树：`curl ftp://…/e1-linux/e1web/` 返回码 9（FTP access denied），
  直接取 `e1-linux/e1web/api.sh` 同样 rc=9。
- 复验后已停止：`running=0 released=1`（因此 selfcheck S13 本轮为 SKIP）。

### 3.6 上一轮已上线项（未在本次重复操作）

- 启动器三处交互（首页两行、右滑页顶部【E1 原生系统】、空闲回原生）此前已上机验证；
  本轮只补了 QML 状态/超时改动并做了上面的短 IDLE 运行。
- `/drum` 4×4 共 16 pad、单 pad 音色（kit / preset / 绝对路径）此前已用内置浏览器
  实际点击验证；本轮复核了配置层（S08 16 行、S09 0–15 → 52–67）。

---

## 4. 未上机 / 未完成

1. **QML 失败分支**：504 timeout、`busy`、`denied` 文案没有在真机上被触发过；
   只验证了文件加载、运行与空闲退出。
2. **install.sh 空间拆分**：只在设备 `/tmp` 的假根（`E1_ROOT`）跑过四组用例
   （见 §5），没有在真机上执行完整安装；真机文件此前已逐个部署，不需要再整体安装。
3. **生产票据 TTL**：短 TTL 只在隔离实例（18190）验证；生产 18090 仍是 300 s。
   `E1RS_TICKET_TTL` 的夹取范围是 30–3600。
4. **重启恢复**：本轮没有重启设备，boot 后 launcher/服务自恢复没有重新验证。
5. **批次 2/3/4**：未实施，见 §7。

---

## 5. 安装器假根用例（设备 `/tmp`，不碰真实路径）

`E1_ROOT=/tmp/instroot`，8 个真实文件（run.sh、main.qml、HomePage、QrOverlay、
api.sh、shufflectl.sh、bt-up.sh、drum.html），目标路径与真机一致。

| 用例 | 结果 |
| --- | --- |
| 正常 | `free_userdata_kb=249916 need_userdata_kb=2120 free_sdcard_kb=249916 need_sdcard_kb=10408`；`payload=ok files=8`；`key_strings=ok`；`INSTALL_OK files=8`；安装后 api.sh md5 与 stage 相同；备份 1 份 |
| userdata 不足 | `INSTALL_FAIL low_space_userdata:249876KB<1000000071KB(payload=56+backup=16+reserve=999999999)`；目标仍是旧内容 |
| sdcard 不足 | `INSTALL_FAIL low_space_sdcard:249872KB<1000000167KB(payload=152+backup=16+reserve=999999999)`；目标仍是旧内容 |
| 安装后注入失败 | `INSTALL_FAIL test_injected_after_install` → `ROLLED_BACK …`；api.sh 恢复为旧 md5；无 `.tmp.*` 残留、无锁残留 |

关键点：预算按目标文件系统拆分（`payload_u+backup_u+MIN_KB` 与
`payload_s+backup_s+NSD_KB`），不会再用一个总量同时卡两个分区。

---

## 6. 已知问题与坑

- **adb 掉线**：先 `adb kill-server; adb start-server`，再 `adb devices`；
  设备 22 端口是关的，不要指望 SSH 直连。
- **fb0 全黑**：UI 被杀死或 DRM 未接管时屏幕会黑；正常退出走原生 `SogouE1`，
  启动器有 15 s DRM 看门狗。
- **push non-fast-forward**：远端被别处更新时不要 rebase/force；普通 push 失败就
  如实记录，把本地提交留给接手人处理。
- **Chrome 宽度下限**：移动 Chrome 视口有约 500 px 下限，320×320 截图/离屏
  不能代表手机真实换行，排版以真机为准。
- **QML `FlipY`**：抓屏/离屏渲染时注意坐标系翻转；320 图需人眼确认方向。
- **e1rs 必须静态链接**：动态构建会要求 GLIBC 2.28–2.34，设备只有 2.26。
  构建配方见 §8，脚本是 `tools/build-all.sh`（P2-2 起不再是口口相传的临时命令）。
- **busybox 1.27 工具缺口**：没有 `stat/nc/curl/python`，`wget` 不支持 POST；
  设备侧 POST 可用 `{ cat req; sleep 2; } | telnet 127.0.0.1 <port>`（stdin
  保持打开才会发送），或直接用页面/启动器。
- **token 纪律（更正）**：设备 token 不打印、不写进文档、不进 URL 日志，不另写
  临时凭据文件；只有设备既有的 `e1web/token*` 凭据路径可作为凭据文件。本轮测试
  fixture 使用空 TOK，不取设备 token；生产 run.sh 既有运行时生成逻辑未扩展。
  二维码只比较 URL 的 sha256。
- **`/tmp/e1launcher` 是临时的**：启动器退出即删，`token.js` 不在时不要当成故障；
  S11 已按此语义处理。
- **频控默认值**：`E1RS_TICKET_RATE=2/5/30`（2/s，突发 5，每分钟 30），
  只作用于 `/api/ticket`；调 0/0/0 可关闭。
- **备份保留**：install.sh 只保留最近一份完整备份，旧的会 `pruned_backup=…`。
- **未鉴权签票守卫**：主票剩余 > 30 s 时返回 409 `ticket_active`，不会覆盖；
  启动器刷新二维码用 `ticket --reuse`，剩余 > 60 s 时原样返回。

---

## 7. 下一步待办

| 批次 | 内容 | 依赖 | 退出标准 |
| --- | --- | --- | --- |
| 2 | 状态 v2（`/api/status` schema）+ 固定白名单下载 | 批次 0 契约 | v2 schema 测试通过；下载穿越/超限/审计全过；旧格式不变 |
| 3 | guard（Origin/CSRF/幂等/6 s 入队）+ 控制者锁（15 s 心跳/takeover） | 批次 0、控制者 | 双手机锁冲突/接管/心跳全过；FIFO 无半行；旧页面回归 |
| 4 | `/app/` 壳 + HTTP 降级文案（HTTPS 只写文档） | 批次 0 | 手机可“添加到主屏幕”，明确不可离线；根页面不变 |

需要用户确认/现场配合的点：

1. 批次 2 的状态 v2 是否要保留 `/api/status` 旧字段（建议保留一版）。
2. 批次 3 的 6 s 入队 deadline 只落在 e1rs，e1web 仍 70 s，是否符合现场操作节奏。
3. 批次 4 的 `/app/` 入口放在哪个端口/路径，是否要在启动器加按钮。
4. 生产票据 TTL 是否长期保持 300 s；频控默认 2/5/30 是否合适。
5. 浏览器失败分支（504/busy/denied）文案需要一次真机触发确认。

---

## 8. 关键命令速查

### 交叉构建五个二进制（drumd / e1ftpd / e1webd / e1qr / e1rs）

配方在 `tools/build-all.sh`，容器版本在 `tools/Dockerfile`。在 144 上直接跑：

```sh
cd /home/doro/E1-dev
tools/build-all.sh --keep-going            # 产物 + 门检查写入 build/aarch64/
```

它需要两份固定输入，都不在仓库里（`tools/Dockerfile` 写清来源与哈希）：

- `oldcrt`：解包后的 Ubuntu Xenial `libc6-dev_2.24-9ubuntu2.2_arm64.deb`
  （sha256 `1c8034d3711ec1ab8af7028ca7e37be3fa415be8e7cc5f01804062e806cc7c82`，
  old-releases.ubuntu.com 仍可下载）。本机现成副本在
  `/home/doro/vmpc-spike/oldcrt/root`，脚本会自行探测。
- `devlib`：从 **E1 本体** pull 的 7 个运行库（`libc-2.26.so`、`libpthread-2.26.so`、
  `libm/librt/libdl-2.26.so`、`ld-2.26.so`、`/usr/lib/libasound.so.2.0.0`）。
  设备的 glibc 在扁平的 `/lib` 下，没有 `aarch64-linux-gnu` 子目录，所以随便找一个
  rootfs 解包都会出错——本轮就遇到一个路径看起来对、实际是 glibc 2.38 的 rootfs，
  它连得出来但设备上跑不起来，`gate_sysroot_libc` 就是为这个加的。

脚本自带的门（每个产物都要过）：AArch64、静态产物无 `NEEDED`、动态产物只允许
`libasound.so.2 libpthread.so.0 libc.so.6`、`Type: EXEC`（非 PIE）、未定义符号的
glibc 版本上限 ≤ 2.26、无 `__isoc23_*`、无 `__stack_chk_*`；另外用编译期数组断言确认
头文件确实是 2.20–2.26 那一份，而不是靠路径猜。本轮实测：`e1rs` 产物与设备在跑的
那份**逐字节一致**（`86918e01544d2d2d19dd3091bca22fdd`），`drumd` 产物过全部门并在设备上
用 `--device null` 起停正常（`9a60577d3752cfe2940cf479b5c19c00`）。三个静态 C 目标能重建出
过门的产物，但与设备上那份不是同一串字节——它们当年是另一个 gcc 编的。


部署一个文件（在 144 上执行；先备份、再看旧→新 md5）：

```sh
scp <local_file> doro@192.168.2.144:/tmp/<name>
ssh doro@192.168.2.144 '
  adb push /tmp/<name> /tmp/<name>.new >/dev/null
  adb shell "TS=$(date +%Y%m%d-%H%M%S); D=/mnt/sdcard/e1-linux/e1web
    md5sum $D/<name>; cp -p $D/<name> $D/<name>.bak-$TS
    mv /tmp/<name>.new $D/<name>; chmod 755 $D/<name>; md5sum $D/<name>"'
```

（launcher 文件把 `D` 换成 `/userdata/system/launcher`，QML 还要经既有监督链重建
运行时副本；不要在原生 UI 旁手工并行启动 `run.sh`，安全顺序见 §10.6。）

服务重启（不重启设备）：

```sh
adb shell 'sh /mnt/sdcard/e1-linux/e1web/shufflectl.sh stop && sh /mnt/sdcard/e1-linux/e1web/shufflectl.sh start 192.168.2.194'
```

自检（设备上跑，期望 EXIT=0）：

```sh
adb shell 'sh /mnt/sdcard/e1-linux/e1web/selfcheck.sh; echo EXIT=$?'
adb shell 'sh /mnt/sdcard/e1-linux/e1web/selfcheck.sh --json'
```

票据隔离测试（TTL 35，端口 18190，不碰生产票文件）：

```sh
# 设备侧启动
adb shell 'setsid env E1RS_BIND=0.0.0.0:18190 E1RS_ROOT=/mnt/sdcard/e1-linux/shuffle/webroot \
  E1RS_AUTH=0 E1RS_TICKET_FILE=/tmp/b1ticket E1RS_TICKET_TTL=35 \
  E1RS_TICKET_RATE=0/0/0 E1RS_MIDI_FIFO=/tmp/b1-midi.fifo E1RS_CMD_FIFO=/tmp/b1-cmd.fifo \
  /mnt/sdcard/e1-linux/e1web/e1rs >>/tmp/b1rs.log 2>&1 </dev/null &'
# 144 侧
curl -s -D - -X POST http://192.168.2.194:18190/api/ticket
seq 1 20 | xargs -P20 -I{} curl -s -o /dev/null -w '%{http_code}\n' \
  "http://192.168.2.194:18190/t/<code>/" | sort | uniq -c
# 清理
adb shell 'kill <pid>; rm -f /tmp/b1ticket /tmp/b1ticket.prev; rm -rf /tmp/b1ticket.lock'
```

安装器假根（设备 `/tmp`，不碰真实路径）：

```sh
# stage 由真实文件复制成 8 项，files.tsv/manifest.sha256/target.conf 见 test-batch1/test-install.sh
adb shell 'E1_ROOT=/tmp/instroot E1_LOCK=/tmp/insttest.lock sh /tmp/inst/install.sh /tmp/inststage'
```

e1rs 静态构建（144；Xenial sysroot + crt-static）：

```sh
PATH=/tmp/e1rust/official/bin:$PATH \
CARGO_HOME=/tmp/e1rust/cargo-home CARGO_NET_OFFLINE=true \
CARGO_BUILD_TARGET=aarch64-unknown-linux-gnu \
CARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_LINKER=aarch64-linux-gnu-gcc \
CARGO_TARGET_DIR=/tmp/e1rust/poc-target \
RUSTFLAGS="-C link-arg=--sysroot=/tmp/e1rust/xenial -C target-feature=+crt-static" \
cargo build --release
```

单元测试（144 本机，非交叉）：

```sh
cargo test --manifest-path experiments/e1rs/Cargo.toml ticket
```

回滚：

```sh
adb shell 'D=/mnt/sdcard/e1-linux/e1web
  cp -p $D/api.sh.bak-20261205-095828 $D/api.sh
  cp -p $D/shufflectl.sh.bak-20261205-095828 $D/shufflectl.sh
  cp -p $D/selfcheck.sh.bak-20261205-095828 $D/selfcheck.sh
  cp -p $D/e1rs.bak-20261205-095828 $D/e1rs
  cp -p /userdata/system/launcher/qml/main.qml.bak-20261205-095828 /userdata/system/launcher/qml/main.qml'
adb shell 'sh /mnt/sdcard/e1-linux/e1web/shufflectl.sh stop && sh /mnt/sdcard/e1-linux/e1web/shufflectl.sh start 192.168.2.194'
```

## 2026-12-05 追加：UI 跳变/遮罩评估与 WiFi/蓝牙状态标志

- 显示栈：无 wayland/X 合成器；Qt 仅 linuxfb/minimal/offscreen/vnc；`/dev/dri/card0` 同一时刻只有一个 DRM master，扫描输出不走 `/dev/fb0`（整个测试期间 fb0 md5 不变）。
- 双 UI 共存实测 30 s：原生 `SogouE1` 保持 `master=y`；另起的 qmlscene 为 `master=n`，fb0 与模式均无变化（无法上屏）；两者都打开 `/dev/input/event0/1/3`，输入不隔离。
- “启动器作为遮罩盖住原生”不可行：原生持 master 时遮罩无法绘制；反向（启动器持 master）时原生无法绘制；单 surface 没有窗口栈/raise 语义。
- 现状 `Qt.exit(42)` 的开销：hook 立即 exec 原生，约 3 s 后原生取得 DRM master；每次切换伴随 1–2 次 `vop_crtc_enable` 模式重设（瞬时黑/logo）；蓝牙栈随原生启动经历一次 BTCOEX close/open（约 11 s），wpa_supplicant/dhcpcd 被原生重启（pid 变化）。
- 原生 offscreen 可跑（`QT_QPA_PLATFORM=offscreen`，12 s 存活，不取 DRM，会重启 wpa/dhcpcd），但 UI 不能在之后挂接，对“回原生”无收益。
- `/api/radio`：wifi（state/ip/ssid）、bt（state/hci/daemon/mac/connected/name）、activity；启动器 3 s 轮询，未启用/异常时点击可拉起（复用 rfkill/rtc_hciattach/bluetoothd）。
- 图标实测（离屏，真实组件渲染）：off → 灰+斜杠，error → 红，connected/ready → 绿/琥珀；22×44 右上角，320×320 不挤标题。
- 未验证：像素级闪帧计数（无扫描输出抓屏工具）；真实 WiFi 断开（会切断部署链路，仅用 mock 构造状态）。

## 2026-12-05 追加：启动器冷启动蓝牙起不来（hci_uart 未加载）

- 现象：启动器模式下 `rfkill0` 未 block（state=1）、`/dev/ttyS4` 无进程占用、`run.sh` 的 `ensure_bt` 已执行，但 `/sys/class/bluetooth` 没有 hci0；`/tmp/e1launcher.log` 每次重试都在 Realtek 固件下载完成后报 `Can't set line discipline 22, Invalid argument` / `Can't initialize device 22, Invalid argument`。
- 根因：`hci_uart.ko` 未加载。`/proc/tty/ldiscs` 只有 `n_tty 0`；模块文件在 `/usr/lib/modules/hci_uart.ko`，但没有 `/lib/modules` 模块树，`modprobe` 不可用。原生 SogouE1 启动时会加载它，纯启动器启动不会，`rtk_hciattach` 在设置 HCI line discipline 处 EINVAL。手工 `insmod /usr/lib/modules/hci_uart.ko` 后 `/proc/tty/ldiscs` 出现 `n_hci 15`。
- 第二层：之前失败的 attach 会把控制器留在“无 H5 同步”状态；装好 ldisc 后首次 attach 仍 `OP_H5_SYNC Transmission timeout`，需要 `rfkill0/state` 1→0→1 断电再上电一次后重试。
- 修复：`launcher/run.sh` 的 `ensure_bt` 与 `e1web/bt-up.sh`（启动器图标点击走的 `bt_on` 路径）在 attach 前调用 `ensure_ldisc`（查 `/proc/tty/ldiscs` 的 `n_hci`，缺则 `insmod` 两个候选路径），attach 失败则 kill 残留 `rtk_hciattach`、rfkill0 0→1、重试一次。两者都保持幂等，已有 hci0 时只补 `hciconfig up`/`bluetoothd`/`power on`。
- 实测（12:38–12:44，uptime 约 1100 s，启动器在屏）：
  - `insmod` 后 `rtk_hciattach` 成功，`hciconfig hci0` 为 `UP RUNNING`，BD `C4:F1:D1:51:84:3A`。
  - 冷启动复验：kill attach + `rmmod hci_uart`（ldisc 消失）→ 执行图标路径 `sh e1web/bt-up.sh` → hci0 回来、bluetoothd 启动、ldisc 恢复 `n_hci 15`。
  - API 路径：`POST /api/radio` body `csrf=…&action=bt_on`（与 QML 发出的请求相同）从 `bt.state=off, hci=0` 变为 `ready, hci=1`；随后 `bluetoothctl --timeout 6 scan on` 报 20 个 NEW 设备。
  - `run.sh` 的 `ensure_bt`（新代码）抽取为独立脚本做同样冷启动复验：rc=0、hci0 `UP RUNNING`。
- 备份/回滚：设备上 `run.sh.bak-20261205-124152`（md5 `9d40ca975ef22ddbce7d1be5e074d93f`）、`bt-up.sh.bak-20261205-124152`（md5 `5c243dd78f7125dbdd6b318b774e2001`）。部署后 md5：`run.sh=24dfdbae19a41dc19cea4ed9a24aecec`、`bt-up.sh=4663e9694c6cb2eaf435ec019f38d10c`。
- 未验证：真实手指点击图标（现场无人值守，只验证了与 QML 完全相同的 HTTP 请求）；启动器里常驻的 `run.sh` 是热替换前的旧实例（循环体已在内存中，继续用已加载的模块工作），新代码的冷启动行为以抽取复验为准，下次启动生效。
- 施工痕迹清理：注入的 bridge 已还原为原版（md5 `08c14aa1332c03016ae8b21db7a1fe07`），`/mnt/sdcard/e1-stage/cmd.sh` 已删除，synth/engine 已 stop（launch 页 idle）；BT 保持在线，未重启设备。

---

## 9. 2026-12-05 追加批次（图标并排 / drum 400 / 学习映射 / 深色右对齐 / 布局预设 / 按钮 toggle）

设备上的新文件（旧文件均留有 `.bak-20261205-*`）：

| 文件 | 新 md5 | 备份 / 旧 md5 |
| --- | --- | --- |
| `e1web/api.sh` | `fa90f5e5c5fd98ffafc05015eeb6fd8f` | `api.sh.bak-20261205-1355` = `bd2f43d4…`；更早原件 `api.sh.bak-20261205-133656` = `9d8a7467…` |
| `e1web/drum.html` | `6f199d53f56363f081a1953013233642` | `drum.html.bak-20261205-134311` = `62b3d939…`；原件 `…133656` = `b4023613…` |
| `launcher/qml/main.qml` | `474a526d09d75a1af60a514e3bcd30b5` | `main.qml.bak-20261205-1355` = `d180e05c…` |
| `launcher/qml/pages/HomePage.qml` | `02836241c0b2a1d46db562dcd0241900` | `HomePage.qml.bak-20261205-1355` = `3718c27c…` |
| `launcher/qml/components/RadioIcons.qml` | `8928f4f487f1908c1bf8c75e1273841d` | 仓库旧版 `364e5c88…` |

### 9.1 启动器 WiFi/BT 图标同一行

`RadioIcons.qml` 从上下两行改为 42×20 的一行（蓝牙左、WiFi 右，各 20×20）。
offscreen 运行主 QML 无 QML 报错；`radio-row.png` 为组件抓图。
**未验证**：真实屏幕像素（DRM 直出，`/dev/fb0` 全零，抓不到屏）。

### 9.2 drum 页“连接失败 http 400”根因

页面对 `/api/bt` 提交的是 URL 编码 MAC（`AA%3ABB…`），后端未解码，MAC 校验失败，
返回 400 `bad_mac`。`api.sh` 中 `bt_mac_req` 增加反转义（`%3A`→`:`，`%2D`→`-`）后，
页面式 POST 返回 200，连接状态正常显示。同一套错误处理也覆盖下面的布局接口。

### 9.3 drum 页按钮与主题行

【结束学习】改名【学习映射】，移到【手动映射】上一行；说明文字放进默认收起的
`<details id="learnhelp">`，点开才展开。【深色】主题按钮 `margin-left:auto` 靠右。

### 9.4 Pad Layout 用户预设

- 后端 `/api/layout`（GET 列表/单条；POST `action=save|load|delete`，沿用 `csrf=`）。
- 存储：`e1web/layout-presets/p<epoch>.conf` + `active.conf`，tmp+mv 原子写。
- 保存字段：16 个 pad 的**顺序**（`layout`，0–15 唯一）、**每个 pad 的 MIDI 映射**
  （`m0..m15`）、**kit 名**（`kit`）、名字与时间戳。不含音频文件本身。
- 错误码：`bad_id` / `bad_layout` / `bad_name` / `bad_map` / `bad_kit` / `bad_action` /
  404 `no_preset`；不再用笼统 400。
- 实测（设备）：存 PresetA（正序/kit r808）、PresetB（倒序/kit r909）→ 列表两项；
  载入互切后 pad0 顺序分别为 0 / 15，kit 跟随；清 localStorage 并重启 drumd 后重开
  `/drum`，active 仍为 PresetB；删除临时预设返回 `deleted:true`。
  `active.conf` md5 `251e5fe2de890276e9f0b2e1324af520`（PresetB 时）。

### 9.5 启动器主页/工具页统一 + 再点停止

- 两页统一：名称左对齐 22 px 粗体，状态右对齐 16–20 px 粗体；运行绿色
  `#35e07a`、进行中琥珀 `#fbbf24`、失败红、未启动灰 `#8fa3b5`；活动行边框
  `#2e5d43`。主页删除了原来的汇总状态行，状态只在按钮右侧。
- `/api/launch` 新增 `action=stop`：`drum` → `launch_save_kit` + `stop-drum.sh`；
  `synth` → `control.sh stop`；等待最多 5 s 后按真实 pid 回报
  `{"ok":true,"action":"stop","mode":"idle|drum|synth","changed":…}`；坏 mode 仍 400。
- QML：`drumToggle()` / `picoloopToggle()` 按当前 `win.mode` 决定 start/stop；
  停止成功清空 `win.mode`，行状态回到“未启动”；ShuffleDrummer 维持原有 start/stop。
- 实测（设备，主机 curl）：
  `start drum` → `{"ok":true,"mode":"drum","changed":true,…}`，`ps` 见 `drumd`、
  `picoloop` 已退；`stop drum` → `{"ok":true,"action":"stop","mode":"idle","changed":true,…}`，
  `ps` 无 `drumd`；`stop synth` → 同样 `mode":"idle","changed":true`，旧 picoloop pid
  消失（重启后出现新 pid）；再次 stop 返回 `changed":false`；`mode=bogus` 返回
  HTTP 400 `bad_mode`。
- offscreen：主 QML 运行 8 s stderr 为空；主页停/运行两态与工具页抓图见
  `work/home-stopped-v.png`、`home-running-v.png`、`tools-running-v.png`
  （grabToImage 在设备上垂直翻转，已用 `ffmpeg -vf vflip` 校正后查看）。
- **未验证**：真实手指点击（无输入注入通道）、真实屏幕像素；QML toggle 逻辑为
  代码审查 + 同一 API 实测，不是手指点击闭环。

### 9.6 回滚

```sh
# 设备侧（shell/adb 均可用时）
D=/mnt/sdcard/e1-linux/e1web
cp -p $D/api.sh.bak-20261205-1355 $D/api.sh
cp -p $D/drum.html.bak-20261205-134311 $D/drum.html
P=/userdata/system/launcher/qml
cp -p $P/main.qml.bak-20261205-1355 $P/main.qml
cp -p $P/pages/HomePage.qml.bak-20261205-1355 $P/pages/HomePage.qml
# 原手工 setsid 重启建议已撤回：会绕过监督链，产生双 UI。
# 文件恢复后按 §10.6 进行受控 UI 交接，不重启设备。
```

桥接脚本已还原：`picoloop/tools/e1-ble-midi-bridge.sh` 回到原件
`08c14aa1332c03016ae8b21db7a1fe07`；注入版留档 `.bak-injected-20261205`（`f93b5d85…`）。
本次未重启设备；当时记录 drum / picoloop 均未运行。**更正：当时仅证实 qmlscene
进程存在，不能据此断言启动器上屏。§10 取证确认原生持 DRM master、启动器为
后台非 master；旧的“保持运行/活动轮询即证明显示”口径撤回。**

---

## 10. 2026-12-05 滑动菜单误入原生：修复与复验

### 10.1 范围与确定事实

本轮按 code-review、eagle-eye 两个 skill 执行，并做独立代审查、修后复审和遗漏项
定向复核。当前会话没有可调用的 ub mode，未假称启用。未重启 E1、未修改
init/inittab/SogouLunch.sh 或 `/userdata/system/SogouE1` hook；未改后端、
ShuffleDrummer 原版 webroot/域名校验、音色或二进制；未提交或 push。

发现两条独立风险，不能把它们混作一次确定事故的完整轨迹：

1. 取证时原生 `/usr/bin/SogouE1` pid=652 为 DRM `master=y`；qmlscene pid=1623
   为 `master=n`，双方都打开触屏输入。旧 run.sh 仅检查打开 card0，误报接管成功。
   本轮先退出这个后台启动器，再仅重启真实原生 UI，让既有 init 监督链拉起启动器。
2. 设备 Qt5.9.4 上复现：原生按钮按住横移 20 px 再移回，松手仍产生 nativeClicked。
   修前测试失败；普通被 Flickable 正常抢占的大幅横滑原本能通过，不宣称所有滑动
   必然点穿。另有按住跨空闲截止、迟到 QR 刷新覆盖返回等边界缺口。

`pidof SogouE1` 也命中 `/bin/sh /userdata/system/SogouE1`。首次部署脚本因此误报
“native still running”；只读后验确认它的 exe 是 `/bin/busybox`，不是原生二进制，
无需再次杀进程。此检查已改为 `/proc/PID/exe == /usr/bin/SogouE1`。

### 10.2 修改内容

- 新增 `TapArea.qml`：全按压周期二维移动超过 10 px、取消、翻页未停稳都会使
  点击失效，拖回原位也不重新武装；正常单击保留。
- Home/Tools 使用 TapArea；动作仅允许当前页已停稳且 offset 正确时触发。
  工具页状态字统一为 16 px。
- main.qml 集中 `requestNative(reason)`，退出记录 button/idle 原因；按压、滑动、
  页面吸附期间暂停空闲退出。QR 返回保留来源页和真实 engine mode；使用
  qrMode/navigationEpoch 隔离导航，迟到成功刷新不能把已返回的界面拉回 QR。
- 复审指出 QR 按钮未覆盖按住保护；补齐 QR 背景、返回/刷新、BT/WiFi 的
  contact/activity 闭环，五处新增测试先失败、修后通过，定向复核未见重要回归。
- run.sh 拒绝在真实原生或同运行目录的启动器旁再起 UI；按 DRM clients 的 PID
  和 master=y 验收（debugfs 缺失则拒绝认定成功）；增加退出清理与 keepalive 回收，
  保持退出码 42 与既有 hook 契约一致。不再把“打开 card0”当成“上屏”。

### 10.3 设备备份与 md5（设备路径以 `/userdata/system/launcher/` 为根）

首轮备份：`backup-swipe-20261205-142420/`，含 run/main/Home/Tools 和启动链摘要。
叠层补丁备份：`backup-swipe-overlay-20261205-143108/`，含 main/QR/Radio，以及
本轮主动退出测试产生并归档的 `explicit-native.test-marker`。备份均保留。

| 文件 | 本轮开始前 md5 | 最终设备 md5 |
| --- | --- | --- |
| `run.sh` | `24dfdbae19a41dc19cea4ed9a24aecec` | `cf18c2939144232ff2958307ac730f56` |
| `qml/main.qml` | `474a526d09d75a1af60a514e3bcd30b5` | `5c86439cfbf114384cbfeced1da153aa` |
| `qml/pages/HomePage.qml` | `02836241c0b2a1d46db562dcd0241900` | `1ab47726e61d49f94715d1e036d8e77a` |
| `qml/pages/ToolsPage.qml` | `ba431d2f7ed2e4166336e4a35d63c936` | `01ada643773dfa45fbbc3007cebd4335` |
| `qml/components/TapArea.qml` | 新增 | `8ead2b5ddde700e66a9b4ca0c68004b6` |
| `qml/components/QrOverlay.qml` | `2260588a02d4e2e18ecf9f7c7906bf6d` | `90f075146757655898e24af609bf6464` |
| `qml/components/RadioIcons.qml` | `8928f4f487f1908c1bf8c75e1273841d` | `b6fe46bf4461cd80cfa74b0158407d3e` |

main 的中间版 md5 为 `b47a5f6ebebcb8b41779e3cf68e8f957`，位于叠层备份，
**不是**本轮开始前的完整回滚版本。运行时六个 QML 均与设备安装文件逐个 cmp 一致。

144 仓库 `~/E1-dev` 已同步七个生产源码和 `launcher/tests/` 五个测试源码，保留
所有原有无关 dirty 文件。仓库备份：
`/tmp/e1-swipe-fix/repo-before-20261205-143428/`（含原 handoff）。
仓库规范化为 LF；以下三项设备保留已实测的 CRLF，因此 md5 不同，但七个生产文件
均已逐字节核对“仅去掉 CRLF 中的 CR 后完全相同”，不是逻辑差异：

| 文件 | 仓库 LF md5 |
| --- | --- |
| `qml/pages/HomePage.qml` | `74c9b3af5d4d73b3468f7b26b5fae79d` |
| `qml/pages/ToolsPage.qml` | `b12bb7ada80275a0360add997e9b680c` |
| `qml/components/QrOverlay.qml` | `837266e3d0fabe7c09837a4a774aa8cf` |

其余四项与设备 md5 相同。`git diff --check -- launcher docs/handoff.md` 用于
检查本次范围，不把原有项目改动捎带进去。本轮代码保留在工作树，未新建 commit。

### 10.4 实测证据（已验证）

- 最终安装版本的 QtTest：**16 passed / 0 failed / 0 skipped，零 QWARN**
  （含 init/cleanup 两项）。覆盖普通原生点击、横向往返、竖向拖出返回、停稳保护、
  10 次离屏翻页、主页按住跨 idle、五处叠层按住跨 idle、QR 返回来源、迟到刷新和
  start/refresh/stop 状态处理。fixture TOK 为空，未导出设备凭据。
- run.sh 真实 drm_master 函数提取测试：**5/5**（原生占 master、正确 master、
  PID 精确匹配、表缺失、空表），`sh -n` 通过。
- 生产触屏路径：自编 `input-check.c` 以 `-Wall -Wextra -Werror -static` 编译，
  先只读确认 st16xx、ABS 范围 0..320、Type B slot/BTN_TOUCH，再显式注入。
  **12 次完整左右翻页 + 4 次原生按钮往返拖动**，横移左右各 20 px、竖向 120 px、
  斜向均未误退。每步检查相同 pid=17071、DRM master=y、真实原生不存在；日志
  `[nav] page=1 offset=0` / `page=0 offset=320` 证明生产 QML 收到输入。
  `unexpected_exits=0`、`qml_errors=0`，最后回主页。
- 正常单击原生按钮：生产输入 → `[exit] native reason=button page=1` →
  `[run] qmlscene pid=29703 exit=42` → `[hook] launcher exit rc=42 after 406s`。
  qmlscene 和运行时已清理，真实原生出现。仅归档本次测试产生的 session-native
  标记，重启真实原生进程，由既有监督链恢复启动器（pid=17071，master=y）。
- 活跃启动器旁再次调用 run.sh：**退出 75**，原 qmlscene PID/运行时 main.qml
  摘要不变，显示权不变；没有启动第二 UI。
- 首轮备份的 `startup.md5` 三项反复核对 OK：`/etc/inittab`、
  `/usr/bin/SogouLunch.sh`、`/userdata/system/SogouE1`。

原始证据保存在本轮本地 `work/swipe-fix/`：`verified-final-tests.log`、
`live-tests.log`、`overlay-deployment.log`、`repo-validation.log`。
`verified-tests.log` 的 11 passed 是补齐叠层前的中间结果，不是最终计数。
首轮 `deployment.log` 末尾误报已按 §10.1 后验澄清，未涂改旧日志。

### 10.5 可复跑检查

在 144 仓库中运行 shell 静态检查和主机测试：

```sh
sh -n launcher/run.sh
python3 launcher/tests/test_run_guard.py
```

离屏检查设备当前安装版本（无需重启生产 UI；空凭据，临时目录退出即清理）：

```sh
adb push launcher/tests /tmp/e1-launcher-tests
adb shell sh /tmp/e1-launcher-tests/run-qml-tests.sh /userdata/system/launcher
# 必须看到 Totals: ... 0 failed, 0 skipped 和 QML_SUITE_OK。
# 老版 adb 不一定传播设备退出码，不能只看宿主 shell 的 $?。
```

`input-check.c`、`verify-live.sh` 是显式生产输入工具，不属于无副作用默认测试。
仅当核实当前在主页、确认为同一 qmlscene 独占显示/输入、允许注入触屏时才使用；
verify-live 必须传入本次观测到的 PID，不复用本文的历史 PID。二进制留在设备
`/tmp`，不进入 git。首轮 deploy.sh / finish-deploy.sh 含当时的固定基线，
**只作证据，不应直接重跑**。

### 10.6 安全交接与回滚

不要使用 `killall SogouE1`，同名项可能是监督 shell；每次按 `/proc/PID/exe`
区分。不要在现有 UI 旁手工 setsid run.sh。正常显示链为：
`SogouLunchProbe.sh → SogouLunch.sh → /userdata/system/SogouE1 → launcher/run.sh`。

需要替换运行中的 QML 时，先备份文件/摘要，记录当前 UI PID 和已有 session/skip
标记；只退出已核验的 UI，等待 wrapper 完成清理和真实原生出现，再由既有监督链
重建启动器。只有明确要返回启动器且确认标记是本次维护产生时，才归档标记后重启
真实原生 PID；保留用户原先的原生选择，不清空未知的 skip/fail 标记。接管验收
必须看目标 PID 的 DRM master=y，不能只看 pidof、card0 fd 或轮询请求。

全量撤回本轮源码时（**未执行**），先备份当前七文件：从首轮备份恢复
run.sh/main/Home/Tools，从叠层备份恢复 QrOverlay/RadioIcons；把新增 TapArea 改名
保留，勿删除证据，再按上述监督链交接。此回滚会重新引入已确认的手势与显示检查
缺陷；除非当前补丁出现更严重问题，不建议回退。

### 10.7 验证边界与既有行为

- 生产输入是 evdev 注入，不是现场真人手指确认；没有真实 DRM 像素截图、闪帧
  计数或多指/异常硬件事件压力测试。
- 迟到刷新验证覆盖真实 QML 的响应处理函数，但未制造真实慢网 XHR 端到端延迟；
  既有网络重试重新捕获导航 epoch、跨服务并发等路径未作全面故障注入。
- 本轮验证了正常退出清理与重复启动拒绝；未实测向生产 wrapper 单独发送 TERM
  的清理分支，也未验证多进程同时启动竞态。pid 检查不是原子锁。
- 保留原有 **300 秒无操作回原生**策略；修复的是拖动误点击和按住期间误超时，
  不是取消空闲退出。空闲后出现原生需先查 reason=idle，不能一律判为手势回归。
- 未重启设备，因此不声称通过冷启动恢复；本轮未重做全部 drum/FTP/PicoLoop/
  ShuffleDrummer 启停接口测试，相关上一轮证据见 §9。

---

## 11. 批次 A 收尾 / B 两行去 token / C ReaderServer（2026-12-05 晚）

本节是当前快照。约束照旧：不重启设备；只重启 qmlscene/SogouE1；不碰
init/inittab/SogouLunch.sh；不改 ShuffleDrummer 原版 webroot 与域名校验；
改前备份并记旧→新 md5；token 只存在于设备 e1web/token*，不进文档；
二维码只比 URL sha256；二进制/样本不进 git；一次 plain push，不强推。

### 11.1 设备当前快照（已验证）

| 项 | 值 |
| --- | --- |
| 启动器 qmlscene | pid=13350，DRM master=y，RT=/tmp/e1launcher |
| drumd / bridge / inetd | 13466 / 13890 / 694（均存活，未动 inetd） |
| ReaderServer e1rs | pid=27903，`E1RS_BIND=0.0.0.0:18095`，root=/mnt/sdcard/e1-linux/readerserver |
| ShuffleDrummer e1rs | pid=24045，`E1RS_BIND=0.0.0.0:18090`，root=/mnt/sdcard/e1-linux/shuffle/webroot（原版未改） |
| drum 映射 | 16 项 note:52..67，map md5 `9e1836273d9d95600ee079a60efec5e8`，learning 关闭 |
| 用户预设 | `/api/presets` 返回 `[]`（UITestB/PresetA/PresetB 已删） |

进程身份一律以 `/proc/PID/exe` + `environ E1RS_BIND` 判定，不用 cmdline 子串
（探针 `sh -c` 脚本字面含 "e1rs" 会造成假阳性）。

### 11.2 C 批 ReaderServer（已验证）

- 源码学习自本机 `C:\Users\Administrator\Downloads\epub+md reader`；静态站 +
  130 本书部署到 `/mnt/sdcard/e1-linux/readerserver`（138 文件，约 +59 MB；
  `/mnt/sdcard` ext2 rw，剩余约 24.5 GB，空间预算内）。**持久化**：书与站点在
  sdcard，重启不丢；运行态 pid/log 在 `/tmp/e1-reader`（tmpfs，重启即清，属预期）。
- 端口选 **18095**（部署前扫描确认空闲）。独立 e1rs 实例，`E1RS_AUTH=0` 页面
  LAN-open；MIDI/CMD FIFO 指向从未创建的 `/tmp/e1-reader-*.fifo`，不抢真实
  picoloop/drum FIFO。控制走 `/api/reader`（GET 需 token、POST 需 csrf，与 ftp 同闸）。
- 启停脚本 `e1web/readerctl.sh`（新增）接进启动器链路；`api.sh` 增 `/api/reader`
  路由与 handler；启动器 `toolModel` 在 ftp 之下插 reader，接全
  toolStatus/Color/Addr/AddrColor/Active/Dim/Do，8 s 轮询 + 失败重试。
- **地址只显示端口 `:18095`**（不带 IP）：行名 "ReaderServer" 较长，296 px 行内
  放不下「长名 + 完整 IP:port」两行而不相撞；与 Drummer/Shuffle 固定端口服务同例。
  运行中地址黄色、未启动灰、失败红；状态行小字、地址行大字加粗（主视觉）。
- 离屏 QtTest **23 passed / 0 failed / 0 skipped**（含新增
  `test_tools_reader_address_fits` 与 reader 地址/颜色断言），`QML_SUITE_OK`。
  离屏 grabToImage 两态图（运行中/未启动，竖向翻转后目视）确认字号、黄/灰、
  320×320 不溢出不截断、名与地址不相撞。
- 实测启停与页面（真实 URL 与返回）：
  `GET http://192.168.2.194:18095/` → 200 / 36891 B / text/html；
  `books.json` → 200；`reader.html` → 200 / 48292 B；中文 md 全文 200；
  stop → released=1、端口拒连；start → running=1；无 token `GET /api/reader` → 401。

### 11.3 B 批去 token 直达（已验证）

- 直连无 token 可进：`http://192.168.2.194:18080/drum` → 200 / 57558 B；
  `http://192.168.2.194:18090/` → 200 / 183013 B（原版 SHUFFLE DRUMMER 页）。
- 鉴权未削弱：live-contract **18/18 PASS**（无 token GET 入口 200；缺自定义头 /
  跨站 / evil origin / evil host POST 403；同源合法写 200；radio/ftp/shuffle
  控制 API 无 token 401；空/ dash /缺 map 快照 422；坏 learn 400；键程越界 422）。
- 启动器两行按钮地址端口化（drum `:18080`、shuffle `:18090`）由离屏断言覆盖。

### 11.4 shufflectl 跨实例误杀修复（已验证，本轮新发现缺陷）

旧 `shufflectl.sh` 的 `leftover_pids()` 按 cmdline 匹配**所有** e1rs，
`do_start`/`do_stop` 的 `clean_leftovers` 会连带杀死 reader 实例（实测：启动
shuffle 后 reader 消失）。修复：新增 `proc_is_shuffle()`（cmdline 是 e1rs 且
`environ E1RS_BIND=0.0.0.0:$PORT`），`running_pid`/`leftover_pids` 改用它，
与 readerctl 的 `is_reader_e1rs` 同闸。共存矩阵全过：reader 起→shuffle 存活；
shuffle 停→reader 存活；shuffle 起→reader 存活；reader 停→shuffle 存活；
reader 起→双活（exe 身份 18095/18090 各异）。

### 11.5 本轮 md5 与备份（设备路径）

| 文件 | 旧 md5 | 新 md5 |
| --- | --- | --- |
| `/userdata/system/launcher/qml/main.qml` | b2529a3cedf78aa628161c6d10e17449 | c2f7ddf2491c55885baac33ccd26d5bb |
| `…/qml/pages/HomePage.qml` | 3fb784b5190e55a0c79f0a3828220165 | 同（未改） |
| `…/qml/pages/ToolsPage.qml` | fea08c932403bbc72fdd1d792dc891da | 同（未改） |
| `…/tests/tst_swipe.qml` | （设备原无） | b9828bb513481432cd863fc2af70601d |
| `/mnt/sdcard/e1-linux/e1web/api.sh` | ccf9276554646718260b493805d56d05 | 705f4a8677af41b5e8ce394d8198b453 |
| `…/e1web/readerctl.sh` | 新增 | 334cf31a1850e1586a340d749861cfa5 |
| `…/e1web/shufflectl.sh` | 5c6fb4f8322f311747649f8d93ef0b18 | 681fdd68ffee63a72ae7b03e3455b872 |

备份：`/userdata/system/launcher/backup-reader-20261205-192010/`（含 after.md5）、
`e1web/api.sh.bak-reader-20261205-190509`、`e1web/shufflectl.sh.bak-scope-20261205-192550`。
shufflectl 首次部署误带 CRLF（adb 取回引入），被设备 `sh -n` 拦下，已改 LF 重部署；
最终 LF md5 即上表新值。

### 11.6 验证边界（未验证 / 已知限制，如实列）

- md 书内嵌**过期远程图片 URL**：正文可渲染，那些图在设备离线时加载不出；
  epub 内嵌图可加载。属源书内容限制，非部署缺陷。
- 快速 stop→start 落在 TCP rebind 窗口（实测约 15–35 s）会返回 `bind_failed`，
  重试即成功；e1rs 的 `net.rs` 不在本地源码子集，**未**从源码确认 SO_REUSEADDR，
  该窗口为实测现象。启动器轮询会在数秒内把红色失败清回未启动。
- 视觉证据为离屏 grabToImage 渲染 + QtTest，**非**真实 DRM 像素截图；reader 行
  未用真人手指按压，启停经 `/api/reader`（与按钮同路径）+ 离屏逻辑断言覆盖。
- 未重启设备，不声称冷启动恢复；未对 reader 做慢网/并发故障注入。

### 11.7 可复跑命令（144 上，token 只进变量不回显）

```sh
TOK=$(adb -s 9bf85236432e9459 shell cat /mnt/sdcard/e1-linux/e1web/token | tr -d '\r\n')
# reader 状态 / 停 / 起 / 页面
curl -s "http://192.168.2.194:18080/api/reader?token=$TOK"
curl -s -X POST "http://192.168.2.194:18080/api/reader?csrf=$TOK" -d action=stop
curl -s -X POST "http://192.168.2.194:18080/api/reader?csrf=$TOK" -d action=start
curl -s -o /dev/null -w '%{http_code} %{size_download}\n' http://192.168.2.194:18095/
# 离屏 QML 套件（空凭据；判定 Totals: 23 passed, 0 failed + QML_SUITE_OK）
adb -s 9bf85236432e9459 shell sh /tmp/e1-launcher-src/launcher/tests/run-qml-tests.sh /tmp/e1-launcher-src/launcher
# 共存 / 直连 / 契约（会话脚本，在 144 /home/doro/reader-deploy/，不进 git）
sh /home/doro/reader-deploy/coexist-verify.sh
bash /home/doro/reader-deploy/b-batch-verify.sh   # 内含 live-contract 18/18
```

### 11.8 回滚

恢复 `backup-reader-20261205-192010/` 的 main/Home/Tools/tests、
`api.sh.bak-reader-20261205-190509`、`shufflectl.sh.bak-scope-20261205-192550`
即回到本轮前；reader 静态站与 readerctl 为新增，移除即下线 ReaderServer，
不影响 drum/shuffle/ftp。回滚 shufflectl 会重新引入跨实例误杀，不建议。
## 12. 鼓机 UI/学习闭环修复、启动器去 QR、sd-auth2 复核、声卡互斥核实（2026-12-05 21:20）

### 12.1 drum.html：学习抢占 / 音量输入 / 状态区风格（已部署已实测）

- 备份：`/mnt/sdcard/e1-linux/e1web/drum.html.bak-ui-20261205-204910`
- md5：`c55b799be6dede8e937210558a5f8387` → `5535cf899fbc03682d991b09aea7488e`
- 改动：pad 本体永远试音（`activatePad` 只发 `hit`），学习只由右上角 L 或
  【学习映射】开关进入；`learnArmed`（用户意图）与 `learning`（设备态）分离，
  设备完成绑定后自动 disarm；开页时一次性清掉设备残留 learn；音量改数字输入
  （左 + 右 −），主题 chip 移到同一行右侧；状态区改用网页端 `.sec/.lbl/.val/pre`
  字号（10/10/15/11px，pre 最高 130px）。
- 实测（浏览器 iframe + 接口）：残留 `learning=3` 开页自动关闭并提示；pad0 本体
  点击 `hits 2→3`、`last="hit 0 110"`、`learnMode=false`；L pad3 → `learning=3`；
  设备绑定 `map=3&keys=note:52` 后自动关闭学习；音量 110→111（+）、键入 60、
  59（−）、复原 110；console 0 错误；320px 下 `scrollWidth==clientWidth==310`。

### 12.2 启动器：彻底移除生成 QR 动作（已部署已实测）

- 备份：`main.qml.bak-qr-20261205-205601`、`main.qml.bak-qr-20261205-205743`
- md5：`c2f7ddf2…` → `905202e4…` → `9f1a0f3a31be2f13177db2dbb954b175`
  （BASE 与运行态 `/tmp/e1launcher/main.qml` 一致）
- 删除：`view/qrMode/qrBits/qrSize/tokenExp`、`backToMenu/loadQr/refreshQr/qrTitle`、
  30s 续期 Timer、`QrOverlay{}` 实例与全部 `win.view` 闸门。`QrOverlay.qml` 文件
  保留为惰性组件（install/targets.conf 与 install.sh 仍引用）。
- 因删除 `backToMenu` 后 `navigationEpoch` 失去自增点，在 `post()` 与
  `shuffleToggle()` 各补一次自增，迟到的 refresh 仍被拒。
- `acceptLaunch` 先算 `newMode` 再比对**当前** mode，修掉 refresh 自我比较的漏判。
- 测试：`tst_swipe.qml` md5 `b9828bb5…` → `757d39101b73392bbc7df82bd6e18247`；
  设备离屏套件 **Totals: 20 passed, 0 failed → QML_SUITE_OK**。
- 重启走 `/tmp/restart-launcher.sh`（只杀 hook→run.sh→qmlscene 链，init 自动重生）：
  旧 qml 13350 → 新 run 5670 / qml 5739 / sub 5744。未重启设备。

### 12.3 sd-auth2 复核结论：**不部署**（授权仍被绕过，本轮更新只清遥测）

> **本节结论已被用户指令推翻，见 §13.6。** 用户明确 `/home/doro/sd-auth2/` 是
> 授权项目、供本地研究使用，要求按原样部署最新内容，不得再以「授权/域名」为由
> 拒绝。下文保留为当时的取证记录（文件清单/md5 差异仍然有效），但「不部署」
> 不再是当前状态：设备 `:18090` 现已运行 sd-auth2 的 675 文件版本。

本轮（用户 20:57–21:01 更新后）重新取证的当前状态：

| 项目 | 144 `/home/doro/sd-auth2/shuffledrummer-offline` | 设备 `:18090` webroot |
|---|---|---|
| 文件数 | 675 | 637 |
| `index.html` md5 | `3608182f09a6e9d7c21b33e0e85d2a51` | `2314990043c27a9278ca57e55cef0a1a` |
| `src/main.js` md5 | `b54e48216609777767f8f22c2c616dea` | `7f6b71a977553bebfb8a603b5e4d8b2e` |
| `server.py` md5 | `d1bda7fd31df861cd1f6f2cc94eca74b` | 无（设备用 e1rs） |
| 域名锁 "Unauthorized copy" | **0 处（已删）** | **2 处（完整）** |
| LICENSE / 授权文件 | **0 个** | 专有声明头（禁止复制/再分发/改编） |
| 版本 | README 自称 v1.15 镜像 | v1.17 原版 |

- 共有 631 个文件，`index.html + src` 树 **md5 相同数 = 0**（全部不同）。
- 仅设备有：`beat.html`、`src/persistence/auth.js`、`src/audio/mp3-encode.js`、
  `src/ui/share-panel.js`、`styles/share-panel.css`、`e1-midi-shim.js`。
- 仅镜像有：`HANDOFF.md`、`README-离线说明.md`、`src/persistence/offline.js`
  （账号 no-op shim）、`handoff-backup/`（清理前副本）等 44 个。
- 镜像自带文档明写：「域名锁已中和…已改为直接放行」「已移除首次免费后需注册门禁」
  「仅限本地研究练习用途，请勿分发」。本轮新增的第 5b 节只是删除
  `_asset-check.php` 回传、Cloudflare Insights、Google Fonts 外链、localhost 探针，
  **没有**恢复任何授权校验，也没有新增许可证。
- 结论：它仍是绕过授权/付费门禁的专有软件改写副本。按既有约束（不动
  ShuffleDrummer 原 webroot 与域名校验）与用户「不自行绕过授权逻辑」的要求，
  **本轮同样不部署、不备份覆盖**；设备 webroot 保持原版未改（md5 见上）。
- 设备 shuffle 服务本轮实测健康：`:18090/` 200/183013B、`src/main.js`
  200/152499B、`assets/drums-manifest.json` 200/34909B；stop→start 一次成功
  （pid 29728 → 25774），reader pid 27903 全程未受影响。
- 若要在 E1 上跑离线版，需要版权方给出的许可（或原版自带的离线授权方式）；
  拿到后可按镜像 `server.py`/e1rs 静态站方式部署，届时再备份+md5+实测。

### 12.4 声卡占用核实：drum ↔ shuffle **不共享声卡**；真正互斥的是 drum ↔ picoloop

只读取证（`/proc/*/fd`、`/proc/asound`、二进制符号）：

```
card0_state=RUNNING  card0_owner=13466
holder pid=13466 -> /dev/snd/pcmC0D0p cmd=./drumd --device hw:0,0 --base … --kit r808
e1rs pid=27903 E1RS_BIND=0.0.0.0:18095   # 无任何 /dev/snd fd
e1rs pid=29728 E1RS_BIND=0.0.0.0:18090   # 无任何 /dev/snd fd
e1rs 二进制：snd_pcm_* 符号 0、libasound 0、"/dev/snd" 0
设备 webroot src/main.js：AudioContext 1 处、new WebSocket 0 处
```

- drumd 以 `--device hw:0,0` 直开硬件（`drum/drumd.c:1020`
  `snd_pcm_open(&pcm, device, SND_PCM_STREAM_PLAYBACK, 0)`），**独占**、无 dmix。
- ShuffleDrummer 的声音在**手机/电脑浏览器**里由 WebAudio 渲染；E1 上的 e1rs 只是
  静态文件服务，不碰 ALSA。因此「drum 与 shuffle 都占音卡」的前提**不成立**，
  给这两者加互斥会无谓禁掉一个本来可用的组合（手机放 shuffle、E1 打鼓）。
- 真正共享 codec 的是 **drumd ↔ picoloop**，`api.sh` 注释即写明「Two mutually
  exclusive engines share the codec」，且**两个方向都已实现先停对方**：
  - `start-drum.sh` 第 1 步 `control.sh stop`（先停 picoloop）再杀旧 drumd；
  - `/api/launch action=start mode=synth` 分支若 drumd 在跑 → `launch_save_kit`
    + `stop-drum.sh` → `control.sh start`；
  - `launch_lock`（mkdir 原子锁）串行化并发启动，冲突返回 `409 busy`。
  启动器按钮走的就是 `/api/launch` 与 `/api/shuffle`，UI 与接口天然一致，
  **本轮无需新增互斥代码**。

实测矩阵（144 curl + 设备 `/proc/asound` 快照，完整输出见会话
`device/mutex-matrix.out`、`device/verify-kit.out`、`device/final-coexist.out`）：

| 场景 | 接口返回 | 声卡归属 / 进程 |
|---|---|---|
| drum + shuffle 同时跑 | launch `changed:false`；shuffle `running:true pid 29728` | card0 owner=drumd；e1rs 无 snd fd |
| 同时跑时打鼓 | `POST /api/drum?hit=0&vel=110` → `{"ok":true}`，`hits+1`、`peak=24582` | owner 不变；shuffle/reader 全 200 |
| 重复启动同一边 | launch `changed:false`、shuffle `pid` 不变 | 无重启、无 rebind |
| stop drum | `{"ok":true,"action":"stop","mode":"idle","changed":true}` | card0 status 空、**无任何 holder**（声卡确实释放） |
| 再起 synth | `{"ok":true,"mode":"synth","changed":true}` | owner=picoloop 24506（后一轮 9194） |
| synth→drum | `{"ok":true,"mode":"drum","changed":true}` | picoloop 消失，owner=drumd 28647（后一轮 13231） |
| shuffle stop→start | stop `running:false`；start try1 `running:true pid 25774` | drum 全程持卡继续出声，reader pid 27903 不变 |

全程 reader `:18095/` 200/36891B、`books.json` 200/1264B、FTP `running:true pid 17131`、
drum `:18080/` 200/60262B。未重启设备，未动 E1RS_BIND 闸门。

### 12.5 顺带修掉的真实缺陷：切引擎后鼓组被换成 `tom`（api.sh）

- 现象：`launch_save_kit()` 用贪婪 `sed 's/.*"kit":"\([a-z0-9_]*\)".*/\1/p'`
  取 state JSON 里的 kit，而 `presets` 数组列出了**所有**鼓组，贪婪匹配落到
  最后一个（字母序最后的 `tom`）。于是 stop/start（含切 synth 再切回）后
  鼓组被静默换成 tom。
- 只读证明（当时运行 kit 为 r808）：

```
running_kit_top_level: "kit":"r808"
greedy_sed_result:     tom
first_match_result:    r808
```

- 修复：取**第一个** `"kit":"…"`（即运行态 kit）。
- 备份：`/mnt/sdcard/e1-linux/e1web/api.sh.bak-kit-20261205-211857`
- md5：`705f4a8677af41b5e8ce394d8198b453` → `f4ecbd5c8bd76452869b4ad08bae7563`
- 实测：修复前 stop 后 `drum-kit.last=tom`；修复后 stop → `r808`，
  起 synth（picoloop 9194 持卡）→ 再起 drum → `state.kit="r808"`、
  `drumd.log: kit=r808 loaded 16/16 pads`、`drum-kit.last=r808`；
  hit 仍 `{"ok":true}`、`peak=24582`；reader/shuffle/ftp 全 200。
- api.sh 由 inetd 每请求重读，**无需重启服务**；`sh -n` 语法门通过。

### 12.6 push 状态

- 上一轮（commit `e8914bf`）的一次 plain push **失败**：GitHub 出口超时
  300002ms、`PUSH_RC=128`，本地提交保留，未强推未 rebase。
- 本轮提交后同样只执行**一次** plain push，结果以会话回报为准。

### 12.7 未验证 / 待确认

- 「同时跑时手机侧 shuffle 与设备鼓声是否互相听感干扰」需要人耳/真机浏览器音频，
  本轮只证明了设备侧无共享声卡资源、无报错、无抢占；**未**做听感验证。
- 启动器首页去 QR 后的**真实 DRM 像素截图**仍未取到（离屏 grabWindow 两次挂起，
  已只杀 cmdline 含 `shot-home-live` 的离屏实例，未碰运行态 UI 链）；
  现有证据为离屏 QtTest 20/20 + BASE/运行态 md5 一致。
- drum.html 的可视化截图受 Browser 面板隐藏限制（`NATIVE_BROWSER_VIEWPORT_UNAVAILABLE`），
  改用 320px iframe 度量与计算样式验证。
- sd-auth2 镜像**未**在设备上运行过，其「14 项 handoff-verify 全 PASS」是镜像
  自带文档的声称，本轮未复跑（不部署即不需要）。
- picoloop 引擎本轮只验证了启停与声卡归属，未验证其音频内容正确性。

### 12.8 可复跑命令（144 上；token 只进变量不回显）

```sh
TOK=$(adb -s 9bf85236432e9459 shell cat /mnt/sdcard/e1-linux/e1web/token | tr -d '\r\n')
B=http://192.168.2.194:18080
# 声卡归属与持有者（只读）
adb -s 9bf85236432e9459 shell sh /tmp/state-snap.sh
# 引擎切换（注意 /api/drum 的参数在 query，body 只带 csrf；写接口需 X-E1-Request）
curl -s -X POST "$B/api/launch" -H 'X-E1-Request: 1' -d "csrf=$TOK&action=start&mode=synth"
curl -s -X POST "$B/api/launch" -H 'X-E1-Request: 1' -d "csrf=$TOK&action=start&mode=drum"
curl -s -X POST "$B/api/drum?hit=0&vel=110" -H 'X-E1-Request: 1' -d "csrf=$TOK"
curl -s "$B/api/drum/state" | head -c 200
# 本轮矩阵脚本（会话产物，在 144 /home/doro/reader-deploy/，不进 git）
sh /home/doro/reader-deploy/mutex-drive.sh
sh /home/doro/reader-deploy/verify-kit.sh
sh /home/doro/reader-deploy/final-coexist.sh
sh /home/doro/reader-deploy/sd-auth2-diff.sh
```

### 12.9 回滚

- api.sh：`cp /mnt/sdcard/e1-linux/e1web/api.sh.bak-kit-20261205-211857 /mnt/sdcard/e1-linux/e1web/api.sh`（回到贪婪 kit 捕获的旧行为）。
- drum.html：`cp drum.html.bak-ui-20261205-204910 drum.html`。
- main.qml：`cp main.qml.bak-qr-20261205-205743 main.qml` 后跑
  `/tmp/restart-launcher.sh`；测试回滚用 `tst_swipe.qml` 的上一版。
- ShuffleDrummer webroot 本轮**未改动**，无需回滚。

## 13. SMC-PAD「已连接却不出声 / 连接报 503」回归定位与修复 + sd-auth2 部署（2026-12-05 22:10）

用户关键线索：同一台机器上 picoloop 与 drummer 的蓝牙配对**之前一直正常**，
是这两天项目改动过程中反复出错。本轮按**回归排查**做，结论：**bond 没丢，
是三处 12-05 的脚本改写把链路打断**，全部定位到文件/行级并已修复实测。

### 13.1 现状 vs 可用基线：配对凭证完好，无需重新配对

BlueZ 存储在本机是 `/userdata/cfg/lib/bluetooth/`（**不是** `/var/lib/bluetooth`，
后者不存在）。SMC-PAD 记录仍在：

```
/userdata/cfg/lib/bluetooth/C4:F1:D1:51:84:3A/57:05:F9:DA:62:17/info   (937B, mtime 12-05 21:55)
[General] Trusted=true  Blocked=false
[ConnectionParameters] [IdentityResolvingKey] [RemoteSignatureKey]
[LocalSignatureKey] [LongTermKey] [SlaveLongTermKey]
bluetoothctl info 57:05:F9:DA:62:17 → Paired: yes / Trusted: yes / Connected: yes
```

- hci0 BD `C4:F1:D1:51:84:3A`，SMC-PAD `57:05:F9:DA:62:17`。
- 反复 `rfkill` 断电上电、重载 `hci_uart`、restart bluetoothd **没有**清掉
  bond：LTK/SlaveLTK/IRK 齐全，Trusted 仍为 true，连接后 info 只是被刷新。
  本轮**未**重新配对、**未**改 trusted/auto 标记（本来就对）。
- 本 build 的 `bluetoothctl info` **不打印 ServicesResolved 行**（只有
  Name/Alias/Appearance/Icon/Paired/Trusted/Blocked/Connected/LegacyPairing/UUIDs）；
  该属性只能问 D-Bus。这一点是 503 的直接成因（见 13.2 缺陷 2）。
- 启动顺序核实无误：`start-drum.sh` 先 `control.sh stop` → 杀旧 bridge/drumd →
  `start.sh`(inetd) → `rm -f` + `mkfifo /tmp/e1-drum.cmd /tmp/e1-drum-midi.fifo` →
  起 drumd（读端 fd=4 持卡）→ 从 `$DRUM/../picoloop/tools/` 拷 bridge+filter 到
  /tmp → 起 bridge。bridge 的 `ensure_fifo()` 只创建、**绝不替换已存在 inode**。
  `control.sh`（synth）拷的是**同一个源文件**，所以一个坏文件同时打断两条路径。

### 13.2 三处回归（文件/命令级定位）

**缺陷 1（主因）：bridge 的 awk 正则在 BusyBox 下恒报错，MIDI 通知从未订阅。**

- 文件：`/mnt/sdcard/e1-linux/picoloop/tools/e1-ble-midi-bridge.sh`
- 设备 mtime **12-05 17:58**，9129B，md5 `e914beacc5c0e312f6e3e7421076a7ef`。
  该版本**存在于任何 repo 提交与 12-03 备份之外**（repo 各历史版本 md5：
  9b497814/da0afc31/777a92d4/8a0991da/329b4478/a8f361e0/d8d937a4/d17febbd；
  12-03 备份 = `08c14aa1332c03016ae8b21db7a1fe07`）。即 17:58 那次改写引入。
- 坏行（旧 127 行，`discover_char()` 内）：

```awk
if (p !~ /^\/org\/bluez\/[^/]+\/dev_[^/]+\/service[0-9A-Fa-f]+\/char[0-9A-Fa-f]+$/ || …) p = ""
```

- BusyBox awk v1.27.2（`/usr/bin/awk -> ../../bin/busybox`）在**第一个未转义 `/`**
  处结束 ERE 字面量，**即使在 `[...]` 内**：整个正则被截成 `^\/org\/bluez\/[^`，
  每行都抛 `awk: bad regex '^\/org\/bluez\/[^': Invalid regular expression`。
  最小复现：`[^[:space:]]` → MATCH1_OK；`[^/]` → bad regex；`[^\/]` → MATCH3_OK_ESCAPED。
- 后果链：CHAR 永远解析不出 → `select-attribute` / `notify on` 从未发出 →
  `Notifying=false` → pad 敲了没有 BLE 通知 → 网页却因 `Connected: yes` 显示已连接。
- 实证：`drum-bridge.log` 674 行 bad regex；`ble-midi-bridge.log` 涨到
  **30,773,474B**。而**真实 MIDI 曾经流过**：`/tmp/e1-drum-bridge/ble-midi-hex.log`
  13189B、mtime **16:28**（含 `808099377f`/`8080893740` 等），即 17:58 改写**之前**。
  这就是「之前正常、这两天坏」的时间线证据。
- 基线 `08c14aa1` 的 `discover_char` 用
  `/\/org\/bluez\/.*\/char[0-9A-Fa-f]+[[:space:]]*$/`（括号内无裸 `/`），且只要求
  `Connected: yes` —— 基线**有**自动连接与订阅，坏的是 17:58 改写版，不是「还原成
  原版少了订阅步骤」。
- 修复：两处 `[^/]` → `[^\/]`（新 132 行）。部署后 bad regex 计数 **0**。

**缺陷 2：`/api/bt action=connect` 恒 503。**

- 文件：`/mnt/sdcard/e1-linux/e1web/api.sh`，`bt_ctl()` connect 分支旧 **391 行**：

```sh
printf '%s\n' "$bc_info" | grep -q 'ServicesResolved: yes' && return 0 ;;
```

- 本 build 的 `bluetoothctl info` 从不输出该行 → 条件永假 → 即使链路已起也返回
  `503 {"ok":false,"error":"bt_action_failed"}`，`bt-last-error` 写
  `connect failed for 57:05:F9:DA:62:17`。基线期 api.sh 只查 `Connected: yes`。
- 修复：新增 `bt_services_resolved()`（新 379 行）用 `gdbus` 问
  `org.bluez.Device1 ServicesResolved`，connect 判定改为
  `grep -q 'Connected: yes' && bt_services_resolved "$mac"`（新 429 行）；
  无 gdbus 时退回基线的 Connected-only 行为。

**缺陷 3：连接失败把 bridge 永久暂停。**

- 旧 api.sh **1893 行**在 connect|disconnect 前 `: > "$BASE/bt-paused"`，
  只有**成功**路径（旧 1898 行）删除它。503 之后标记残留 →
  bridge `session_allowed()` 恒假 → 即使修好 awk，bridge 也不跑。
- 修复：失败路径若 `action=connect` 也 `rm -f bt-paused`（新 1965 行）；
  disconnect 仍保留标记（用户要求保持关闭）。

### 13.3 本轮 md5 与备份（设备路径，全部先备份后改）

| 文件 | 旧 md5 | 新 md5 | 备份 |
|---|---|---|---|
| `picoloop/tools/e1-ble-midi-bridge.sh` | `e914beacc5c0e312f6e3e7421076a7ef` | `04b9c9244a53cb4320338f7da23229d6` | `.bak-btfix-20261205-215002`（=e914beac） |
| `e1web/api.sh`（缺陷 2） | `f4ecbd5c8bd76452869b4ad08bae7563` | `1db59651888d49ce8f60437c2ca09c5c` | `.bak-btfix-20261205-215002`（=f4ecbd5c） |
| `e1web/api.sh`（缺陷 3+状态） | `1db59651888d49ce8f60437c2ca09c5c` | `397d20d730edebb55c19b9ce65ff6ddc` | `.bak-btpause-20261205-215456`（=1db59651） |
| `e1web/drum.html`（状态对齐） | `5535cf899fbc03682d991b09aea7488e` | `6d413c19f165a628a7152e7d3e73ccea` | `.bak-btfix-20261205-215002`（=5535cf89） |

- RAM 副本与源一致：`/tmp/e1-ble-midi-bridge.sh` = `04b9c924…`；
  filter `/tmp/e1-ble-midi-filter.awk` = `a8ce3339b6e5214b9f3dae2963239d58`（本身干净，未改）。
- `sh -n` 语法门：api.sh OK、bridge OK。api.sh 由 inetd 每请求重读，无需重启服务。
- 30MB 坏日志先归档 `tail -200` 到
  `/tmp/ble-midi-bridge-log-tail-20261205-215002.txt`（8074B）再截断为 0。
- bridge 另新增一行（新 217 行）：把本会话真正选中的特征路径写到
  `$BASE/ble-midi-char`（仅 RAM），供 api.sh 问 `Notifying` 用；陈旧路径自然报 false。

### 13.4 已验证：链路逐段 + 闭环（输出见会话 `device/*.out`）

| 段 | 证据 |
|---|---|
| hci0 / 配对 | `bluetoothctl info` Paired/Trusted/Connected 全 yes；bond 文件见 13.1 |
| 扫描 | `POST /api/bt action=scan` → **200**，`/api/bt/devices` 含 SMC-PAD |
| 断开 | `action=disconnect` → 200，`connected:no`、`midi:no`、`bt-paused` 生成 |
| 连接 | `action=connect` → **200 `{"ok":true,"action":"connect","mac":"57:05:F9:DA:62:17","verified":true}`**，`bt-paused` 被删 |
| BLE 订阅 | `gdbus … /org/bluez/hci0/dev_57_05_F9_DA_62_17/service0070/char0071 org.bluez.GattCharacteristic1 Notifying` → **`(<true>,)`**；bridge 日志 `Notifying: yes` / `Notify started` |
| bridge 存活 | `drum-bridge.pid=16995 alive=yes`，子进程 awk 17410 / tee 17411 / bluetoothctl 17412；bad regex **0** |
| FIFO | `/tmp/e1-drum-midi.fifo` 存在，drumd 16883 持读端 |
| drumd→ALSA | card0 `state: RUNNING owner_pid 16883` |

**合成注入闭环（明确标注：不是人手敲 pad）**，两级分别证明 bridge 下游各段：

```
stage1 写 /tmp/e1-drum-bridge/ble-midi-filter.in：
  [/service0070/char0071] Value: 80 80 99 34 7f   → awk 解帧 → reader.in → FIFO
stage2 写 /tmp/e1-drum-bridge/ble-midi-reader.in：
  808099357f                                     → 直接进字节转换 → FIFO
hex.log 尾部新增：808099347f / 8080893440 / 808099357f / 8080893540
drumd state：midi_seq 1→2、last="note 53 127"、last_pad=1、hits 0→1、peak=28381
card0：RUNNING，owner=drumd 16883
```

前一轮直接写 MIDI FIFO 的注入同样得到 `midi_seq 1→2`、`last="note 52 127"`、
`peak=28380`。两次都证明 **FIFO→drumd→ALSA 出声**通路完好。

**真实人手敲击闭环（已验证，22:13–22:17，监视器 `device/watch-strike.sh` 自动记录）：**

```
T+0s    midi=2   hits=1   hex=13211  last=note 53 127   ← 合成注入后的基线
T+240s  midi=4   hits=2   hex=13255  last=note 55 127   ← 第一次真实敲击
T+255s  midi=70  hits=60  hex=14718  peak=32767
T+273s  midi=140 hits=130 hex=16247  peak=28375
T+306s  midi=217 hits=201 hex=17941  peak=29836
T+324s  midi=268 hits=252 hex=19063  peak=32768         ← 敲击结束
T+348s  midi=270 hits=254 hex=19063  last=hit 1 110     ← hex 未涨：这是网页 pad 点击，不是 BLE
```

- 增量：**midi_seq 2→268（+266 个真实 note-on）、hits 1→252、hex 日志
  13211→19063B（+5852B 真实 BLE 通知）**，峰值多次到 28xxx–32768。
- 设备侧冻结证据（`device/real-strike-evidence.out`）：hex 日志 mtime **22:17**；
  真实包按音符统计 `808099347f`(note52)×258、`808099357f`(note53)×241、
  `808099377f`(note55)×163、`8080993f7f`(note63)×121、`8080993b7f`(note59)×26、
  `808099367f`(note54)×20、`8080993c7f`(note60)×9（含 16:28 历史份）；
  card0 `RUNNING owner_pid 16883`；bridge 日志 `Notifying: yes`×4、
  `Notify started`×4、`bad regex` **0**；`/api/bt` 仍
  `connected/paired/trusted/bridge/midi` 全 yes、`engine:drum`。
- 至此「扫描 → 连接 → **敲 pad** → 出声」全链路用真实事件计数 + 音频峰值证明完毕。
- **顺带发现（非链路故障）**：`map[3]` 为空 → **note 55 未映射**，敲该 pad 有
  MIDI（midi_seq 涨）但无 pad 命中（hits 不涨）、不出声。r909 预设里这一格是空的，
  属映射配置问题，本轮**未**擅自改用户鼓组映射。

**picoloop 那条路径复测（未被弄坏）**：`start mode=synth` →
`engine:"synth", bridge:"yes", midi:"yes"`，`/tmp/e1-bridge/ble-midi-char` 写出、
Notifying true、bridge.log bad regex 0、picoloop 持卡；再切回 drum →
`midi:"yes"`、**kit r909 保留**。

**部署后互斥矩阵复测**（`device/mutex-matrix.out`）：

| 阶段 | launch 返回 | card0 owner | shuffle/reader |
|---|---|---|---|
| drum 基线 | — | 21099（drumd） | 18090/18095 全 200 |
| start synth | `mode:synth, changed:true` | **11813（picoloop）** | 全 200，`engine:synth, midi:yes` |
| start drum | `mode:drum, changed:true` | **16883（drumd）** | 全 200，`engine:drum, midi:yes`，kit r909 |

e1rs 两实例全程存活且 bind 未变：`PID 11509 E1RS_BIND=0.0.0.0:18090`、
`PID 27903 E1RS_BIND=0.0.0.0:18095`。未重启 E1，未动 E1RS_BIND 闸门。

### 13.5 已验证：右侧状态与真实链路对齐

`/api/bt` 新增 `bridge`/`engine`/`midi` 三个字段，判定依据全部来自真实进程与 D-Bus：

- `bridge` = `drum-bridge.pid` 或 `bridge.pid` 存活且 cmdline 含 `e1-ble-midi-bridge.sh`；
- `engine` = `launch_mode()`（drum/synth/idle）；
- `midi` = `connected=yes` **且** bridge 存活 **且** `ble-midi-char` 指向本机 MAC 的
  特征 `Notifying=true`（gdbus）。

`drum.html` `srcRender()` 据此分级显示，**BT 已连但桥接/引擎缺失不再显示「可用」**：

| 真实状态 | 显示 | class |
|---|---|---|
| 全通 | `SMC-PAD · 已连接 · 可用(鼓机)` | `st on` |
| 引擎未起 | `… · 已连接 · 引擎未启动` | `st` |
| bridge 不在 | `… · 已连接 · 桥接未运行` | `st` |
| 未订阅 | `… · 已连接 · MIDI未订阅` | `st` |
| BT 断开 | `… · 未连接` | `st` |
| synth 全通 | `… · 可用(合成器)` | `st on` |

真实页面 `http://192.168.2.194:18080/drum`（200，61255B）实测显示
`SMC-PAD · 已连接 · 可用(鼓机)` / `st on`；其余五档用**标注为 mock** 的状态驱动
逐档验证文案与 class，验证后已还原真实状态。

### 13.6 sd-auth2 按用户指令部署（推翻 §12.3 的「不部署」）

- 源：144 `/home/doro/sd-auth2/shuffledrummer-offline`，**675 文件 / 136524KB**，
  页面版本标识 **SHUFFLE DRUMMER 2.6**。
- 推送：`adb push dir/.` → `/mnt/sdcard/e1-linux/shuffle/webroot-new`，
  675 文件 0 跳过、20.6s；设备端逐文件 md5 清单与源清单比对
  **`MANIFEST_MATCH=ALL_675_IDENTICAL`**，UTF-8 文件名完好。
- 切换（`mv`，旧树整棵保留）：

```
TS=20261205-220707
BACKUP=/mnt/sdcard/e1-linux/shuffle/webroot.bak-20261205-220707   (637 文件)
BACKUP_INDEX_MD5=2314990043c27a9278ca57e55cef0a1a
BACKUP_MAIN_MD5=7f6b71a977553bebfb8a603b5e4d8b2e
LIVE_FILES=675
LIVE_INDEX_MD5=3608182f09a6e9d7c21b33e0e85d2a51
LIVE_MAIN_MD5=b54e48216609777767f8f22c2c616dea
```

- 重启：`/api/shuffle action=stop` → `start` **try1 即 `running:true pid 11509`**
  （本轮端口空闲，未触发 15–35s rebind 等待；重试逻辑仍在）。
- HTTP 实测（144 curl）：

```
/                         200 171732B text/html
/index.html               200 171732B
/src/main.js              200 144691B application/javascript
/src/persistence/offline.js 200 1412B
/assets/drums-manifest.json 200 34909B application/json
/fonts.css                200 369B text/css
/favicon.ico              200 14677B image/x-icon
/src/ui/transport.js?v=1796114243  200 11625B   （?v= 查询串被正确忽略）
/assets/Bass%205.wav      200 651438B audio/wav （空格文件名 URL 编码可取）
/styles/                  404（目录列举不支持，属正常；单文件全 200）
已移除模块必须 404：src/persistence/auth.js 404、beat.html 404、src/ui/share-panel.js 404
PHP 端点由 e1rs 内置 stub 应答：stats.php 200 {}、save.php 200 {}、auth.php 200 {"ok":false,"logged":false}
```

- **服务字节 = 源字节**：11 个代表文件下载后 md5 与源清单逐一比对，
  10 个完全一致；唯一差异是 `index.html`，原因是 **e1rs 在响应时注入 PWA 头**：

```
磁盘 171278B vs 响应 171732B，diff 只有 </head> 前一行：
+<meta name="theme-color" …><link rel="manifest" href="/manifest.webmanifest">
+<link rel="apple-touch-icon" href="/icon-192.png"><script src="/e1-pwa.js" defer></script>
/manifest.webmanifest 200 582B、/icon-192.png 200 2539B、/e1-pwa.js 200 1317B
```

  磁盘文件本身与源 md5 相同（清单 ALL_675_IDENTICAL），**不是部署丢失或改写**。
- 浏览器实载 `http://192.168.2.194:18090/`：标题
  `Shuffle Drummer — Online shuffle groovebox & Sampler`，正文渲染出
  `SHUFFLE DRUMMER 2.6`、211 个 button、10 个 canvas、传输/采样器/步进器面板齐全，
  `sampler-watchdog.js` 正常启动（`[SMP-WD …] démarré — intervalle 8s`）。
- console 仅 **4 条 404**，且**源项目本来就缺这 4 个文件**（清单中 0 命中）：
  `assets/perso/lvl6.png`、`lvl7.png`、`lvl8.png`、
  `assets/tooltips/bubble-01-click-play.png`。属上游素材缺口，非部署问题，
  不影响功能（perso 只到 lvl5）。
- 共存：reader `:18095/` 200/36891B、`books.json` 200/1264B；
  drum `:18080/drum` 200/61255B；FTP `running:true pid 17131`。
- 互斥仍生效：见 13.4 矩阵（drumd↔picoloop 双向先停对方，e1rs 两实例不受影响）。
- **未**出现需要域名/凭据才能运行的报错：`E1RS_AUTH=0`（LAN 开放），
  `offline.js` 为账号 no-op shim，`auth.php` stub 返回 `logged:false` 而页面照常工作。

### 13.7 未验证 / 待确认（如实列）

- ~~人手敲 pad 的真实 BLE 通知~~ **已于 22:13–22:17 取到并验证**（见 13.4 真实敲击段）：
  midi_seq +266、hits +251、hex 日志 +5852B、peak 多次 28xxx–32768。
  早期两次监视（30s / 12min 前半段）无人敲击，故当时列为未验证；现已销项。
- **note 55（map[3]）未映射**：敲该 pad 有 MIDI 无声音。属预设映射空格，
  不是链路回归；是否补映射由用户决定，本轮未改。
- **像素级 UI 截图**仍受 Browser 面板隐藏限制
  （`NATIVE_BROWSER_VIEWPORT_UNAVAILABLE`，viewport 0x0）；320×320 不溢出/不截断
  只有计算样式与 `scrollWidth==clientWidth` 度量，无真机 DRM 截图。
- 原生 SogouE1 启动碰蓝牙 / BTCOEX 开关与启动器链路是否互相踩：**本轮未复现**。
  本轮故障已被三处文件级缺陷完全解释，bond 与链路均完好，故未再动原生侧。
- picoloop 引擎只验证启停、声卡归属、MIDI 订阅，**未**验证其音频内容正确性。
- sd-auth2 的**听感/演奏功能**（浏览器 WebAudio 出声、录音、导出）未做人工验证；
  只验证了页面加载、模块与素材可取、无致命 console 错误。
- 上游缺的 4 个 png 未补（不属授权项目内容，不自行造素材）。

### 13.8 回滚点（全部可一条命令回退，未重启设备）

```sh
W=/mnt/sdcard/e1-linux/e1web; P=/mnt/sdcard/e1-linux/picoloop/tools
# 1) bridge 回到 17:58 改写版（注意：该版就是坏的，回滚等于恢复故障）
cp $P/e1-ble-midi-bridge.sh.bak-btfix-20261205-215002 $P/e1-ble-midi-bridge.sh
# 1b) 回到 12-03 已知可用基线（推荐的真·回滚目标）
cp /home/doro/e1-backup-20261203-0952/sdcard/e1-linux/picoloop/tools/e1-ble-midi-bridge.sh \
   $P/e1-ble-midi-bridge.sh        # 在 144 上取源再 adb push；md5 08c14aa1…
# 2) api.sh 回到本轮之前（保留 kit 修复，去掉 BT 修复）
cp $W/api.sh.bak-btfix-20261205-215002 $W/api.sh
# 2b) 只回滚「失败清 pause」那一步
cp $W/api.sh.bak-btpause-20261205-215456 $W/api.sh
# 3) drum.html 状态区回到旧文案
cp $W/drum.html.bak-btfix-20261205-215002 $W/drum.html
# 4) ShuffleDrummer webroot 整棵回退（675→637）
S=/mnt/sdcard/e1-linux/shuffle
mv $S/webroot $S/webroot.sd-auth2 && mv $S/webroot.bak-20261205-220707 $S/webroot
# 回滚 4 后需 /api/shuffle stop→start 让 e1rs 重读 ROOT
```

bridge 源文件被 `start-drum.sh` 与 `control.sh` 共用，回滚后需一次
`/api/launch action=stop&mode=…` → `start` 才会把新副本拷进 /tmp。

### 13.9 可复跑命令（144 上；token 只进变量不回显）

```sh
S=9bf85236432e9459; B=http://192.168.2.194:18080
TOK=$(adb -s $S shell cat /mnt/sdcard/e1-linux/e1web/token | tr -d '\r\n')
H='X-E1-Request: 1'
# 链路状态（含 bridge/engine/midi 三个新字段）
curl -s "$B/api/bt"; echo
# 扫描 → 连接（现在应 200 verified:true）
curl -s -X POST "$B/api/bt" -H "$H" -d "csrf=$TOK&action=scan&seconds=8"
curl -s -X POST "$B/api/bt" -H "$H" -d "csrf=$TOK&action=connect&mac=57:05:F9:DA:62:17"
# 真实订阅属性（bluetoothctl info 不打印 ServicesResolved，必须问 D-Bus）
adb -s $S shell gdbus call --system --dest org.bluez \
  --object-path /org/bluez/hci0/dev_57_05_F9_DA_62_17/service0070/char0071 \
  --method org.freedesktop.DBus.Properties.Get org.bluez.GattCharacteristic1 Notifying
# 逐段快照 / 合成注入 / 互斥矩阵 / 部署校验（会话产物，不进 git）
adb -s $S shell sh /tmp/engine-snap.sh
sh /tmp/inject-verify.sh      # 内部 adb push inject-chain.sh；标注为合成注入
sh /tmp/mutex-matrix.sh
sh /tmp/http-md5-check.sh     # 服务字节 vs sd-auth2 源清单
adb -s $S shell sh /tmp/md5-audit.sh
# 真实敲击监视（人按一下 pad 即打印增量）
sh /tmp/watch-strike.sh
```

### 13.10 push 状态

- 之前两次 plain push 均因 GitHub 出口超时/非快进被拒（本地 ahead 60 / remote ahead 24），
  本地提交 `e8914bf`、`784fafe` 保留，未强推未 rebase。
- 本轮同步 repo 三个文件（`e1web/api.sh`、`e1web/drum.html`、
  `picoloop-e1/tools/e1-ble-midi-bridge.sh`）+ 本 handoff，scoped commit
  **`30cc1c0`**（repo md5 与设备逐一相同：397d20d7 / 6d413c19 / 04b9c924，
  `sh -n` 双过）。
- 本轮**唯一一次** plain push 结果：**被拒（non-fast-forward）**。

```
To https://github.com/dororo42/e1-dev.git
 ! [rejected]        main -> main (non-fast-forward)
git rev-list --left-right --count origin/main...main → 24  61
```

  即 remote ahead 24 / local ahead 61。按约束**未** force、**未** rebase、
  **未** merge，本地提交 `30cc1c0` 完整保留；要上线需用户先决定如何整合远端 24 个提交。
- 注意：repo worktree 里的 bridge 曾是一份**更旧的 123 行变体**
  （md5 `9a621360b82b49a2c696dcf4d4142e48`，未提交 M），与设备 261→270 行 lineage
  不同源；本轮以**设备上实测可用的 270 行修复版**覆盖，旧变体已另存
  `/home/doro/bridge-repo-worktree-9a621360.sh` 与会话 `device/bridge-repo-worktree.sh`。


---

## 14. 2026-12-09 阶段快照：VMPC 延迟显式 100 ms、启动器闲置/开机事实、并行线与下步计划（08:55 撰写，13:30 事实版更新）

同日快照在 `handoffs/2026-12-09-085500-e1-vmpc-latency/HANDOFF.md`（`handoffs/` 被
`.gitignore:2` 整目录忽略，仅本机流转、永不 commit）。
本轮**未 commit、未 push、未重启设备、未触碰启动链**。本节写于 08:55（当时 E1 离线，144 与
Windows 本机 `adb devices` 都为空，故凡标「设备」的项都是待验证）；**13:30 追加 14.11 事实版，
设备已上线并完成 P0 部署实测，同时发现设备脚本是比仓库更新的一条血缘**。凡本节正文与 14.11
冲突的句子，一律以 14.11 为准（保留旧叙述只为留下推理过程）。

### 14.1 代码改动（只在工作区）——08:55 的 8 行版**已作废**，最终版见下

> 08:55 的判断前提（「仓库那份是基线、设备是旧的」）在 13:20 被推翻。下面表格描述的是**已作废**
> 的 8 行改动，保留只为留下过程；最终落盘产物是后面的「13:20 反向同步版」。

文件：`e1web/vmpcctl.sh`，8 行新增、0 行删除（作废）。

| 位置 | 内容 |
| --- | --- |
| 21–23 行 | 头部注释新增一段：`--alsa-latency-us` 始终显式传入，默认 100000 µs（100 ms），可用 `E1_VMPC_LATENCY_US` 覆盖，不再回落到二进制内置的 20000 µs |
| 39 行 | `LATENCY=${E1_VMPC_LATENCY_US:-100000}` |
| 40 行 | `case "$LATENCY" in ''\|*[!0-9]*) LATENCY=100000 ;; esac`（非法值回落，与 `run.sh` 的 `IDLE` 校验同风格） |
| 126 行 | `setsid` 分支追加 `--alsa-latency-us="$LATENCY" \` |
| 134 行 | 无 `setsid` 的回退分支追加同一行 |

其余参数原样：`--device` / `--documents` / `--midi-fifo` / `--ctl-fifo` / `--fifo-format=ble` / `--duration=0`。

字节与摘要（144 仓库侧，13:30 事实版）：

```
git HEAD   :e1web/vmpcctl.sh → md5 99546de7a643adf47e9f996e16fff410   6285 B / 180 行  （陈旧线性）
08:55 工作区（作废）         → md5 2cefdf888f3d46428db3555fb72004ff   6692 B / 189 行
设备原文件（已备份）         → md5 7f38d84755edafb56d4691d87a7f80ed  11299 B / 282 行  （新线性）
13:20 工作区 = 设备现行      → md5 e97ecb5e7a7ad4f8b9a074f3d8ac45af  11619 B / 286 行
sh -n e1web/vmpcctl.sh     → rc=0（ASCII、LF、755）
```

最终版 = **以设备 282 行版为基线**，只动两处：第 75 行 `LATENCY=${E1_VMPC_LATENCY_US:-100000}`
（原 50000），第 68–73 行注释改写为同时记下 50 ms 的历史结论与本轮 100 ms 的真机实测值。设备侧
`vmpcctl.sh` 行号：`FRAMES=` 74、`LATENCY=` 75、`RUN_PRE` 79–80、`--frames … --alsa-latency-us`
183 与 192（两个分支）、`--gain-file` 185/194、`trim_file "$DATA/vmpc.log"` 174、
`cap_log_loop` 201。作废原因（陈旧线性推上去会 `die no_server`）见 14.11。

### 14.2 VMPC 现状事实（今日核对）

> 13:30 校正：下面「改动前脚本不传帧数/延迟」「脚本期望 `e1web/vmpc-headless`」两句只对**仓库陈旧
> 线性**成立；设备现行 282 行版一直显式传 `--frames=512 --alsa-latency-us`（默认 50000）并用
> `VMPC_HOME` + 自带 loader。真机事实见 14.11。

- 调用链：启动器 `launcher/qml/main.qml` 的 VMPC 行（270 行起）→ `e1web/api.sh:1878`
  执行 `sh "$BASE/vmpcctl.sh" "$vaction"`（不附加任何参数）→ `e1web/vmpcctl.sh` 的
  `do_start`（108–134 行，参数行在 126 与 134）。
- 改动前脚本**不传**采样率/帧数/延迟，实际值全部来自二进制内置默认（源码在项目外
  `/home/doro/vmpc-spike/headless-host/main.cpp`）：`sampleRate = 44100`（100 行）、
  `frames = 256`（101 行）、`alsaLatencyUs = 20000`（106 行）；应用处 648–649 行
  （`setSampleRate` / `resizeBuffers`）、876–879 行（`snd_pcm_set_params`）、
  886–890 行（`snd_pcm_get_params` 后打印 `alsa:` 行）。
- 现在生效值：44100 Hz / block 256 帧 / 目标延迟 **100 ms**（脚本显式传入）。
  buffer 与 period 仍不是显式参数，由 ALSA 按延迟目标协商，真机值只看
  `/tmp/e1-vmpc/vmpc.log` 的 `alsa:` 行。
- 二进制不在仓库、不在部署矩阵：`launcher/install/targets.conf:7` 只装 `vmpcctl.sh`；
  脚本期望 `/mnt/sdcard/e1-linux/e1web/vmpc-headless`（47–49 行的 `SELF_DIR` / `BIN` 推导，
  可用 `E1_VMPC_BIN` 覆盖），数据目录默认 `/mnt/sdcard/e1-linux/vmpc/documents`（37 行）。
  缺件时 `start` 报 `no_server` / `bad_root`（114–115 行），按钮显示「失败」。

### 14.3 启动器「无操作回原生」= 已实现

- 阈值默认 **300 s**：`launcher/run.sh:54-55`（`E1_LAUNCHER_IDLE`，非数字回落 300）→
  `run.sh:60-61` 写 `token.js` → `main.qml:43` 的 `idleLimit`。
- 计时器：`main.qml:1136-1153`，1 s 周期，`idleLeft = idleLimit - (now - max(lastTouch, lastNet))`，
  到 0 调 `requestNative("idle")`（1150 行）。
- 起点与重置：`Component.onCompleted`（1155 行）启动即起算；`resetIdle()`（480–483 行）由
  触屏/按键（`noteContact` 485–489，挂接 1208/1232/1283 行；`Keys.onPressed` 1161 行）触发；
  局域网客户端活动经 `noteNet`（520–524 行）用状态回包的 `activity` 时间戳续期；按住不放或
  翻页未落定期间不截止（1141 行）。
- 退出动作：`requestNative` → `Qt.exit(42)`（490–498 行）；`hook/SogouE1:60-63` 见 42 即
  `touch /tmp/e1launcher.session-native`，本次开机后续都走原生。
- 范围：只在启动器 QML 进程内，原生 UI 无此计时；启动器两个页面都生效。
- **事实缺口**：闲置退出时 hook 的 `stop_web_audio` 只 `control.sh stop` + `stop-drum.sh`
  （`hook/SogouE1:24-34`），**不停 vmpc**；`hook/SogouE1` 属用户已确认不改动范围，处理方式见 P3。
- 真机旧证据（2026-12-05，见本节所在文件）：第 21 行「启动器已按空闲退出」、第 99 行
  `PASS S10 ... (idle exit)`、第 142 行 `qml: idle 12s reached: returning to native`（缩短阈值实测）。

### 14.4 开机行为（保持不动）

- 现状：`/usr/bin/SogouLunch.sh` 优先执行 `/userdata/system/SogouE1` hook，hook 默认拉起
  `/userdata/system/launcher/run.sh`（`hook/SogouE1:51-54`、`launcher/run.sh:2-3`），
  失败/退出码 42/连续 3 次快退则 `exec /usr/bin/SogouE1`（37-49、60-76、80 行）。
- 该 hook **不由安装器管理**：`launcher/install/targets.conf` 1–14 行无 hook 条目，
  `launcher/install/install.sh:99-100` 只用 `/usr/bin/SogouE1` 的 sha256 做固件身份门。
  仓库内的 `hook/SogouE1` 是参考副本（提交 `8878793`，从设备回收）。
- 文档侧证据：本节所在文件第 529-530 行（`/etc/inittab`、`/usr/bin/SogouLunch.sh`、
  `/userdata/system/SogouE1` 三项 startup md5 核对 OK）、第 565 行链路
  `SogouLunchProbe.sh → SogouLunch.sh → /userdata/system/SogouE1 → launcher/run.sh`。
- **用户已确认**：不新增任何开机自启（不加 `.desktop`/init 脚本/autostart 项/默认 Activity），
  也不改动该 hook。已备未装的 `e1web/tools/install-headless-wrapper.sh` 继续不装
  （`e1web/HEADLESS.md`：「脚本已写入仓库，但未在真机执行」）。

### 14.5 并行线状态（今日取证范围，含未取证项）

| 线 | 仓库/主机证据 | 状态 |
| --- | --- | --- |
| padwolf 桥接（E1 出声 / 蓝牙 MIDI / 局域网导出）第一阶段 | 未跟踪目录 `e1web/padwolf/`：`e1-padwolfctl.sh`（18091 独立 inetd，第 4 行声明不碰 drumd/picoloop/VMPC/e1web/启动器）、`padwolfweb.sh`（静态站 + `/e1/hit\|bank\|activate\|restore\|export\|status\|log`，写 `/tmp/e1-drum.cmd`，**无 token、LAN 信任**）、`padwolf-e1.js`（native-shell shim：浏览器不出声，全部转 E1 drumd）、`prepare.py`（144 上用 ffmpeg 转 44.1k 单声道 16-bit kit）。产物在 `/home/doro/padwolf_work/`：`padwolf-site.tar.gz` 5,081,476 B（12-08 08:48）、`pw-trap1.tar.gz` 944,999 B（12-08 08:48）、`kit/pw-trap1/`、`stage/` | **第一阶段=已落码未接入**：`grep -rI padwolf` 在整个仓库（除该目录自身）零命中，即 `api.sh`、`launcher/install/targets.conf`、`selfcheck.sh`、启动器都没引用它。真机 18091 端到端**无证据**（设备离线，主机侧也没有留下 log/report 文件）。蓝牙 MIDI 输入与浏览器触发是两条不同链路，padwolf 这条只覆盖「浏览器→drumd→ALSA」。 |
| VMPC web 控制页 | `grep -i vmpc` 命中仅 `launcher/qml/main.qml`、`launcher/qml/pages/HomePage.qml`、`e1web/api.sh`、`e1web/vmpcctl.sh`、`launcher/install/{targets.conf,install.sh}`；`e1web/drum.html` 与首页模板无 vmpc 字样 | **未实现**。现状只有启动器上的一行（启停 + `hw:0,0` 显示）和 `POST/GET /api/vmpc`；没有浏览器侧控制页。 |
| RemoteFM1 1.0.0 离线包 | `/home/doro/E1-dev` 内 `grep -i 'remotefm\|fm1'` 只在 `handoffs/2026-11-28-224951-e1-phase-b-ready/HANDOFF.md` 命中（与该线无关）；144 全盘 `find -maxdepth 4 -iname '*remotefm*'` 零命中；只有无关的 `/home/doro/sloop-fm1`（VAVE FM1 刷机线，10-23 起未动） | **本仓库无法取证**。该产物不在 E1-dev，也不在 144。要写进 handoff 需给出所在仓库/机器路径，否则任何「1.0.0 已完成/已验证」的描述都是推测。 |
| 常驻引擎日志封顶修复 | E1-dev 内无轮转/封顶实现：各 ctl 只有启动时 `: >"$LOG"` 截断与失败时 `tail -n 2` 取原因（如 `vmpcctl.sh:142`、`ftpctl.sh:252`、`readerctl.sh:190`、`shufflectl.sh:363`、`webdavctl.sh:206`）；`grep -E '封顶\|log.?cap\|MAX_LOG'` 无实现命中 | **未在本仓库落码，但设备上已经活着**（13:30 更正）：设备现行 282 行 `vmpcctl.sh` 已实现封顶——`LOG_MAX=262144` / `LOG_KEEP=65536` / `METRICS=60` / `--quiet-midi`（51–58 行），启动前 `trim_file "$DATA/vmpc.log"`（174 行）截引擎自己追加的 `documents/vmpc.log`，起进程后 `cap_log_loop` 每 60 s 截 `/tmp` 侧日志（148–153、201 行）。仓库那份 189 行版没有这段，属于「设备领先仓库」的一条。实测见 14.11。原「仓库内无实现」结论保留：E1 上会持续增长的日志至少包括 `/mnt/sdcard/e1-linux/drum/net-events.log`、MIDI hex 与 `midi_seq` 日志（`e1web/status.sh:37-39` 读其尾行）、`/tmp/padwolf-events.log`（tmpfs，掉电即清但吃 512 MB 内存）。该修复应在别的会话/仓库，需指认路径后再并线。 |

### 14.6 环境与仓库状态

- `ssh -o BatchMode=yes doro@192.168.2.144` 正常（主机 `doroubuntu`）。
- 08:55 E1 不在线：144 上 `adb devices -l` 空；Windows 本机
  `C:\Users\Administrator\Downloads\Nuc_software\scrcpy-win64-v3.2\adb.exe devices -l` 亦空。
  本轮**未**做 LAN 探测（192.168.2.194 的 18080 未复核）。
- 13:20 起 E1 在 **Windows 本机** adb 上线（不在 144）：`9bf85236432e9459 device`，
  adb 1.0.41 / 35.0.2。设备 `uname` = `Linux rockchip 4.4.143 #7 SMP PREEMPT aarch64`、无
  `getprop`、声卡 `rockchip,rk3308-acodec`（card0）；Git Bash 下必须
  `export MSYS2_ARG_CONV_EXCL='*'`，否则 `E1_VMPC_STATE=/tmp/...` 这类赋值会被改写成
  `C:/Users/.../Temp/...`。设备 RTC 比 144 快约 4 h（设备 `date` 13:23 vs 144 09:00），
  备份名按设备侧 `date` 取。
- **设备领先仓库的 drift（13:30 新增，接手必读）**：`e1web/vmpcctl.sh`（设备 282 行 vs 仓库
  189 行）、`e1web/api.sh`（设备 `e2820ff8ce32a2d12a263b6fc7ccf2ad` vs 仓库
  `27664a09adc65c14e3e5f80ac270d9e7`，设备多 `volume` 路由）、启动器（设备在
  `/userdata/system/launcher/`，`run.sh` `32d86164da5443d499cb861dc1850e79`、`qml/main.qml`
  `124baf26a604aad253b6bd357a6f04c1`；仓库 `cf18c2939144232ff2958307ac730f56` /
  `1b69a0b6e97795e8ae27c827acc7c731`）。仓库路径 `/mnt/sdcard/e1-linux/launcher` 在设备上不存在。
  凡要以设备为准改这些文件，先按 14.11 的「拉回基线」做法，别直接推仓库版。
- `git status --porcelain`（13:30）：`M docs/handoff.md`、`M e1web/vmpcctl.sh`、
  `?? e1web/padwolf/`（4 个文件）、
  `?? launcher/tests/input-check`（aarch64 静态 ELF，710,400 B，12-07 21:07，12-05 触屏注入验证用的工具）。
- `git status -sb` 显示 `## main`，**该分支没有配置 upstream**；按最后一次 fetch 的
  `origin/main`（`6bf4421`，12-06 21:07；`.git/FETCH_HEAD` mtime 12-06 21:11）计算
  `origin/main...main` = `0 6`，即本地领先 6。远端真实状态本轮未复核（不 fetch、不 push）。

### 14.7 下步计划（按优先级）

每条给「目标 / 前置 / 验证 / 完成标准」。P0 起就是设备上线后的第一件事。

> **13:30 状态**：P0 **已完成**（含部署与真机 `alsa:` 实测，见 14.11）；P1 **已完成**（二进制与
> documents 齐备，且比预期多一套自带 sysroot）；P2 **部分**（120 s 静默无 xrun，32 音压力未做）；
> P3 仍未决；P4 仍按用户要求不 commit/不 push。

**P0 — 把 vmpcctl.sh 推到设备并实测 100 ms 协商结果**

- 目标：设备端 `/mnt/sdcard/e1-linux/e1web/vmpcctl.sh` 与工作区 md5 一致，真机 ALSA 按 100 ms 协商。
- 前置：E1 通过 adb 上线（`adb devices` 出现 `9bf85236432e9459 ... device`）。
- 验证：`/tmp/e1-vmpc/vmpc.log` 的 `alsa:` 行（`main.cpp:886-890` 打印）。44100 Hz 下 100 ms
  目标对应 **buffer≈4410 帧**，period 由 ALSA 按硬件约束拆分，以日志实测值为准，不预设。
- 完成标准：日志出现 `buffer=<约 4410> frames (≈100 ms)`，且设备文件 md5 与工作区
  `e97ecb5e7a7ad4f8b9a074f3d8ac45af` 相同（推送前留 `.bak-<ts>` 与旧 md5）。
  **08:55 写的 `2cefdf888f3d46428db3555fb72004ff` 作废**：那是陈旧线性，推上去设备会起不来。
- 命令（144 上）：见 14.10。

**P1 — 确认 vmpc 真机是否可跑（缺件即定性）**

- 目标：查清 `/mnt/sdcard/e1-linux/e1web/vmpc-headless` 与 `/mnt/sdcard/e1-linux/vmpc/documents`
  是否已在设备上；不在就明确记为「按钮必然报 `no_server`/`bad_root`」，而不是当成延迟问题。
- 前置：P0 的 adb 通道。
- 验证：`adb shell ls -l` 两处路径 + `sh vmpcctl.sh start` 输出的 `error=` 码。
- 完成标准：要么 `running=1`，要么给出缺件清单与补齐方案（二进制+sysroot 库+documents，见
  `vmpcctl.sh:21-23` 注释）。
- 注意：声卡互斥——drumd/picoloop 与 vmpc 抢同一 ALSA 设备（提交 `8cd39f2` 就是为 synth 前让开
  声卡），实测前先确认当前引擎状态。

**P2 — 100 ms 的实际听感与稳定性判定**

- 目标：确认放宽到 100 ms 后无 underrun、无敲击延迟投诉；同时给 20 ms 是否仍需保留一个可选项。
- 前置：P0、P1 通过，SMC-PAD 或 MIDI 能触发 VMPC。
- 验证：`vmpc.log` 的 metrics 行（默认每 5 s，`main.cpp:105`）与人工连打 32 同发（`--stress` 等价场景）。
- 完成标准：连续 ≥5 分钟演奏无 underrun/xrun 记录；若出现，改试 `E1_VMPC_LATENCY_US=50000`
  并记录两侧数值，而不是改脚本默认。

**P3 — 闲置退出不停 vmpc 的缺口（需用户选择，不擅自动 hook）**

- 目标：决定「回原生后 vmpc 是否应继续出声」。
- 前置：用户口径。`hook/SogouE1` 已被明确列为**不改动**，所以可选路径只剩：
  (a) 维持现状并接受 vmpc 常驻出声；(b) 在 `api.sh` 的原生退出/引擎互斥路径里加 vmpc stop；
  (c) 启动器 `Qt.exit(42)` 之前先 `POST /api/vmpc action=stop`（改 QML）。
- 验证： whichever 方案落地后，实测闲置回原生 → 声卡释放（`/proc/asound/card0/pcm0p0/sub0/status`
  或再次 `start` 不报设备忙）。
- 完成标准：文档与本节 14.3 的「事实缺口」条目被更新为已处理，或明确记为「按用户决定保留」。

**P4 — commit / push 决策**

- 目标：把工作区改动落到历史并同步远端。
- 前置：**用户明确批准**（本轮被要求不 commit、不 push）；push 前需先 `git fetch` 复核远端，
  因为最后的 remote ref 停留在 12-06 21:11，且 12-05 曾因 non-fast-forward 被拒（见 §13.10）。
- 验证：`git status -sb` 出现 `## main...origin/main` 且无 `ahead`。
- 完成标准：一次 plain push 成功，不强推、不 rebase；出口失败按既有退避重试纪律继续。

**P5 — padwolf 线接入部署矩阵 + 真机端到端**

- 目标：把 `e1web/padwolf/` 四件纳入 `launcher/install/targets.conf` 与 `install.sh` 的
  关键串校验，并跑通浏览器→drumd→ALSA 出声、kit 导出（`/e1/export`、`/e1/export?kind=kit`）。
- 前置：设备上线；决定 18091 是否保持「无 token、LAN 信任」（当前是）；`/mnt/sdcard/padwolf`
  站点与 kit 推送（两个 tar.gz 已在 144）。
- 验证：`GET /e1/status` 返回 drumd 状态、`POST /e1/hit?pad=1&vel=100` 后 `/e1/log` 出现增量、
  导出的 WAV 可在 PC 端解出非静音波形。
- 完成标准：三项（出声、蓝牙 MIDI 关系说明、局域网导出）各有实测证据或明确写「不适用」，
  且 padwolf 端口不撞 18080/18090/18095/2121。

**P6 — VMPC web 控制页（若要）**

- 目标：LAN 浏览器可启停/查看 VMPC（当前仅启动器本机操作）。
- 前置：产品决定是否做，以及是否复用 `drum.html` 还是新页；与 P5 的端口/免登录策略一致。
- 验证：浏览器点启动→`/api/vmpc` 回 `running:true`，停止→`released:1`。
- 完成标准：页面 + 一次真机往返实测记录进 handoff。

**P7 — RemoteFM1 离线包 / 引擎日志封顶：先指认仓库**

- 目标：把这两条并行线纳入同一份状态表。
- 前置：给出仓库路径（E1-dev 与 144 上均无证据，见 14.5）。
- 验证：读该仓库的构建产物版本号与打包清单（1.0.0 的 `离线包` 内容物 md5 清单）；日志封顶则
  看实现是否有行数/字节上限与截断测试。
- 完成标准：两条线各自有「已验证/未验证」条目，而不是靠记忆描述。

### 14.8 明确不做（本阶段约束）

- **不新增开机自启**：不加 `.desktop` 自启项、不加 init/inittab/init.d 脚本、不改
  `SogouLunch.sh`、不改 `/userdata/system/SogouE1` hook、不改默认 Activity；
  `e1web/tools/install-headless-wrapper.sh` 继续不装。
- **不扩大授权范围**：不新建或外发 token、不把 `e1web/token` 的语义放宽、不给 padwolf 18091
  之外的新端口加免登录面（若加端口必须在本节留痕）、不把任何本机服务暴露到公网。
- **未经确认不动系统/设备**：不重启设备、不重启或新增系统服务（inetd 配置、wpa_supplicant、
  dhcpcd、蓝牙栈）、不 `killall SogouE1`（同名可能是监督 shell，按 `/proc/PID/exe` 区分）。
- 本轮不 commit、不 push、不改 `hook/SogouE1`、不改 `launcher/install/targets.conf`。

### 14.9 关键命令速查（可照抄）

P0 全序（13:30 事实版，**在 Windows 本机 adb 执行**，不是在 144；Git Bash 先
`export MSYS2_ARG_CONV_EXCL='*'`）：

```sh
# 0) 确认设备在线（必须出现 9bf85236432e9459  device）
export MSYS2_ARG_CONV_EXCL='*'
adb devices -l

# 1) 设备侧备份 + 旧 md5（改真机文件前必做；本轮实际生成 vmpcctl.sh.bak-20261209-132302）
adb -s 9bf85236432e9459 shell 'cp -p /mnt/sdcard/e1-linux/e1web/vmpcctl.sh /mnt/sdcard/e1-linux/e1web/vmpcctl.sh.bak-$(date +%Y%m%d-%H%M%S); ls -l /mnt/sdcard/e1-linux/e1web/vmpcctl.sh.bak-*; md5sum /mnt/sdcard/e1-linux/e1web/vmpcctl.sh'
# 旧值应为 md5 7f38d84755edafb56d4691d87a7f80ed（282 行 / 11299 B）；若不是，先停下核对血缘再决定

# 2) 推送新脚本（工作区与设备统一 md5 e97ecb5e7a7ad4f8b9a074f3d8ac45af）
adb -s 9bf85236432e9459 push <本机路径>/vmpcctl.sh /mnt/sdcard/e1-linux/e1web/vmpcctl.sh
adb -s 9bf85236432e9459 shell 'chmod 755 /mnt/sdcard/e1-linux/e1web/vmpcctl.sh; sh -n /mnt/sdcard/e1-linux/e1web/vmpcctl.sh; echo sh_n_rc=$?; md5sum /mnt/sdcard/e1-linux/e1web/vmpcctl.sh'

# 3) 只读确认引擎树在位（设备版用 VMPC_HOME，二进制不在 e1web/）
adb -s 9bf85236432e9459 shell 'ls -l /mnt/sdcard/e1-linux/vmpc/vmpc-headless /mnt/sdcard/e1-linux/vmpc/lib/ld-linux-aarch64.so.1; ls -d /mnt/sdcard/e1-linux/vmpc/documents'

# 4) 走 inetd API 重启 vmpc。POST 必须带 csrf=<token>：只带 ?token= 会 403 bad_csrf。
#    token 只在设备内读取，不打印。start 的 POST 回包可能因 cap_log_loop 占住 CGI 管道而不结束，
#    所以一律加 -T，并用第 5 步的 GET 判定，不要靠 POST 是否返回。
adb -s 9bf85236432e9459 shell 'T=$(cat /mnt/sdcard/e1-linux/e1web/token); wget -q -T 8 -O - --post-data="action=stop&csrf=$T" "http://127.0.0.1:18080/api/vmpc"; echo'
adb -s 9bf85236432e9459 shell 'T=$(cat /mnt/sdcard/e1-linux/e1web/token); wget -q -T 8 -O - --post-data="action=start&csrf=$T" "http://127.0.0.1:18080/api/vmpc"; echo'

# 5) 判定：GET status 要 token；alsa: 行给协商值
adb -s 9bf85236432e9459 shell 'T=$(cat /mnt/sdcard/e1-linux/e1web/token); wget -q -T 8 -O - "http://127.0.0.1:18080/api/vmpc?token=$T"; echo'
adb -s 9bf85236432e9459 shell 'grep -E "vmpc-headless start|alsa:|METRIC" /tmp/e1-vmpc/vmpc.log | tail -6'
# 期望：rate=44100 frames=512；alsa: buffer=4410 frames (100.00 ms) period=882 frames (20.00 ms)；METRIC 行 xruns=0 werr=0

# 6) 失败回滚（换回备份后重复第 4 步）
adb -s 9bf85236432e9459 shell 'cp -p /mnt/sdcard/e1-linux/e1web/vmpcctl.sh.bak-20261209-132302 /mnt/sdcard/e1-linux/e1web/vmpcctl.sh'
```

非侵入对照法（13:30 用过：不改设备文件、只在隔离状态目录跑一次引擎，测完自清）：

```sh
P='E1_VMPC_STATE=/tmp/e1-vmpc-probe E1_VMPC_MIDI_FIFO=/tmp/e1-vmpc-probe-midi.fifo E1_VMPC_CTL_FIFO=/tmp/e1-vmpc-probe-ctl.fifo E1_VMPC_METRICS=5'
adb -s 9bf85236432e9459 shell "$P E1_VMPC_LATENCY_US=100000 sh /mnt/sdcard/e1-linux/e1web/vmpcctl.sh start"
adb -s 9bf85236432e9459 shell 'sleep 45; grep -E "alsa:|METRIC" /tmp/e1-vmpc-probe/vmpc.log | tail -3'
adb -s 9bf85236432e9459 shell "$P sh /mnt/sdcard/e1-linux/e1web/vmpcctl.sh stop"
adb -s 9bf85236432e9459 shell 'rm -rf /tmp/e1-vmpc-probe /tmp/e1-vmpc-probe-midi.fifo /tmp/e1-vmpc-probe-ctl.fifo'
```

本轮在 144 上做过的离线参数验证（桩程序，**不是**真机）：

```sh
mkdir -p /tmp/vmpc-argcheck/{bin,docs,state}
# 桩：printf '%s\n' "$@" > /tmp/vmpc-argcheck/argv; sleep 20   →  /tmp/vmpc-argcheck/bin/vmpc-headless
env E1_VMPC_BIN=/tmp/vmpc-argcheck/bin/vmpc-headless E1_VMPC_DATA=/tmp/vmpc-argcheck/docs \
    E1_VMPC_STATE=/tmp/vmpc-argcheck/state sh e1web/vmpcctl.sh start
grep alsa-latency /tmp/vmpc-argcheck/argv      # 默认 → --alsa-latency-us=100000
# E1_VMPC_LATENCY_US=250000 → 250000 ；E1_VMPC_LATENCY_US=12x → 回落 100000
```

启动器闲置阈值的临时缩短（真机调试用，**不动文件**）：

```sh
# 设备侧以 E1_LAUNCHER_IDLE=<秒> 启动一次启动器实例即可（run.sh:54-55 读该变量）
# 判定：/tmp/e1launcher.log 出现 "qml: idle <N>s reached: returning to native"
```

### 14.10 已验证 / 未验证（13:30 事实版）

**已验证（真机命令与输出，见 14.11）**

- 设备端 ALSA 按 100 ms 协商成功：`alsa: device=hw:0,0 buffer=4410 frames (100.00 ms) period=882 frames (20.00 ms)`，`rate=44100 frames=512`。
- 部署链路：设备备份 → 推送 → `chmod 755` → 设备侧 `sh -n` rc=0 → 设备 md5 与工作区 md5 完全一致（`e97ecb5e7a7ad4f8b9a074f3d8ac45af`）。
- 经 inetd API 的 stop/start 生效，`GET /api/vmpc` 回 `running:true pid=20704 error:""`，marker 门控能扫到引擎、`/proc/<pid>/fd` 显示独占 `/dev/snd/pcmC0D0p`。
- 120 s 静默运行内全部 METRIC 行 `xruns=0 werr=0`；50 ms 对照段（20 s）同样 `xruns=0`。
- 设备启动器闲置阈值仍是 **300 s**（`/userdata/system/launcher/run.sh:69`），未被本次改动触碰；未重启设备、未动系统服务。
- 144 仓库侧：`sh -n e1web/vmpcctl.sh` rc=0，ASCII/LF/755，`git status` 只有预期的 `M docs/handoff.md`、`M e1web/vmpcctl.sh`。

**已验证（主机侧，非真机）**

- 08:55 桩测三种取值（100000 默认 / 250000 覆盖 / 非法回落）；该桩针对已作废的 189 行版，仅作历史留痕。
- 开机 hook 与闲置逻辑的**代码事实**（14.3/14.4 的行号）。

**未验证 / 待办**

- 100 ms 下的 **32 音压力**（`--stress`）与真人连打听感：本轮只跑了 `noteOns=0 active=0` 的静默段。
- 闲置回原生时 vmpc 是否继续占用声卡（P3 缺口，仍未处理，仍未改 `hook/SogouE1`）。
- `POST /api/vmpc` 的 start 回包为何不结束（疑 `cap_log_loop` 子 shell 继承 CGI 管道 fd，14.11 现场已记录），以及启动器按钮在真机上的实际等待表现。
- 144 之外的 `api.sh` / 启动器 drift 何时回写仓库（14.6）。
- padwolf 18091 端到端、VMPC web 控制页、RemoteFM1 离线包：本仓库内**无证据**，状态如 14.5。

### 14.11 P0 真机部署实测（2026-12-09 13:20–13:30，Windows 本机 adb）

**先推翻一条前提**：设备上的 `/mnt/sdcard/e1-linux/e1web/vmpcctl.sh` 不是仓库那份的旧版，而是
**更新的另一条血缘**——282 行 / 11299 B / md5 `7f38d84755edafb56d4691d87a7f80ed` / mtime Dec 8 06:17，
里面已有：独立引擎树 `VMPC_HOME=/mnt/sdcard/e1-linux/vmpc` + 自带 loader 隔离
（`ld-linux-aarch64.so.1 --library-path`，第 63–65、79–80 行）、`--frames=512`（74 行）、
默认 `E1_VMPC_LATENCY_US:-50000`（原 71 行，**不是内置 20 ms**）、`volup/voldown/volume` +
`--gain-file`、以及 `METRICS`/`--quiet-midi`/`trim_file`/`cap_log_loop` 日志封顶。
仓库那份 189 行版把 `BIN` 默认推成 `$SELF_DIR/vmpc-headless`，而设备上
`/mnt/sdcard/e1-linux/e1web/vmpc-headless` 不存在 → **照原计划推会 `die no_server`，vmpc 直接起不来，
并顺带丢掉 volume 控制与日志封顶**。所以 08:55 的 8 行改动作废，改为「设备为基线」的反向同步。
仓库 git 历史只有 180 行的 blob（`99546de7…`），全仓库 `grep E1_VMPC_HOME|E1_VMPC_METRICS|volup` 零命中，
证实这条新线性从未回写仓库。

**执行序与证据**

1. preflight：设备 `9bf85236432e9459 device`；`uname` `Linux rockchip 4.4.143 #7 SMP PREEMPT aarch64`；
   无 `getprop`；`/proc/asound/cards` card0 = `rockchip,rk3308-acodec`（另有 card1 pcm、card2 pdm-mic、
   card7 Loopback）；固件身份 `/usr/bin/SogouE1` md5 `becf023dd30a7e82f9b8e78c104d6129`
   （sha256 前缀 `802e70e60bb8ca4e`）、`/usr/bin/SogouLunch.sh` md5 `6a56054a3b31884a83794f77d852a64f` —— 均未触碰。
2. 非侵入对照（先不改文件，用设备自己的脚本 + env 覆盖 + 隔离 `/tmp/e1-vmpc-probe` 与独立 FIFO）：
   100 ms → `alsa: buffer=4410 frames (100.00 ms) period=882 frames (20.00 ms)`，45 s 内
   `cpu=36.1%→13.3% rss=83.4MB temp=28.2–33.6C xruns=0 werr=0 render_max=4.66ms`，
   blocks 86.2/s（=44100/512，自洽）；50 ms → `buffer=2205 frames (50.00 ms) period=735 frames (16.67 ms)`，
   20 s 内 `xruns=0`。跑完 stop（`released=1`）→ marker 门控扫描无残留 → 删探针目录/FIFO →
   设备 md5 仍是 `7f38d847…`。探针期间唯一遗留是启动器轮询 `status` 时 `mkdir -p` 出的空 `/tmp/e1-vmpc`（既有行为）。
3. 反向同步落盘：设备 282 行版 → 144 `/home/doro/tmp/vmpcctl.device-7f38d847.sh` → 派生
   `vmpcctl.merged-100ms.sh`（`diff` 对基线只 1 行，`sh -n` rc=0）→ 本机加注释校正 →
   写回 `/home/doro/E1-dev/e1web/vmpcctl.sh`（**286 行 / 11619 B / md5 `e97ecb5e7a7ad4f8b9a074f3d8ac45af`**，
   ASCII、LF、755、`sh -n` rc=0；`git diff --numstat` 对该文件 = 122 insertions / 16 deletions
   （因为是整份替换）。
4. 设备部署：`cp -p` → `vmpcctl.sh.bak-20261209-132302`（11299 B，Dec 8 06:17 时间戳保留）→ `adb push` →
   `chmod 755` → 设备侧 `sh -n` rc=0 → **设备 md5 `e97ecb5e7a7ad4f8b9a074f3d8ac45af` 与工作区逐字节一致**。
5. API 重启：POST 只带 `?token=` → **403 `bad_csrf`**（`api.sh:981` 的 `has_csrf` 门，POST 要 `csrf=`，
   GET 才要 `token=`；`api.sh:977-986`）。改 `--post-data="action=stop&csrf=$T"` 后成功。
   start 的 POST 回包不结束，`-T 8` 断开后引擎仍在（pid 20704 由 setsid 起、ppid=1）。
6. 结果：`/tmp/e1-vmpc/vmpc.log` → `vmpc-headless start: … frames=512 rate=44100`、
   `alsa: device=hw:0,0 buffer=4410 frames (100.00 ms) period=882 frames (20.00 ms)`、
   `created midi fifo /tmp/e1-vmpc-midi.fifo`、`created ctl fifo /tmp/e1-vmpc-ctl.fifo`；
   METRIC t=60 s `cpu=12.2% rss=83.4MB temp=31.4C blocks=5174 xruns=0 werr=0 render_max=5.57ms`；
   METRIC t=120 s `cpu=11.1% blocks=10342 xruns=0 werr=0`。`GET /api/vmpc` →
   `{"ok":true,"running":true,"pid":20704,"alsa":"hw:0,0","root":"/mnt/sdcard/e1-linux/vmpc/documents","released":0,"gain":100,"error":"","activity":0}`。
   日志封顶侧：`documents/vmpc.log` 40,057 B（远小于 `LOG_MAX=262144`），`/tmp/e1-vmpc/vmpc.log` 1,023 B，
   `cap_log_loop` 子 shell 在跑（pid 20749）。
7. 闲置：设备 `/userdata/system/launcher/run.sh:69` `IDLE=${E1_LAUNCHER_IDLE:-300}`、
   `qml/main.qml:43` `idleLimit` 兜底 300 —— **300 s 不变**，与本次改动无关。

**顺带挖到的一个既有缺陷（未修，需单独决定）**：`vmpcctl.sh:201` 的
`cap_log_loop "$p" </dev/null >/dev/null 2>&1 &` 是 `vmpcctl.sh` 的子 shell，只重定向了 0/1/2，
**fd 11/12 仍指向 CGI 的管道**（`ls -l /proc/20749/fd` 实证 `pipe:[51906]`）。于是 api.sh 里
`vout=$(sh "$BASE/vmpcctl.sh" start)` 永远等不到 EOF，`POST /api/vmpc` 的挂断行为取决于客户端超时——
启动器那个「启动 VMPC」按钮大概率会等到自己超时才刷新。修法候选（都属设备侧第二处改动，未经用户口径不动）：
用 `setsid` 另起一个干净进程跑封顶循环，或 `cap_log_loop "$p" 11>&- 12>&-` 之类显式关继承 fd，
或改 api.sh 用 `-T` + 事后 GET 判定。

**回滚（一条命令）**：

```sh
adb -s 9bf85236432e9459 shell 'cp -p /mnt/sdcard/e1-linux/e1web/vmpcctl.sh.bak-20261209-132302 /mnt/sdcard/e1-linux/e1web/vmpcctl.sh; md5sum /mnt/sdcard/e1-linux/e1web/vmpcctl.sh'
# 期望回到 7f38d84755edafb56d4691d87a7f80ed，然后按 14.9 第 4 步用 csrf POST 重启 vmpc
```

---

## 2026-12-09 15:00–15:45 · padwolf 页面精简 / 启动器 Padwolf 按钮 / idle 口径修正（真机已验）

未 commit、未 push、未重启设备、未改系统服务。两次安装各自留了备份：
`/userdata/e1-install-backup/20261209-152328`（首次 15 件）、
`/userdata/e1-install-backup/20261209-153456`（只改 api.sh 的第二次）。
仓库 ↔ 设备 md5 一致：`main.qml e343f039…`、`HomePage.qml 5a22d62b…`、
`api.sh 4e7c0a44…`、`padwolfweb.sh ba787ba3…`、`vmpcweb.sh a9eabcf5…`。

### 1. padwolf 页面精简（按范围修正：保留 "Keep going"）

核实事实：**之前未实施**。`.144:/home/doro/padwolf_work/` 只有原始镜像 + `prepare.py`，
设备 `/mnt/sdcard/padwolf/index.html` 仍是 157,478 B 的原版，也没有任何裁剪记录。

改法三层（全程离线，不依赖构建机）：SSR HTML 从 "Why Padwolf" 起截到页尾；RSC flight
里这些区块对应的 `T<hex>,` 行就地中和（`self.__next.f.push` 的分帧结构不破）；再注入一段
运行时 guard（script + CSS，`var BAN = ["Why Padwolf","Want to make beats on your phone",
"Frequently Asked Questions"]`），防客户端 hydration 把区块画回来。

最终保留顺序：标题/H1 区 → **Keep going**（含 `/808-drum-machine/` 链接与其依赖脚本、样式）
→ 注入的 guard。被删的是 "Why Padwolf" 整段及其之后除 Keep going 以外的内容，以及只有这些
段落才引用的链接/脚本/模块/图片。

验证：`GET http://192.168.2.194:18091/` → 200、134,372 B（−23,106 B / −14.7%），
`__next.__PAGE__.txt` 8,185 B（−5,256 B）；app 区逐字节与原版相同（16 pad、状态行、
导出/上传、紧凑布局都在）；渲染 DOM 只剩 H1 + Keep going、footerCount=0；61 个资源请求
零 4xx/5xx，逐个候选 URL 均 200，Keep going 的链接不是死链。整份 HTML 里 "Why Padwolf"
只剩 guard 数组里那 1 处字符串（非渲染内容）。

复核（同日 15:50，直接与设备自己的裁剪前备份对比）：备份在
`/mnt/sdcard/padwolf/pre-trim-backup-20261209-150019/`（`index.html` 157,478 B、
`__next.__PAGE__.txt` 13,441 B），上面两个差值就是相对它算的。CSS 侧零改动：三份
`<style>` 前后字节数完全相同（613 + 14,235 + 67,893 = 82,741 B），`@media` 71 次、
`grid-template-columns` 1 次、"compact" 12 次都不变 —— 320 px 紧凑布局、16 pad 网格、
状态行、导出/上传是原样保留。真正少掉的只有页尾 `<footer>`（1→0）、被删段落里的营销
文案（"16 pad" 提及 18→12、"Export" 4→2）与 flight 里中和掉的行（内联脚本
43,135 → 40,213 B；块数 29 → 30 是新增的那段 guard）。

### 2. 启动器 Padwolf 按钮

- `launcher/qml/pages/HomePage.qml`：第四行 y=226（296×52，与 drum/vmpc/shuffle 同几何），
  名称左、状态+端口右（`padwolfRight`，端口固定显示 `:18091`，不显示 IP），
  `border.color` 在运行中/启动中/停止中时高亮 `#2e5d43`，交互走同一个 `TapArea`
  （`onActivity`/`onContact`/`onTapped`）。位置在 ShuffleDrummer 之下、底边 278 < 320。
- `launcher/qml/main.qml`：`padwolfRunning/Busy/Getting/Err/Port` +
  `padwolfLabel/padwolfColor/padwolfAddr/padwolfGet/padwolfToggle`，首页切回与 8 s 轮询里
  各刷一次；`onPadwolfClicked: { win.resetIdle(); win.padwolfToggle() }`。
- `e1web/api.sh`：`/api/padwolf` 门（GET 要 token、POST 要 csrf、其它 405）+ 处理器
  （`sh e1-padwolfctl.sh start|stop` 后**总是**重新读 `status` 再回 JSON）。

**真机挖到并修掉的缺陷**：`e1-padwolfctl.sh status` 把所有键印在**一行**
（`running=1 pid=N port=18091 user=root root=… state=…`），而处理器的 `pget` 用
`sed "s/^key=//p"` 按行首匹配 —— 于是 `running` 取到的是 `1 pid=4127 port=…` 整串、
永远 ≠ `1`，其它键全为空。表现就是：**按钮永远显示"未启动"，第二次点击又会发一次
start**。修法：`pget` 先 `tr ' \n' '\n\n'` 拆 token 再匹配，并给两处 ctl 调用补
`</dev/null`（CGI 的 stdin 是那条 socket，不能让子进程读走）。

按钮↔实况各验一次（`/tmp/e1-input-check --swipe 160 252 162 252 200`，2 px 位移躲过
TapArea 的 10 px 位移否决；0 位移的假 swipe 不会产生 clicked，这是之前点不动的原因）：

- 运行中(pid 4127) → 点一次 → `running=0`、18091 无监听、api `running:false`；
- 停止 → 再点一次 → `running=1 pid=31982`、18091 监听、页面 200、api `running:true`。
- 布局/翻页未破：注入的 2 px 点击没有触发任何 `[nav]`，右滑进工具页仍正常
  （`[nav] page=1 offset=0` / `page=0 offset=320`）。
- 设备本机 QML 套件（真字体、`/userdata/system/launcher`）：
  `Totals: 22 passed, 0 failed` + `QML_SUITE_OK`，含新增 `test_home_padwolf_row`；
  在 .144 桌面上失败的两条字体度量用例（`test_tools_ftp_address_fits`、
  `test_two_line_rows_do_not_overflow`）在设备上通过。

### 3. idle 回原生口径

口径（写进代码注释）：`max(lastTouch, lastNet) + IDLE` 到期才回原生，`lastNet` 取的是
api.sh 回包里的 `activity` 字段，即四个"用户主动操作"源的**最新时刻**：

1. `/tmp/e1-activity` —— api.sh 只对**非 loopback** 对端盖章（socket inode →
   /proc/net/tcp{,6} 查对端，`0100007F` 直接丢弃）；
2. `/tmp/e1-act-padwolf` —— padwolfweb.sh 只在 `POST /e1/*`、`GET /e1/export`、
   `GET|HEAD /|/index.html|/exports/` 时盖章，`/e1/status`、`/e1/log` 一律不盖；
3. `/tmp/e1-act-vmpc` —— vmpcweb.sh 只在 `/control` 的 action ∉ {status,detail} 与
   `GET /` 时盖章，页面每 1.5 s 的 `/detail` 轮询不盖；
4. `/tmp/e1-drum-state.json` 的 mtime（drumd 的 hit/activate/params 落盘点），
   并对时钟漂移做钳制（未来时刻不计入）。

`noteNet()` 单调（只增不减），轮询再多也不会把 `activity` 推到"现在"，所以不会被
状态轮询永久续命；同时 idle 的 1 s 计时器逻辑未动，闲置仍会触发。

真机证据（一次性实例 `E1_LAUNCHER_RT=/tmp/e1idle-test E1_LAUNCHER_IDLE=20`，与屏上实例共存；
第二块 UI 拿不到 DRM master，故用一个只在 /tmp 的 run.sh 副本经 `E1_SKIP_DRM=1` 跳过那条
断言，被测的 main.qml/api.sh/两个 CGI 都是已部署原件；副本已删）：

- 只轮询：`idle 8s reached … (touch=1796802002 net=0 now=1796802010)` → `[exit] native
  reason=idle` → `qmlscene pid=2841 exit=42`，42 号契约生效、`/tmp/e1idle-test` 自清；
  期间屏上实例每 8 s 一轮（6 条 loopback 请求）却完全没有给它"续命"。
- 聚合值冻结：连着两次 loopback 读 `activity` 都是 1796801747（age 209→215），
  一次 LAN 打开 padwolf 页 → 1796801956，一次 LAN 打开 vmpc 页 → 1796801958。
  四个源各自独立可归因，`/tmp/e1-drum-state.json` 空闲 11 s mtime 不变（14:44）——
  证明 drumd 静默时不喂计时器。
- 持续操作 > 阈值：padwolf 页连续 12 次 LAN 访问（1796802132→1796802182，50 s = 2.5×阈值），
  实例始终存活、日志无 idle 行。
- 停止操作 → 正常回原生：`idle 20s reached … (net=1796802174 now=1796802194)` → `exit=42`。
  注意 `net` 比最后一次真实操作旧 8 s —— 计时器读的是"最近一次轮询送达的 activity"，
  所以回原生最多比 `最后操作 + IDLE` 早一个轮询周期（≤8 s；IDLE=300 时占比 2.7%）。
- 回原生是否会误停项目：`/userdata/system/SogouE1` 的 `stop_web_audio()` 未改动，只调
  `control.sh stop` + `stop-drum.sh`（只杀 drumd 与 BLE 桥），两者都不提 padwolf/vmpc ——
  改前改后 padwolf 的 18091 与 vmpc 都不会被原生回退停掉。**改前**的问题是：padwolf/vmpc
  页面上忙碌、启动器却只看到 loopback 轮询，300 s 后照样回原生并把 drumd 桥拆掉；
  **改后**这些真实操作会把计时器按住，只有真的没人动了才回退。

### 仍待现场确认

1. 320×320 实屏外观（`/dev/fb0` 在 DRM 输出下全零，远程截不了图）：Padwolf 行的
   状态/端口两行是否顺眼，是否与 ShuffleDrummer 行视觉一致。
2. padwolf 实际出声、MIDI/BLE 配对、导出落盘（页面/接口都通，声音需人耳）。
3. `https://feedback.padwolf.app/` 头部外链按原样保留（外部依赖，未删）。
4. payload 元数据里仍留 FAQPage JSON-LD（不影响渲染，删它要动 flight 结构）。
5. 仓库与设备存在漂移：`vmpcAddr()` 设备返回 `:18097`，而仓库用例原本期望 `hw:0,0`，
   已把用例改成设备行为；`vmpcweb.sh` 在本次之前仓库里没有副本。

## 2026-12-10 08:20 · 闲置回原生后蓝牙"被关闭"：根因是原生侧重开射频无重试，启动器加交接自愈守卫（真机已验）

**现象**：用户反馈启动器闲置 300 s 自动转入原生系统后蓝牙被关闭，要求蓝牙一直保持开启。

### 排查事实（逐条，都带出处）

1. **启动器侧没有任何关蓝牙的动作**。闲置退出链是：`qml: [exit] native reason=idle`
   → qmlscene 退 42 → hook `/userdata/system/SogouE1`（3008 B，md5
   `12c17f058e879894901584b1f56e0318`，本次未改）写 `/tmp/e1launcher.session-native`
   并执行 `stop_web_audio()` —— 该函数只在 `/tmp/e1-cmd.fifo` 或 `/tmp/e1-drum.cmd`
   存在时调 `control.sh stop` + `stop-drum.sh`，全文件零条蓝牙语句（无 rfkill、无
   `svc bluetooth disable`、无 kill bluetoothd）。`run.sh` 的 `cleanup_ui` 只杀自己的
   qmlscene 与 keep-alive 子 shell，然后 `rm -rf $RT`。`bt-up.sh`（md5
   `4663e9694c6cb2eaf435ec019f38d10c`）、`e1-ble-midi-bridge.sh`（cleanup 只杀自己的
   BT_PID/TEE_PID/AWK_PID/READER_PID，不 `power off`）、`api.sh`、`poweroff.sh` 全部
   审过，都是"只起不停"。
2. **关蓝牙的是原生应用自己的重开流程**。`/usr/lib/libDeviceIo.so` 里有
   `rk_bt_init` / `rk_bt_deinit` / `rk_bt_control` / `led_bt_close`，内嵌命令串可见：
   `echo 0 > /sys/class/rfkill/rfkill0/state` + `usleep 10000`（10 ms）、
   `cat /usr/bin/bt_init.sh | grep rtk_hciattach`（一次 attach，无重试）、
   `/usr/libexec/bluetooth/bluetoothd -C -n -d -E &`、`hciconfig hci0 up/down/piscan/
   noscan/class`、`bluealsa --profile=a2dp-source`；开蓝牙前会先杀掉在跑的
   bluetoothd/attach。真机日志印证：我们的 attach 在交接那一刻打出
   `signal term.` / `Restore TTY line discipline`。
3. **设备实测的两次量级**：
   - 正常交接：每次都有约 7–14 s 的 `hci0=no bd=none` 窗口（1 Hz 采样
     `/tmp/e1-btsample2.log`）——活着的 BLE MIDI 链在这个窗口必然掉。
   - 故障注入（不放守卫）：原生应用接管后再手工 `rfkill0=0/1` 把控制器打残，连续
     12 次采样（78 s）全是 `hci0=no attach=none bd=8424`，原生应用**从不补救**，
     适配器和 `bd_addr` 就此永久缺失。 vendor 脚本（`SogouInitBT.sh`、`bt_init.sh`、
     `bt_realtek_start`、`bt_load_rtk_firmware`）都是 2 s 的 rfkill 周期，而编译进去
     的路径只有 10 ms——控制器留在 1.5 Mbaud 上、掉电只有 10 ms，就容易出现
     `OP_H5_SYNC Transmission timeout` → `open bt server error: rtk_hciattach failed!`
     （无重试，终态）。
4. `dumpsys bluetooth_manager` 在本平台不存在（Android 专用）。等价证据改用
   `/sys/class/rfkill/*`、`/sys/class/bluetooth`、`hciconfig -a`、
   `bluetoothctl show/devices/info`、`ps`、`/tmp/e1launcher.log`、`/userdata/log/e1.log`。

### 改动（只一个文件，不动厂商路径、不装服务、不改系统服务）

`launcher/run.sh`（设备 `/userdata/system/launcher/run.sh`，md5
`32d86164da5443d499cb861dc1850e79` 14990 B → `128ca11cb13801633d577f0fe35f8ddf` 17002 B）：

- 新增 `bt_handover_guard()`（70–83 行）：交接后 +20 s、+40 s 各跑一次已安装的
  幂等 `bt-up.sh`，`setsid` 脱离、自带轮数上限、子进程自行退出。可用
  `E1_SKIP_BT_GUARD=1` 关闭，`$WEB/bt-up.sh` 不在就直接返回。
- `cleanup_ui` 里在 `rm -rf "$RT"` 之前加 `[ "${UI_UP:-0}" = 1 ] && bt_handover_guard`
  （100 行），用 `UI_UP` 门控：退出 75 的并发拒绝实例、从未拿到过屏幕的 QA 实例都
  不会去动现网蓝牙栈。
- 启动 UI 后置 `UI_UP=1`（363 行）。`IDLE=${E1_LAUNCHER_IDLE:-300}`（109 行）未动。

### 部署与验证

部署：`.144` 上 `launcher/install/stage.sh` 打 stage → 设备上
`sh install.sh /tmp/e1-stage`，两次都 `INSTALL_OK`、`payload=ok files=15`、
`key_strings=ok`（含 `check_key .../run.sh ensure_bt`），安装器备份
`/userdata/e1-install-backup/20261210-080539`、`20261210-080955`。改动前的原始副本另存在
`/userdata/bt-fix-backup-20261210/{run.sh,SogouE1.hook}`（故意放在安装器 prune 路径之外，
已复核未被删除）。仓库未 commit、未 push；设备未重启。

真机验证（临时 `E1_LAUNCHER_IDLE=25` 复现，测后恢复 300）：

- 交接日志：`qml: [exit] native reason=idle page=0` → `qmlscene pid=… exit=42` →
  `[hook] user requested native` → `[bt] handover guard round=1 hci0=1` →
  `round=2 hci0=1`；新 attach pid 13950、bluetoothd 13794、`Powered: yes`、
  SMC-PAD 仍 `Paired: yes Trusted: yes`。
- 空转安全性：栈健康时手工 `sh bt-up.sh` 3 s 返回 rc=0，
  `attach_before=13950 attach_after=13950`、`bd_before=13794 bd_after=13794`（不杀不重启）。
- 无回归：`/tmp/e1launcher/token.js` 仍是 `var IDLE = 300;`，`wlan0`
  `inet addr:192.168.2.194`，`/api/status` 正常应答，无残留进程，声卡互斥与网络逻辑
  代码零改动，`diff` 备份与现网文件只有上述三处。

### 遗留风险

1. 厂商那次 10 ms rfkill 微周期 + 单次 attach 仍在，交接瞬间约 7–14 s 内**已连接**的
   BLE MIDI 仍会掉——不改厂商二进制无法物理避免；保证的是适配器与服务恢复、配对保留，
   手柄重连即可用。
2. 守卫只覆盖交接后 40 s（两轮）。若原生 UI 被人为关掉蓝牙，超出窗口就不会再被拉起。
3. 若原生侧后续把蓝牙做成"必须关"，守卫会在窗口内又把它开回来（预期行为，但需知晓）。
4. 带 SMC-PAD 通电状态下的现场重连仍待人工确认一次。

## 2026-12-10 · 外部风险清单落地：P0-2 / P1-1 / P1-2 / P1-4 / P1-5 + 设备↔仓库漂移清零

外部那份 12 项风险清单先逐条核实（属实 / 部分属实 / 不成立，含文件与行号），再按结论修复。
本节只记这一批；每项的完整理由在对应 commit message 里。

| 项 | 结论 | 落点 | commit |
| --- | --- | --- | --- |
| P0-2 /tmp 无界日志 | 属实（实测 ble-midi-bridge.log 30 MB） | 统一 `LOG_MAX/LOG_KEEP` 就地截断 + `e1web/logcap.sh` 进程绑定看门狗 | `f69d3c1` |
| P1-1 here-doc 未加引号 | 部分属实（无实际注入，`set -eu` 下 `$` 会让请求直接死） | 模板加引号 + 动态行改 `printf`；静态门 `HereDocHygieneTests` | `532c3e9` |
| P1-2 硬编码 event0/1/3、ttyS4 | 属实（节点号=注册顺序，不是身份） | 按 `/proc/bus/input/devices` 的 EV_ABS/EV_KEY 探测，保留原通道回退、探测结果打日志、探测不到退 42 走原生 | `ca197e0` |
| P1-4 70 s deadline 对不上 | 部分属实（70 s 只管 `/api/cmd` 的入队，启动器等的是 `/api/launch`，75 s 只是把按钮变成假死） | `E1_CMD_DEADLINE` 默认 10 夹 1–15、`E1_LAN_IP_WAIT` 默认 8 夹 1–12、QML `x.timeout` 20 s、超时按 `busy` 显示"引擎忙" | `3319d1c` |
| P1-4 附带发现 | 属实且更严重：`/api/cmd` 在 FIFO 不存在时把命令**写成普通文件**并回 200 ok | 写前 `[ -p "$CMD_FIFO" ]`，否则 503 `engine_not_running/cmd_fifo_missing` | `ee92382` |
| P1-5 无前置限幅 | 属实（`vol 110 × vel 127` 叠加即撞 ±32767 硬削顶） | drumd 软膝 + 可选前置增益，见下 | 本次 |
| 设备↔仓库漂移 | 属实：9 处不一致 + e1-lite 整棵树不在矩阵里 | 设备版回写（`946dbad`）+ 矩阵补全（`59b9200`）+ stager 按源路径命名（`546ac63`） | 三个 |
| P2-4 零 tag / main 无 upstream | 属实 | 已收：首个 annotated tag `deploy-2026-12-10`（tag 对象 `86f065c` → commit `8663805`）+ `git branch --set-upstream-to=origin/main main`，`git status -sb` 现为 `## main...origin/main` | 本轮 |
| P2-1 `config.ini` | 属实（来源与用途无说明） | 归档为 `archive/rockchip/rkdevtool-rk3288.ini`，`archive/README.md` 说明它是 RKDevTool 的 RK3288 打包参数文件、无任何引用方 | `82e4115` `eed4910` |
| P2-2 缺构建配方 | 属实，且本轮当场复现了后果 | `tools/build-all.sh`（五个目标 + 产物门 + sysroot 门）+ `tools/Dockerfile` + 内置 `third_party/qrcodegen` | `6c0450a` `eed4910` |
| P2-3 e1rs 线程栈 2 MB | 属实（`MAX_CONN=64` × 2 MB 虚拟栈） | `util.rs` 里 `Builder::stack_size(256 KiB)` 包住三处 spawn 点；板上门禁 `P23_PROBE_PASS`（栈形区域 8388608 → 1048576 B，残留 2 MB 区已证明是 glibc arena 预留而非栈） | `26a48ff` |
| P2-5 守卫只覆盖 40 s | 属实（上面 §遗留风险 第 2 条） | 守卫窗口不再写死两轮：前 2 轮无条件，之后只在 `hci0` 缺失时修复，上限 `E1_BT_GUARD_ROUNDS × E1_BT_GUARD_GAP`（默认 9 × 20 s）；适配器一出现即收窗，不剥夺原生主动关蓝牙的权利 | `99da14a` |

### P1-5：drumd 输出软限幅（不改现有音量语义）

事实来源：`drum/drumd.c` 的混音是 `gl * vel * vol / (127*127)` 逐声部累加进 `int32_t mix[]`，
然后一次性 `> 32767 / < -32768` 硬夹。默认 `vol=110` 时单发满刻度采样到 28349（不削），
两发同时到就 56698 → 直接削顶。上面 §13 的真机 BLE 采样里 `peak` 多次到 28xxx–32768，
即这条路径确实在被使用。

改法（保持"只在真撞天花板时才动手"）：

- 软膝是有理曲线 `knee + span*ex/(ex+span)`，`span = 32767 - knee`、`ex = |m| - knee`。
  膝点处斜率正好 1（值与导数都连续），渐近 32767 且取不到，所以**任何输入都不会产出削顶样本**。
  无前视、无状态、无泵感；`knee=100%` 时 `span=0` → 退化为原来的硬夹，这是"限幅关闭"角。
- **链接立体声**：按同一对里较响的那一路算缩放系数，两路同比例缩。分通道各削会把硬 pan 的
  击点往中间拉，听起来像鼓组在左右漂。
- 前置增益 `trim_pct` 默认 100（整数乘 100 再除 100 是恒等，所以默认路径逐样本不变）。
  增益作用在**求和之后**：与逐声部线性缩放等价，但避免 `gl*vel*vol*trim` 溢出 int32。
- 默认膝 **95% = 31128**，不是审美选择：默认 `vol=110` 下单发最高 28349，膝在 86% 以下就会
  开始动那些老引擎根本没削的样本，等于偷偷改了音量。这条约束写成断言
  （`tests/test_drumd_units.c` 的 `knee > DRUM_CEIL*110/127` + 单发恒等 + 双发更响且不削），
  改默认值必须先过测试。
- 旋钮：环境变量 `E1_DRUM_KNEE` / `E1_DRUM_TRIM`（`env_pct()` 只收纯数字，空值/垃圾回落默认，
  不会变成 `atoi` 的 0），FIFO 命令 `knee <0-100>` / `trim <50-150>` 可在线调（`start-drum.sh`
  是子 shell `exec`，所以 `E1_DRUM_KNEE=88 sh start-drum.sh` 直接生效，无需改脚本）。
- 状态 JSON 新增 `peak_in`（限幅前的真实需求）、`shaped`（被处理的样本对数，每块 ≤256）、
  `knee`、`trim`；`peak` 语义不变仍是输出峰值，`drum.html` 目前不读这些字段，向后兼容。

真机验证（`--device null`，不占声卡；`E1_ACTIVITY_FILE` 指向临时文件，避免顺手延长闲置续命）：

```
startup_log=drumd: device=null kit=r808 base=/mnt/sdcard/e1-linux/drum knee=95% (31128) trim=100%
vol110  peak=25288 peak_in=25288 shaped=0      ← 默认音量单发：逐样本不变
single  peak=29197 peak_in=29197 shaped=0      ← vol 127 单发：仍在膝下，不处理
burst   peak=32762 peak_in=660081 shaped=80412 ← 24 发叠加：需求≈满量程 20 倍，输出未碰顶
off     peak=32767 peak_in=687040 shaped=81045 knee=32767  ← knee 100 精确复现老硬夹
trim50  peak=32634 peak_in=343520 shaped=77525 trim=50     ← 前置增益把需求正好减半
trim_after_garbage=50                                      ← `trim abc` 被拒，不回落 0
```

离线门：`sh tests/run-drumd-units.sh` 主机端 **1924 checks, 0 failures**（ASan 开），
基线 46 checks 的其余分组无退化；`tests/test_e1web.py` 129 项、输入探测套件三 awk 实现全过。

部署：设备 `/mnt/sdcard/e1-linux/drum/drumd` 93008 B md5 `af07ba3346463669b7ec23f1f4c52cb5`
→ 93056 B md5 `b9bcaf34f43c806b722e8ee480b4766b`（+48 B）。先 `adb pull` 原二进制并经
md5 对拍确认字节一致，归档在 `.144:/home/doro/tmp/e1-p15/prev-from-device/`；新文件先落
`drumd.new` 校验 md5 再 `mv -f`，全程未重启、未停原生应用（`pidof drumd` 测试前后都为空）。
验证脚本与它在 `/tmp` 留下的 FIFO/state/log 已全部删除（`leftovers=0`）。

### 构建链回归（P2-2 的直接证据）

按 handoff §12 记录的配方交叉编译 drumd 时**链接失败**：

```
undefined reference to `__isoc23_strtol'   （以及 __isoc23_sscanf）
```

原因不是源码：`.144` 的 `aarch64-linux-gnu-gcc` 已升到 15.2 / glibc 2.41 头文件，而
`features.h` 在 `_GNU_SOURCE` 下顺带定义了 `_ISOC23_SOURCE`，于是 `stdlib.h/stdio.h` 把
`strtol`/`sscanf` 重定向到 C23 变体——设备那份 glibc 2.26 没有这些符号。`-std=gnu11` 无效，
因为重定向看的是特性宏而不是 `__STDC_VERSION__`。同一份源码在 12 月初的旧包下能连。

落 `tools/shim_isoc23.c`（沿用 `/home/doro/vmpc-spike/shim.c` 里已经验证过的做法）把
`__isoc23_*` 绑回 2.26 的原函数。C23 变体只多认 `0b` 前缀和 `%b` 转换，本项目解析的
数字全部来自自家语法（pad 号、velocity、`vol 0-127`、`note:N`/`cc:N`、端口、`/proc/net/tcp`
十六进制），没有二进制字面量，所以转发生效是等价的——理由与失效条件写在文件头。
产物 `NEEDED = libasound/libpthread/libc`、符号版本上限 `GLIBC_2.17`、`__stack_chk` 引用 0，
与 §12 记录的依赖画像一致。

12-10 补充：`tools/build-all.sh` 已经不需要这个 shim。它直接按住 `__isoc23_*` 的成因
（头文件版本）——`-nostdinc` 加显式 include 顺序，把 Xenial 2.24 的头排在 Debian 交叉树的
2.4x 头之前（`gcc` 搜头时 `/usr/aarch64-linux-gnu/include` 优先于 `--sysroot`，这是那批
"连得上却跑不起来"的二进制的真正来源），并用编译期数组断言证明头文件版本落在 2.20–2.26。
shim 仍留在 `tools/`，只作为"必须使用宿主头文件"时的兜底。

### 这批的验证缺口（如实）

1. **真声卡路径本轮没跑**：只验了 `--device null` 与 `hw:7,0`（loopback 固定 48 kHz，
   `snd_pcm_set_params` 按 44100 拒绝——老二进制同样拒绝，不是回归）。限幅在
   `snd_pcm_writei` 之前，与具体 PCM 无关，但"接真卡出声后听感音量不变"仍待下次引擎真跑时确认。
2. 新二进制的 A/B 只做到"同一份 PCM 参数下 shaped=0 即逐样本恒等"，没有对老二进制做
   渲染结果逐字节比对（无输出抓取通路）。
3. 闲置回原生链路本轮未重跑：本批只换 drumd 二进制，`run.sh`/`SogouE1` hook 未动；
   端口与蓝牙现网复核为 `18080=1 18097=2 18091=0 18090=0`、`hci0 UP RUNNING PSCAN`、
   `SogouE1 pid 14757` 仍在前台。
   **更正（12-10 复核）**：上一句原写作"18091 需要起 e1rs 才有监听"，不成立。
   18091 是 padwolf 的端口，监听者是 `/mnt/sdcard/padwolf/e1-padwolfctl.sh` 起的进程，
   与 e1rs 无关；e1rs 只有一个实例族，`shufflectl.sh` 用 18090、`readerctl.sh` 用 18095
   （`proc_is_shuffle` 正是靠 `E1RS_BIND=0.0.0.0:18090` 区分两者，互不误杀）。

### 收尾：deploy tag、upstream、统一推送（12-10）

- deploy tag：`deploy-2026-12-10`，仓库首个 tag（annotated）。tag 对象
  `86f065cc485753d1fcf7e126210d04f54e541660` → commit
  `866380546c542f0a14f968c0607dc96ace6b1d1e`。打 tag 前的真机门禁全部为绿：
  设备↔仓库 `aligned=53 drift=0 total=53`、守卫套件 24 tests OK、QML 套件
  `Totals: 22 passed, 0 failed` + `QML_SUITE_OK`、蓝牙 `Powered: yes` 且 `hci0 UP RUNNING`、
  `18080`/`18097` 在听、引擎全停、`/tmp` 回落到 364 KB（P0-2 上限生效）。
- upstream：`main` 已 `--set-upstream-to=origin/main`。此前 §14.6 记的「该分支没有配置
  upstream」从本节起失效（那段是 12-07 的历史快照，不回改）。
- 推送：`git push origin main` 与 `git push origin refs/tags/deploy-2026-12-10` 各一次成功；
  `git ls-remote origin` 复核 `refs/heads/main` = `866380546c...`，与本地一致，无未推送残留。
- 本批 18 个 commit（旧 → 新）：`946dbad f69d3c1 43a64b8 532c3e9 59b9200 ca197e0 3319d1c
  ee92382 546ac63 04d6e0a 99da14a 4141df5 3b0ab96 26a48ff 6c0450a 82e4115 eed4910 8663805`。
- 推送路径的履历：`.144` 的 gost（`127.0.0.1:10800`，chain 节点是 `virtual/direct`，
  其实就是本机直连）对 `github.com` 的 CONNECT 会闪断：本轮 `git fetch` 连续三次
  `CONNECT tunnel failed, response 503`，隔几分钟同一条命令一次即过。所以 fetch/push
  报 503 先按瞬时故障重试，不要去动代理配置。
- 不在 `targets.conf` 管辖内的两个二进制（口径如下，不算漂移）：
  设备 `drumd` = `b9bcaf34f43c806b722e8ee480b4766b`（93,056 B，12-10 14:07 部署，本批真机验证的就是它），
  配方重建产物去符号后 = `6320b25006a04c1346ab4a99ab829ae1`（93,096 B）——两者差 40 B，BuildID 互不相同，
  但 `knee=3 shaped=1 trim=3 pre_gain=0 headroom=0` 的字符串计数逐项相等，即**同一个 P1-5 软限幅构建**，
  差别只是两次编译产物不同源；设备 `e1rs` = `86918e01544d2d2d19dd3091bca22fdd`，与配方重建产物
  逐字节相同，这是工具链锁定正确的目前最强证据。

## 2026-12-10 · 接手审查修复（commit 0d4d6e1）

本轮为“只审查后修复”的接手工作，未访问设备、未改启动链、未改系统服务。权威状态仍以本节及
`docs/control-contract.md` 为准；`README.md` 已同步为当前“多引擎 + 板载 launcher”事实。

| 项 | 结论与落点 |
| --- | --- |
| e1rs 票据锁 | `ticket.rs` 用 owner nonce + `create_new` 发布所有权，Drop 时只删自己的锁；新增并发 mint/consume 单测 |
| e1rs 票据跳转 | `main.rs` 限定 48 hex 票据码、固定跳转 `/`；旧 token 入口走 `safe_redirect`，header 写入过滤 CRLF/NUL |
| HTTP 解析 | `http.rs` 请求行/header 行有界读取，静态 200/206 统一补 `X-E1-Status`/`X-E1-Contract` |
| 连接与线程 | `main.rs` 用 CAS 原子保留连接名额，`util::try_spawn` 失败时降级不 abort |
| 命令 FIFO | `midi.rs` 校验 FIFO 类型、单行 <200 B，命令统一规范化为一行 |
| launcher | `run.sh` 用 `mktemp` 替代可预测 `/tmp/.e1trim.$$`，日志路径拒绝 symlink |
| 安装器 | `install.sh` 用 `noclobber` 发布锁 pid，空 owner 不再被误判为可抢占 |
| QML | 只有明确解析为 `no_lan_ip` 的 503 才自动重试，空/坏 503 一律显示错误 |
| drumd | `kit_name` 写入纳入 `slock` |
| 构建 | 删除孤立命令 `n`；静态和动态产物都过 `gate_non_pie` |

验证：Rust 12/12、Python 131（1 skipped）、installer selftest OK、drumd 1924 checks/0 failures、
shell 语法 OK、`cargo fmt --check` OK。QML host runner 为 20 passed / 2 failed，这两项在修改前的
HEAD 上同样失败（字体度量差异），不是本轮回归；设备侧历史基线为 22/0。

## 2026-12-10 22:50 · ShuffleDrummer 永久"启动中"死锁修复上机 + Web MIDI shim 接线与部署矩阵补口（真机已验）

用户报"ShuffleDrummer 一直显示启动中、点按钮无法停止"。本轮把根因链挖到底并分三层修复、上机验证，
随后闭环 Web MIDI 接线（shim 文件 + 页面标签），并把这类"页面缺资产但自检说不清缺哪个"的漏洞从
部署链路上堵死。设备与仓库 54/54 逐字节一致，`origin/main` = `9f6a475`。

### 根因（三层叠加，服务端那层才是死锁）

| 层 | 事实 | 证据 |
| --- | --- | --- |
| 服务端死锁（真正卡点） | `api.sh` 用命令替换 `sout=$( sh xctl.sh start … )` 捕获控制脚本输出；busybox ash 1.27.2 上"后台化的 shell 函数"（`cap_log_loop &`）是一个**永不 exec 的 fork**，继承命令替换管道的写端（真机看到 fd 11/12 仍开）→ `api.sh` 卡在 `pipe_wait` → HTTP 响应永不发出 → launcher 的 XHR 回调永不执行 → `shuffleBusy` 永久 true，此后连 stop 都被前端吞掉 | 真机 `/tmp/exp-fd.sh` 复现矩阵；`/tmp/verify-fd.sh` 修后 `VERDICT_START/STOP/START2=PASS`、裁剪器 `pipes=0` |
| 就绪竞态 | `sleep 1` 是固定就绪窗口，而 e1rs 1.2 MB 在 /mnt/sdcard 上冷读一次就超过它；过期后失败分支反过来 TERM 掉正要起来的引擎，报**假** `bind_failed` | 改 6×0.5 s 有界轮询后，冷启-停-启各 1–2 s 正常返回；`/tmp/verify2.sh` reader 首点 rc=0 / 1.6 s |
| 客户端无上限 | 除 `post()` / `radioGet()` / radio 探测外，其余行与轮询都没有超时上限；服务端不回就永久挂行 | 已给 XHR 上限：动作 25000 / 轮询 8000 / volStep 5000 ms，`ontimeout` 清 busy 并提示"再点一次确认真实状态" |

关键反直觉点：**显式关 fd 不管用**。`cap_log_loop 3>&- 4>&- … 15>&- &` 在真机上仍然握住管道；
只有经 exec 的程序才释放（ash 把这些管道标 CLOEXEC）。所以写法固定为
`setsid sh logcap.sh …` / `setsid sh -c …`，并把共享日志裁剪器抽成 `e1web/logcap.sh`。

### 改动与真机 md5

| 文件 | 真机 md5 | 作用 |
| --- | --- | --- |
| `e1web/shufflectl.sh` | `e0cdc531e84b305b9a36250996d4c50d` | exec 化裁剪 + ≤3 s 有界就绪轮询 |
| `e1web/readerctl.sh` | `00f4e507e0f6640a229e476c887cb1ee` | 同上 |
| `e1web/vmpcctl.sh` | `2893ae8a2c8cda2f8311798650cc1b55` | 同上 + `trim_file` 先 `[ -f ] \|\| return 0` |
| `e1web/control.sh` | `313667eafa4f730d266a15b13c65b98b` | cmd-fifo 写入改 exec 出的 setsid 子进程 |
| `e1web/logcap.sh` | （新增，随矩阵上机） | 三 ctl 共用的日志裁剪器；`-watch` 按引擎名识别，不碰状态文件 mtime |
| `launcher/qml/main.qml` | `4dd2fedbf8a7a237b1596774f53f10e1` | XHR 上限。**已暂存未生效**（见下） |
| `.gitattributes` | — | 文本源强制 `eol=lf`、二进制标 `binary`、两份 baselines 保 CR |
| `e1web/selfcheck.sh` | `39495e146e61ed067d4e77a6105829c4` | S19 改为逐项点名 + 接线判定 |
| `launcher/install/targets.conf` | — | 第 79 行：`experiments/e1rs/web/e1-midi-shim.js\|/mnt/sdcard/e1-linux/shuffle/webroot/e1-midi-shim.js\|644` |
| `launcher/install/install.sh` | `d5f14f8767dc13ceba2168e2ff226d7a` | `mkdir -p` 目标父目录；非致命 `webroot_midi_shim=wire=…` 报告 |
| `experiments/e1rs/deploy-webroot.sh` | 主机侧 md5 `af7fd7d8fc5053c45f9a1aebe8b223a7` | 新增 `MODE=shim-only`：只补 shim 文件与页面标签，不动其余 675 个镜像文件 |

Web MIDI 接线结果：`webroot/e1-midi-shim.js` = `14e10c7a2c650d2c34698c7392e1665b`（3134 B，与仓库逐字节
相同）；`webroot/index.html` 从 `3608182f09a6e9d7c21b33e0e85d2a51`（171278 B）变为
`9e3cb8a787c009987ea705ca1f2fdfb0`（171318 B），差值恰为 `<script src="/e1-midi-shim.js"></script>` 的 40
字节，注入点在 `</head>` 之前、e1rs 运行时注入的 PWA 标签之外。改前页备份在
`/mnt/sdcard/e1-linux/shuffle/index.html.bak-20261210-214554`（服务根之外，不被 install 剪）。

### 提交与部署

- 提交（旧 → 新）：`3976487`（exec 化 detach）→ `1ef075e`（XHR 上限）→ `158f7e1`（.gitattributes）→
  `545762f`（shim 进矩阵 + install 报告）→ `0bfa087`（S19 点名 + MODE=shim-only）→ `99c698d`
  （相对临时文件名）→ `895d31a`（改 perl）→ `9f6a475`（补 already-wired 分支与 cygpath）。
- 装机：`INSTALL_OK files=54 backup=/userdata/e1-install-backup/20261210-215554`，
  `key_strings=ok`、`webroot_midi_shim=wire=present`、`port_listen=yes:18080`、
  `launcher_pid=846 (running UI is not restarted by this deploy)`；`SELFTEST_OK (matrix, success, tamper,
  rollback, lock, stager refusals)`。
- 对齐：54 行载荷设备 md5 == 仓库 md5，`same=54 differ=0 missing=0`（表在
  `C:\droidlink-tmp\repo54.txt` / `dev54.txt`）。
- 标签：`deploy-2026-12-10b` → `158f7e1`，`deploy-2026-12-10c` → `9f6a47571918c1561aa55bc0927dac3abaa1362e`。
- 推送路径：死锁与接线那五个 commit（`3976487`…`9f6a475`）是从台架克隆
  `C:\droidlink-tmp\e1-deploy` 推送并复核的（当时 `refs/heads/main` = `9f6a47571918c1561aa55bc0927dac3abaa1362e`）；
  本节这份 ledger 追加（`7c5dc95`）由 `.144` 直推一次成功：`9f6a475..7c5dc95  main -> main`。
  两条路都可用，`git ls-remote origin main` 复核过再收工。`.144` 直连 GitHub 的 gost CONNECT
  仍会偶发 503（本文「2026-12-10 · 外部风险清单落地」的收尾节记过：连续三次 `CONNECT tunnel
  failed, response 503`、隔几分钟同一条命令一次即过），按瞬时故障重试即可，不要去动代理配置。

### 验证

已机器实测：`bash -n` 全过、设备上 busybox `sh -n` 对 `selfcheck.sh` / `install.sh` 通过、QML 套件
`22 passed / 0 failed`（改前改后同基线）、7 次真实 `POST /api/shuffle?token=…`（inetd :18080）全 HTTP 200
且 0.5–2.5 s 返回、`GET /` 服务态 171772 B = 171278 + 40(标签) + 454(e1rs 注入的 PWA 标签) 且标签计数恰
为 1、`GET /e1-midi-shim.js` → 200 / 3134 B、浏览器（`adb forward tcp:18199 tcp:18090` 后走
`http://127.0.0.1:18199/`）实测 `window.__e1MidiShim === true` 且 `navigator.requestMIDIAccess()` 返回
`e1-ble-midi` / "E1 BLE MIDI" / `state=connected`、页面 204 个资源请求里只有 4 个 404、
`selfcheck.sh` → `SUMMARY pass=17 fail=1 skip=1`（唯一 FAIL 是既有的 `S09 midi_map mapped=14/16`，非本轮
引入）、`hci0 … UP RUNNING PSCAN`、drumd 冒烟后已停且 `/proc/asound/card0/pcm0p/substatus/hw` 不存在
（声卡已释放）、`drum.padwolf-state.json` mtime 仍是 Dec 9 14:24（未被刷新）。

只能现场确认：启动器界面里 ShuffleDrummer 行"点一下真进 running、再点真 stop"；手机/平板打开镜像页看
到 `E1 BLE MIDI` 且敲 SMPC 垫子有声音；闲置 300 s 自动回原生那条链路（本轮 `main.qml` 该分支未改逻辑，
但没实测）。

### 未生效与遗留

1. **`main.qml` 要下次启动器重启才生效**：`run.sh` 第 197 行才把 qml 拷到 `/tmp/e1launcher`，
   `watchdog_loop` 只 `wait "$QPID"` 不重启 qmlscene，且第 97–102 行拒绝并发 UI。判据：
   `/tmp/e1launcher/main.qml` = `2ea98466…`（旧）、`/userdata/system/launcher/qml/main.qml` =
   `4dd2fedb…`（新）。本轮没有重启 UI（会打断用户当前会话），也不重启设备。
2. **`clients` 读数会虚高**：关掉验证用的浏览器标签、撤掉 `adb forward` 之后 `/api/state` 仍报
   `clients:1`，而设备上 :18090 只有 TIME_WAIT、e1rs(pid 557) 只剩监听那一个 socket fd。说明 hub 没回收
   异常断开的死订阅。功能无影响，但别把 `clients>0` 当"还有活客户端"的判据，真实性要看
   `/proc/<pid>/fd` 的 socket 计数或 `netstat` 的 ESTABLISHED。Rust 侧 `hub.subscribe` 清理路径待复核。
3. `S09 midi_map mapped=14/16` 仍待收口（恢复 `pad0=note:52 … pad15=note:67` 或在 `/drum` 页重置）。
4. 4 个真缺资源：`/assets/perso/lvl6.png lvl7.png lvl8.png`、`/assets/tooltips/bubble-01-click-play.png`
   —— 镜像抓取时就没抓到，**任何本地副本都没有**，需要重抓或接受 404 并记录。
5. webroot 镜像本体（676 文件）不在 git 里，目前靠 `deploy-webroot.sh` 的文件计数 + 抽样 md5 兜底。

### 本轮被更正的旧说法

| 旧说法 | 更正 |
| --- | --- |
| 上一份回报里我写的"4 个 webroot 资产永久缺失" | 错读。那串 `missing index/shim/assets/main.js` 是旧版 S19 的**固定标签**，与真实缺失无关。实际只缺 `e1-midi-shim.js`，且仓库与设备旧备份都有同 md5 副本，可完全恢复；真正的 4 个缺失只有上面第 4 条那些抓取遗漏项。S19 已改成逐项点名，不会再误导。 |
| 交接份 `2026-12-10-191459` 的「验证：Rust 12/12」 | **不成立**（只是未在本轮修）。HEAD 上 `cargo test` 里 `ticket::tests::concurrent_mint_has_one_final_ticket` 连跑 10 次全失败，而该测试在 tag `deploy-2026-12-10` 所指的 `8663805` 并不存在，所以当时的 12/12 与该测试无关。接手方要么修票据并发锁，要么改账，别沿用这个数。 |
| 本文 §1 的"adb 只在这台机器（.144）上" | 已失效。adb 通道现在只在 Windows 台架 NUC-I5 `192.168.2.150`，`.144` 跑 `host-deploy.sh` 必然 `DEPLOY_FAIL device_not_ready`。正确链路是"构建/提交在 .144"；推送两条路本轮都验过：代码 commit 走台架克隆
  `C:\droidlink-tmp\e1-deploy`，docs commit 走 `.144` 直推。 |
| "设备上的 41 个文件与仓库漂移" | 不是内容漂移，是签出行尾。`git checkout-index -a -f` 会跳过 stat 一致的条目，`core.autocrlf=true` 的克隆改了 config 也不重刷，于是整片 CRLF 被当成差异。以 `.144` 为准比对；本轮已用 `.gitattributes` + 删后重 checkout 修好（残余 CR 只在 10 个 PNG 的天然 0x0D）。 |

### 台架 / 主机环境坑（写脚本前先看这条）

- Windows 上 `python3` 与 `python` 解析到 Microsoft Store 的 app-execution alias：`command -v` 通过，
  实跑 exit 49 且**没有任何输出**，`set -eu` 下就表现为"静默死掉"。要么探测能不能跑
  （`python3 -c 'pass'`），要么改用 perl（本机 `/usr/bin/perl` 可用，`Digest::MD5` 是核心模块）。
- `MSYS_NO_PATHCONV=1` 下 `adb.exe` 既不认 `/tmp/…` 也不认 `/c/…`（`cannot stat`）。设备侧参数必须禁
  用路径转换，主机侧文件就得用**裸相对文件名**或先 `cygpath -w`；同一脚本里两个方向要分开处理。
- Git-Bash 里 `grep -c $'\r' file` 会退化成"整文件匹配"（`$"\r"` 是 locale 翻译，不是 ANSI-C 引用）。
  判行尾用 `tr -dc $'\r' | wc -c` 或 `od -c`。
- 设备 busybox 限制：无 `timeout` applet、`wget` 无 `--post-data`、`awk` 无 `strtonum`、`ps -o` 的数值
  列不是 etime。POST 类测试从台架用 curl 打。
- 设备镜像有域名锁：`src/main.js` 只允许 shuffledrummer.com / localhost / 127.0.0.1，用 LAN IP 打开会
  换成 "unauthorized copy"。浏览器验证必须 `adb forward` 后用 `127.0.0.1`。

### 回滚

```sh
# 只撤 Web MIDI 接线（期望 index.html=3608182f…，文件数 675）
adb -s 9bf85236432e9459 shell "cp -p /mnt/sdcard/e1-linux/shuffle/index.html.bak-20261210-214554 \
  /mnt/sdcard/e1-linux/shuffle/webroot/index.html && \
  rm -f /mnt/sdcard/e1-linux/shuffle/webroot/e1-midi-shim.js && \
  md5sum /mnt/sdcard/e1-linux/shuffle/webroot/index.html && \
  find /mnt/sdcard/e1-linux/shuffle/webroot -type f | wc -l"

# 重新接线（幂等，已接线也返回 DEPLOY_OK shim-only）
cd /c/droidlink-tmp/e1-deploy && MODE=shim-only sh experiments/e1rs/deploy-webroot.sh 9bf85236432e9459
```

控制脚本回滚用 `*.bak-pre-158f7e1-*`（`ls /mnt/sdcard/e1-linux/e1web/*.bak-pre-158f7e1-*` 取时间戳）；
整包回滚用归档 stage。注意 `install.sh` 跑完会把 `/userdata/e1-install-backup` 剪到只剩最新一代，
手工 pristine 备份必须放在该目录之外——本轮归档在台架
`C:\droidlink-tmp\prev-install-backup-20261210-144039.tar`（md5 `6588727324f1acc7a80904e3f550e641`）与
`prev-install-backup-20261210-205342.tar`（md5 `e6d08beee3e6b0ecff846e1d5d30a82c`）。

### 一条与本轮无关但要留档的设备事实

设备在 2026-12-10 20:28:24 自行有序断电关机过：`/sys/fs/pstore/console-ramoops-0` 结尾是
`rk816-bat: shutdown` + `rk808 1-001a: System power off`，无 panic / OOM / watchdog 痕迹。本轮所有命令
里没有电源或重启写入，`control.sh` 也不含此类路径，**无法归因**，记录在此以免下次误判成软件问题。
若再次出现，先取 `/sys/fs/pstore/console-ramoops-0` 与 `/proc/uptime`，不要先怀疑软件。

## 2026-12-11 · 第二次接手核实与修复（commit 90934b7）

再次核实：仓库从 `10fb093` 前进到 `91c8b99`（Shuffle 死锁修复与 Web MIDI shim 接线），本轮在此基础上复核后推送 `90934b7`。测试基线：Python 135（1 skipped）、Rust 12/12（并发签票单测另连跑 20 次全过）、installer selftest OK、drumd 1924 checks/0 failures、shell 语法 OK。E1 设备本轮离线，未做真机验证、未部署、未改 boot/hook。

| 项 | 结论与落点 |
| --- | --- |
| deploy-webroot full 模式 | 先前只修了 shim-only；本轮 full 也统一 `SHIM_HOST` 转换、perl 补丁和相对临时文件，Git-Bash 下不再依赖 Store python3 或绝对 `/tmp` 推送路径 |
| shim-only 串口参数 | 支持 `SERIAL`、`'' SERIAL`、`SRC SERIAL` 三种形式；多设备时不会再误判 SRC |
| shim 接线检查 | selfcheck S19、installer 报告和 full 部署验证都改为精确且唯一的 `<script src="/e1-midi-shim.js"></script>` |
| 日志裁剪 | `logcap.sh` 和三份 ctl 的降级分支统一 `mktemp` + symlink 守卫，消除可预测 `/tmp/.*.$$` 临时文件 |
| 初始静音写入 | `control.sh` 的 `play 0` writer 变为 setsid + done marker + 4 s reaper，避免引擎启动失败后孤儿 |
| 文档 | 修正 `targets.conf` shim 行号 54 → 79 |
| 回归 | 新增 4 个静态 gate，覆盖上述脚本模式 |

Handoff 指针需由下一份本地套件更新到 90934b7；本段只记录产品账，不写 token 或设备凭证。

## 2026-12-12 · Drummer 初始鼓组改 dmx + Rust 签票并发测试去时序化

用户要求 Drummer 的初始鼓组为 `dmx`。本段只记录产品账，不写 token 或设备凭证。

### Drummer 初始鼓组 r808 → dmx

- 现象链：`api.sh` 的 `/api/launch` 在每次 stop / 切引擎前把运行中的鼓组写进 `$BASE/drum-kit.last`，下次启动只要该文件里的采样目录存在就原样恢复。设备上该文件自 12-10 起一直是 `r808`，所以 Drummer 每次启动都是 r808，再手动切到 dmx（本次 `drumd.log`：`r808 → r909 → dmx`）。
- 改动，三处默认值必须一致，新增静态 gate `test_drum_default_kit_is_dmx` 锁定（对三处各做一次回退变异，gate 均失败）：
  - `e1web/start-drum.sh`：`KIT=${E1_DRUM_KIT:-dmx}`；
  - `drum/drumd.c`：`kit_name` 初值 `"dmx"`，即不带 `--kit` 手工启动时的内置默认。只是源码改动，设备二进制未重建；启动器路径始终显式传 `--kit`，行为不依赖它；
  - `e1web/drum.html`：dmx 选项加 `selected`，作为首个状态轮询到达前的占位显示。选项顺序就是 ‹ › 的步进顺序，没有调整。
- 不变的语义：「记住上次鼓组」保留。默认值只在首次启动、`drum-kit.last` 缺失或指向不存在的采样目录时生效；用户停在其他鼓组后再启动，恢复的仍是那个鼓组。
- 前提：`start-drum.sh` 在采样目录缺失时直接拒绝启动，所以默认鼓组必须真实存在。设备 `samples/dmx/0..7.wav` 已只读核实齐全（`dmx` 共 8 个采样，pad 8–15 复用 0–7）。

### Rust `concurrent_mint_has_one_final_ticket`：断言超出了锁的契约

- 现象：本机 `cargo test` 11/12。该测试单独跑 40/40 失败，绑定单核再跑 20/20 失败，不是偶发。
- 定位：在仓库外的 scratch 副本里给锁插桩，统计「16 个并发 mint 里几个成功」和「同时存活的锁数」：

  | 临时目录 | 恰有 1 个成功 | 同时存活两把锁 |
  | --- | --- | --- |
  | tmpfs `/tmp`（write+fsync+rename ≈ 30 µs） | 1 / 2000 轮（其余为 2–6 个成功） | 0 |
  | ext4（同操作 ≈ 7 ms） | 400 / 400 轮 | 0 |

- 结论：锁的互斥从未被破坏。`mint()` 是强制重签，锁只保证同一时刻只有一个持有者；tmpfs 上首次 mint 在其余线程被 spawn 出来之前就已释放，晚到者合法地再签一张，`drum-kit` 式的最终文件也始终是某一次签出的票据。旧断言「16 个里只能有一个成功」只在磁盘临时目录上成立，因为 fsync 把首次 mint 拉长到超过 spawn 循环。12-11 记录的「20 次全过」与本次的「必败」都属实，差别只在临时目录所在的文件系统。
- 修正，仅测试代码：测试线程先持有锁，再起 16 个 mint，断言全部返回 Busy、不落盘；释放后恰好一张票据且与文件一致。复跑：tmpfs 全核 40/40、tmpfs 单核 20/20、ext4 20/20。`rustfmt --check` 干净。
- 以后看到这个测试红，先看 `TMPDIR` / `/tmp` 是不是 tmpfs，不要据此重写票据锁。

### 接手核实

- git：本地 `main` = `d6dc10d`（合并本地的 `8f5f67b` 与经 API 推送的 `f3a665c`），远端 `origin/main` = `24b7643`。提交图分叉（ahead 2 / behind 1），但两边 tree 同为 `86440b5a`，内容零差异，对齐时择一保留即可。本轮未动分支。
- 回归：Python 137（1 skipped，含新 gate）、Rust 12/12、installer selftest OK、drumd 1924 checks / 0 failures、shell 语法 OK。
- 设备（adb 只读）：载荷 md5 与 HEAD 逐项一致，唯独 `shufflectl.sh` 与 `picoloop-e1/tools/e1-ble-midi-bridge.sh` 仍是 `9af407d` 版，即 BLE MIDI 独立 FIFO 那次提交尚未上机。本轮没有替它部署。
- selfcheck（在 ShuffleDrummer 未启动时跑）：pass 13 / fail 5 / skip 1。fail 是 S01–S03、S18（全是 ShuffleDrummer 未启动的直接后果）和 S09（midi_map 14/16：设备 `pad2` 为空、`pad11=note:54`，旧缺口未动）。
- 页面鼓组列表缺 `pw-trap1`：设备采样目录里有它（16 个采样），`drum.html` 的 `<select>` 里没有。属于 Padwolf 自己的音源，本轮未处理，记下备查。

### 部署

- 2026-12-12 12:15 经本机 adb 完成（设备 `9bf85236432e9459`）。没有停/起 Drummer，没有重启设备，没有改 boot/hook。
- 备份：设备 `/mnt/sdcard/e1-linux/e1web/backup-20261212-121355-dmx/`，内含原 `start-drum.sh`（md5 `2401d06a…`）、原 `drum.html`（`0a99b547…`）、原 `drum-kit.last`（内容 `r808`）。
- 替换：`start-drum.sh` → `2902a6dc…`（755），`drum.html` → `dd3ee6d8…`（644），与仓库工作区逐字节一致。流程是先推到 `.new`、设备端 md5 与 `sh -n` 都通过后才 `mv -f`；`drum-kit.last` 改为 `dmx`。
- 验证，均不中断运行中的 drumd：LAN `GET /drum` 已下发带 `selected` 的 dmx 选项；用设备上已部署脚本的前 22 行预演，恢复路径和默认路径都得到 `KIT=dmx`，不存在的鼓组被预检拒绝；部署后 selfcheck 与部署前一致（pass 13 / fail 5 / skip 1）。
- 未验证：真正的停 / 起。运行中的 drumd 仍是 11:17 那个 `--kit r808` 进程。下次启动 Drummer 时核对三处：`e1web/drumd.log` 第一行 `kit=dmx loaded 16/16 pads`、紧随其后的 `device=… kit=dmx …` 行、进程命令行 `--kit dmx`。只看 `loaded` 行不够，运行中切鼓组也会打同一行（本次日志就是 `r808 → r909 → dmx`）。没有直接停起验证，是因为停起会连带重启蓝牙桥接，而这台设备的 SMC-PAD 连接有过失败记录。
- `drumd` 二进制未重建：设备上的内置默认仍是 r808，只在手工不带 `--kit` 启动时才体现，下次常规构建自然带上。
- 回滚：把备份目录里的三个文件 `cp -p` 回原路径。
- 踩坑：这台设备的 BusyBox `md5sum < file` 输出带 `  -` 后缀，比较时要 `tr -dc '0-9a-f'`；旧版 `adb shell` 不回传远端退出码，判断成败要靠输出里的完成标记，不能用 `rc=$?`。

## 2026-12-12 · 鼓组记忆缺陷修复（含 Padwolf pad 锁解除）与 BLE MIDI FIFO 回滚

用户反馈「记住上次鼓组」有时候不对，要求核实。核实后确认缺陷成立并修复；同一次停起验证里又发现 Padwolf 激活把 16 个 pad 锁在 `pw-trap1`，一并处理。BLE MIDI 独立 FIFO 提交按计划单独上机量延迟，结果超标，已回滚。本段只记录产品账，不写 token 或设备凭证。

### 「记住上次鼓组」缺陷：核实、修复、复验

- 根因：`api.sh` 的 `launch_save_kit()` 只在 `/api/launch` 的 stop / 切引擎路径里被调用；`poweroff.sh:55` 和 `control.sh:92-93`（synth 启动）直接调 `stop-drum.sh`，而原 `stop-drum.sh:42` 删除 `/tmp/e1-drum-state.json`，于是这类结束方式下运行中的鼓组从未被保存，下次启动恢复的是上一次「经启动器停止」时保存的鼓组。
- 设备复现（12-12 16:51，授权停起，未重启设备）：
  - 对照：页面切 `r909` → 启动器 STOP（保存 r909）→ 启动器 START → `--kit r909`，符合预期；
  - 缺陷：页面切 `dmx` → 直接执行 `stop-drum.sh`（即 `poweroff.sh` / `control.sh` 的调用方式）→ `drum-kit.last` 仍是 `r909` → 启动器 START → `--kit r909`，与最后演奏的 dmx 不符。「有时候不是上次鼓组」取决于上一次会话是怎么结束的。
- 修复：`stop-drum.sh` 增加 `save_running_kit()`，在杀进程、删文件之前从 RAM 状态文件读第一个 `"kit":"…"` 写入 `$BASE/drum-kit.last`。与 `launch_save_kit()` 保持同一提取规则和同一窄字符集 `[a-z0-9_]`（第一个 `kit` 字段是运行中的鼓组，后面的在 presets 数组里）；`E1_DRUM_STATE_FILE` 可覆盖，供测试指向临时文件。`poweroff.sh`、`control.sh` 因此自动获得保存能力，两者未改。
- 故意不记忆 `pw-trap1`（含连字符/大写）：Padwolf 的 `capture_original()` 把运行中的鼓组当作「原始鼓组」，若在 `pw-trap1` 上停止并被记住，下次启动会在 `pw-trap1` 上捕获原始值，破坏 Padwolf 的恢复语义；`drum.html` 的鼓组下拉本来也没有 `pw-trap1`（既有）。带连字符/大写的鼓组一律不记，回落 `dmx`。
- 复验（12-12 17:06，修复已上机）：切 `r909` → 直接 `stop-drum.sh` → `drum-kit.last=r909` → 启动器 START → `--kit r909`；切 `dmx` → 直接 stop → `last=dmx` → START → `--kit dmx`。最终设备停在 dmx。
- 测试：`test_stopping_the_drum_remembers_the_running_kit` 把 `launch_save_kit()` 与 `save_running_kit()` 单独取出，在 sh / bash / busybox ash 三种 shell 下对 5 组输入（运行鼓组、preset 干扰、pw-trap1、坏 JSON、无状态文件）运行，断言两者结果一致；并静态断言保存调用在 `kill -TERM` 与 `rm -f` 之前。变异验证：删掉调用、把调用移到 kill 之后、放宽提取规则（任一文件）、写到别处、同时放宽两个 guard——均被测试抓住。
- 语义结论：仍保留「记住上次鼓组」，且现在与停起路径无关；没有记录时（首启、文件丢失、采样目录不存在）回落到 `dmx`。如果要「每次都从 dmx 开始」，需要另行去掉 `api.sh` 启动分支（约 1744 行）的恢复逻辑，本轮没做。

### Padwolf 激活把 16 个 pad 锁在 pw-trap1（新发现）

- 现象：不管启动哪个鼓组，16 个 pad 都加载 `pw-trap1/N.wav`（状态文件 `sounds` 字段如此，`kit` 字段却是 dmx）。根因：Padwolf `/e1/activate` 给每个 pad 发 `snd <pad> preset:pw-trap1/<pad>` 并持久化到 `/mnt/sdcard/e1-linux/drum/drum.pads.conf`（设备上该文件自 12-09 14:24 起就是这 16 行）；`drumd` 启动时先读该文件，`load_kit()` 只对空 spec 的 pad 用 `kit:N` 默认，所以换鼓组不会在启动时覆盖已保存的 per-pad 源。页面里切一次鼓组会触发 `load_pad_spec()` 并把 spec 改回 `kit:N` 并持久化，所以手动切换后声音正常——这是「重启后不对」的另一层原因，与鼓组记忆是两个独立问题。
- 为什么 Padwolf 自己恢复不了：激活状态 `/mnt/sdcard/e1-linux/drum/drum.padwolf-state.json` 记录的 `boot_id` 与当前不符（设备重启过），且它引用的备份 `drum.pads.conf.pre-padwolf` 已不存在；于是 `restore` 报 `backup_mismatch`、`activate` 报 `original_lost`，两头都卡住。
- 处理：先把 `drum.pads.conf` 与 `drum.padwolf-state.json` 备份到设备 `/mnt/sdcard/e1-linux/e1web/backup-20261212-1718-pads-unlock/`（sha256 核对；本机另拉一份备用），再把 `drum.pads.conf` 改写为 `pad0..15=kit:0..7`（即 `load_kit()` 对空 spec 的默认，随鼓组走），并删除悬空的 `drum.padwolf-state.json`。
- 复验（12-12 17:17）：启动器 STOP → START，16/16 pad 从 `dmx/` 装载，进程 `--kit dmx`，日志 `kit=dmx loaded 16/16 pads`；页面切 `r909` → 16 pad 变 r909，切回 `dmx` → 变 dmx，`drum.pads.conf` 始终保持 `kit:N`。
- 影响：Padwolf 下次 `activate` 会重新捕获当前鼓组作为「原始值」并重建备份，这是恢复正常语义的前提；若要回到 12-09 的 per-pad 配置，备份里就是原文件（但它正是被锁死的配置，不建议回滚）。

### BLE MIDI FIFO 镜像：上机实测延迟超标，已回滚

- 背景：提交 `8f5f67b` / `f3a665c` 给桥接加了 `/tmp/e1-shuffle-midi.fifo` 镜像，`shufflectl.sh` 让 e1rs 改读这个 FIFO（避免两个读者抢同一个 FIFO）。
- 上机（12-12 17:06）：部署 `shufflectl.sh`（`ea0ae56e…`）与 `picoloop-e1/tools/e1-ble-midi-bridge.sh`（`4920482b…`），备份到设备 `/mnt/sdcard/e1-linux/e1web/backup-20261212-1706-kitmem-fifo/`（旧 `250f602b…` / `8ac22e0b…`）；启动 Drummer 后新桥接生效（RAM 副本 md5 一致，FIFO2 已建）。
- 实测（设备内私有 FIFO + 同构读循环，e1rs 未运行）：`mirror_enabled()` 单次 6.7 ms（`cat` / `tr` / `grep` 三次 fork）。按当前写法每转发一个 MIDI 字节判一次：5 字节单音符 14 → 48 ms/包，20 字节和弦 48 → 198 ms/包；改成每包判一次也要 +6 ms/包（20 字节 67 ms）。对鼓机不可接受——和弦会被摊成琶音。
- 处置（12-12 17:37）：把 `shufflectl.sh` 与桥接回滚到 FIFO 提交之前的版本（md5 与备份一致），保留 `stop-drum.sh` 的鼓组记忆修复。重启 Drummer 后 RAM 副本 `8ac22e0b…`；MIDI 注入（BLE 帧 `80 80 90 34 64` → pad0，`hits` 递增）与真实 SMC-PAD 流（note 55 on/off 循环）都正常触发 drumd，回滚后链路完好。`/tmp/e1-shuffle-midi.fifo` 是新桥接留下的空 FIFO，旧桥接不再引用，设备重启后自然消失。
- 结论：提交留在历史里供重新设计，但**不要按现写法上机**。可行方向：把「e1rs 是否在跑」移出逐字节循环（每会话判一次，或由 `shufflectl.sh` 写 readiness 文件，读循环里只做 `[ -f ]` 判断，不 fork）；或者不做镜像，让 e1rs 自己从 BLE 读。

### drumd 已知潜在缺陷：specs 自拷贝（只记录，未动二进制）

- `load_kit()` 把 `snd_spec[i]` 直接传给 `load_pad_spec()`，后者又 `snprintf(snd_spec[pad], …, "%s", spec)` 自拷贝；设备上运行时状态文件的 `specs` 数组为空而 `sounds` 正常。音频不受影响（spec 在拷贝前已解析并加载），只影响状态上报/页面回显。修复要改源码并交叉编译部署，本轮未做（设备 `drumd` 仍是 12-10 的 `c29dcaf0…`，未重建）。

### 部署、备份与设备现状

- 12-12 下午经本机 adb 完成（设备 `9bf85236432e9459`）；停起 Drummer 若干次（用户已授权），未重启设备，未改 boot/hook。

| 时间 | 文件 | 动作 | 现行 md5 | 备份/回滚 |
| --- | --- | --- | --- | --- |
| 17:06 | `e1web/stop-drum.sh` | 部署鼓组记忆修复 | `bc7f65b7…`（755） | `/mnt/sdcard/e1-linux/e1web/backup-20261212-1706-kitmem-fifo/stop-drum.sh`（旧 `67327270…`） |
| 17:06 | `e1web/shufflectl.sh` | 部署 FIFO 版，17:37 回滚 | `250f602b…`（755，旧版） | 同上目录 `shufflectl.sh` |
| 17:06 | `/mnt/sdcard/e1-linux/picoloop/tools/e1-ble-midi-bridge.sh` | 部署 FIFO 版，17:37 回滚 | `8ac22e0b…`（755，旧版） | 同上目录 `e1-ble-midi-bridge.sh` |
| 17:18 | `/mnt/sdcard/e1-linux/drum/drum.pads.conf` | 改写为 `kit:0..7` | `87e7fb4f…` | `/mnt/sdcard/e1-linux/e1web/backup-20261212-1718-pads-unlock/drum.pads.conf`（旧 `d52ec56c…`） |
| 17:18 | `/mnt/sdcard/e1-linux/drum/drum.padwolf-state.json` | 删除（悬空状态） | — | 同上目录 `drum.padwolf-state.json`（旧 `a0be6091…`） |

- 设备现状（12-12 17:40）：`drumd` 运行中 `--kit dmx`，16/16 pad 从 `dmx/` 装载，`drum-kit.last=dmx`；桥接为回滚后的旧版；SMC-PAD 蓝牙已连接并在发 MIDI（note 55 on/off）；e1rs 未运行。
- 回归（本轮实测）：Python 138（1 skipped）、shell 语法全过（含 `busybox ash -n` 对 `stop-drum.sh` / `start-drum.sh`）；Rust 12/12 与 drumd 单元 1924 checks / 0 failures 沿用上午结果（本轮未改这些代码/二进制）。
- 回滚：`stop-drum.sh` 从 1706 备份目录 `cp -p` 回原路径即恢复旧行为；Padwolf 的 `drum.pads.conf` / 状态文件从 1718 备份目录恢复。

## 2026-12-12 · MIDI 镜像零 fork 重设计（本地远端 tree 1ade562）

旧 fan-out 的问题是把 e1rs 存活检测放在逐字节循环，每字节执行 `cat`/`tr`/`grep`，真机量得单次 6.7 ms，20 字节和弦从 48 ms 恶化到 198 ms。本轮改为会话/包级 readiness：

- 桥接器保留 `E1_MIDI_MIRROR` 默认关闭，并支持设备端 opt-in 文件 `/mnt/sdcard/e1-linux/e1web/midi-mirror.enable`。
- `shufflectl.sh` 在 e1rs 启动后原子发布 `/tmp/e1-shuffle/midi-mirror.ready`，内容为 `pid <pid> start <starttime>`；停止时删除；已运行实例在启用 flag 后补发。
- 桥接器每个 BLE 包只做一次 readiness 检查，全部使用 shell 内建 `read`/`kill`，不再 `cat`/`tr`/`grep`；PID+starttime 变化时关闭并重开 O_RDWR 镜像 fd，避免旧 FIFO。
- e1rs 每次启动重建 `/tmp/e1-shuffle-midi.fifo`，避免读到上一会话残留字节。
- 修复两次 shell 细节：`$20` 改为 `${20}`；BusyBox ash 下 readiness 行不能用 `IFS= read` 否则不分词。

设备实测（本机 adb `9bf85236432e9459`）：

- 备份：`/mnt/sdcard/e1-linux/e1web/backup-20261212-182653-mirror-redesign/`。
- 部署哈希（设备与仓库一致）：`e1web/shufflectl.sh` = `5b325650…`，`picoloop-e1/tools/e1-ble-midi-bridge.sh` = `235f6a40…`。
- 同一 bridge 进程交替移除/恢复 readiness 做 A/B：关闭时 note5 首次 20–50 ms / 全达 50–80 ms，chord20 首次 40–60 ms / 全达 60–100 ms；开启时 note5 首次 40–60 ms / 全达 70–100 ms，chord20 首次 40–60 ms / 全达 70–100 ms。没有旧实现那种系统性 198 ms 和弦延迟。
- e1rs 验证：注入后 `/api/state` 的 `midi_seq` 从 1 增至 125，说明镜像字节确实进入 e1rs MIDI 解析并广播路径；WebSocket 客户端数为 0，因此未做浏览器端 WS 收包校验。
- 最终设备状态：保留 opt-in flag（启用镜像功能）、测试用 e1rs 已停止并移除 readiness、Drummer 保持运行、未重启设备、未改 boot/hook。
- 本地回归：Python 138（1 skipped）、Rust 12/12、installer selftest OK、drumd 1924 checks/0 failures、shell 语法全过。

## 2026-12-25 · 12-14 评估报告核实与修复（CI 783bc05 / a5a48a1 / 36c42b6）

报告：`/home/doro/reports/e1-dev_RK3308音频节点_Bug修复与性能优化评估报告_2026-12-14.md`，固定基线 `8c59691` 与当时本地/远端 tree 一致。核实结果：50 项均仍成立，无已修/误报；本轮按“先止损、后可验证”处理 31 项，剩余 19 项列明延期原因。

### 已修复（31 项）

- P0-01～P0-04：FTP 只读检查提前且上传临时文件原子替换；WebDAV PUT 临时文件原子替换、根 COPY 自递归快速拒绝；e1rs 显式认证但 token 缺失/不可读时拒绝启动。
- P1-01～P1-04：WS 有界队列（64）、写超时 5 s、升级后清除 HTTP 10 s 读超时；票据删除失败返回 `Consume::Io`/500；Rust 与 Shell 统一 owner nonce，stale 锁用原子 quarantine 认领。
- P1-05～P1-10：e1rs 严格读取完整 Content-Length 并拒绝重复/非法长度、Transfer-Encoding；路由级 body 限额（`/api/cmd` 256 B）；内置页允许开放/Cookie 模式发命令且仅成功后记日志；SW 仅缓存显式静态 shell、API/Range/no-store 直通；e1web 请求体短读/非法长度拒绝；`/api/launch stop` 以真实 idle 为准；`status` 分支只读不再杀进程；VMPC/Padwolf FIFO 写入传播 wait 结果。
- P1-11～P1-15：drumd 退出调用 `push_event_locked` 避免自死锁；命令 FIFO 跨 read carry buffer；FTP 区分 226/426/451 且失败不留半成品；host-deploy 正确捕获 adb 退出码、唯一远端 stage、可选二进制先校验 tmp hash 再替换。
- P1-21、P2-02、P2-03、P2-08、P2-12：SW 动态 API 不缓存；WebDAV path 不再把 `+` 转空格、href 编码 `&`；drumd `load_pad_spec` 使用独立 spec 副本；bridge 清理包改为完整 CC123 `80 80 B0 7B 00`。
- ENG-01～ENG-05、ENG-07：安装器备份空间计入 userdata、mkdir 锁支持 pid/starttime/nonce 与原子回收；build-all 使用实际 Cargo target 且只为本次成功目标生成/校验 hash；CI 覆盖 push/PR 与 Python/shell/JS/C/Rust/drumd/installer 检查。
- OPT-04：e1rs 请求体按路由限流，降低 64 并发内存上界。

### 延期（19 项，不静默遗留）

- P1-16（安装 SIGKILL 崩溃恢复）、P1-17/P1-18（launcher BT/DRM/watchdog 生命周期）、P1-19（QML GET/POST 代次）：需要完整 run.sh/QML stub 或真机父子生命周期验证，本轮不做高风险盲改。
- P1-20（BLE running-status timestamp）：按报告改法会与设备现网样本 `80 80 99 3e 7f 89 3e 40` 冲突（`0x89` 是明确 Note Off），需先抓包确认设备封装，已撤回试验性修改。
- P2-01/P2-04/P2-05/P2-06/P2-07：C 服务器路径截断递归、COPY/MOVE 覆盖事务、非 root root containment/PORT peer、WS RFC6455 子集，均需独立故障注入用例。
- P2-09/P2-10/P2-11：QML schema/Timer/idle 时钟边界，需 QtTest/假 XHR。
- ENG-06/ENG-08：sysroot stamp 扩展与镜像 digest/apt pin，需可复现构建输入清单。
- OPT-01/OPT-02/OPT-03/OPT-05：需固定负载的基线/P50/P95/CPU/xrun 测量，不预设收益。

### 验证与设备

- 本机（遵守“构建走 GH”）：Python 149（1 skipped）、shell/JS 语法、installer selftest 通过。
- GitHub Actions：`783bc05` 首轮在 C 编译发现 `send_list` 裸 return，已修；`a5a48a1` 全绿；`36c42b6` 及后续产品账提交由 push/PR CI 验证。
- 设备本轮离线（adb 未连接），未执行真机部署；不得把 CI 通过写成设备已验收。

## 2026-12-25 · 设备未到位时的离线优化（tree af644cd）

设备仍离线，本轮只做离线可验证、可回滚的改动；所有编译/单测均由 GitHub Actions 验证，最终 run `51705339823` checks + build 全绿。

- OPT-03：BLE MIDI 过滤器支持 `-v batch=1` 输出 `hex esc` 双字段；bridge 每帧每目标一次 `printf '%b'`，去掉逐字节 `printf` 命令替换与逐字节 FIFO 写。Python 离线字节等价测试通过；真机延迟/CPU 仍待测量。
- P2-01：WebDAV `read_line`/`url_decode`/`normalize_path`/`dest_path`/`map_path` 改为显式超长失败，超长请求行/头/路径返回 414/431，不再截断后路由。
- P2-05：FTP 非 root 模式记录真实 root 路径并对所有解析结果做 root containment；无法解析的父路径 fail-closed。
- P2-06：PASV accept 与 PORT 均绑定控制连接 peer IP；PORT 校验 0..255 段与高端口，防 FTP bounce/数据劫持。
- ENG-06：sysroot stamp 改为 `sysroot_input_digest`，覆盖实际选中的 devlib、crt、nonshared 库、头目录和候选路径内容及顺序。
- 本地验证：Python 155（1 skipped）、shell/bash/awk/JS 语法通过；CI `51705339823` 中 C 语法、drumd、Rust、installer、Python、shell/JS 与 picoloop 构建全绿。
- 累计修复从 31 项增至 36 项，延期从 19 项降至 14 项（P1-16～20、P2-04/07/09/10/11、ENG-08、OPT-01/02/05）。

## 2026-12-25 · USB 真机部署与验收（设备 9bf85236432e9459）

设备重新以 USB adb 接入：`2207:0011 Sogou E1 AI Recorder 9bf852...`，`adb` 识别为 `product:occam model:Nexus_4 device:mako`；原厂 `1.2.6` / kernel `4.4.143` / root。部署前 selfcheck 为 `12 pass / 5 fail / 2 skip`（S01/S02/S03 e1rs 未运行、S09 midi_map 14/16、S18 PWA 未服务）。

### 备份与部署

备份目录：`/mnt/sdcard/e1-linux/e1web/backup-20261225-1920-usb-deploy/`，含 `files/` 原文件与 `SHA256SUMS`。

部署并核对 SHA256 一致的 7 个脚本/配置：

- `e1web/api.sh` = `f34c8e5b…`
- `e1web/shufflectl.sh` = `e19e9952…`
- `e1web/ftpctl.sh` = `bb0822b9…`
- `e1web/vmpcctl.sh` = `78472fd2…`
- `picoloop-e1/tools/e1-ble-midi-bridge.sh` = `0a932025…`
- `picoloop-e1/tools/e1-ble-midi-filter.awk` = `28279868…`
- `drum/drum.map.conf`：内容恢复 `pad0..pad15 = note:52..67`；drumd 启动后又追加 `ctrl.prev=cc:25` / `ctrl.next=cc:26`，因此设备哈希 `7a72b147…` 与仓库 `dada8067…` 不同，但语义正确且 selfcheck S09 通过。

按“构建走 GH”纪律，本机未编译/未部署 `e1rs`、`e1ftpd`、`e1webd`、`drumd` 二进制；设备仍保留旧二进制（`e1rs=0b47f3a9…`、`e1ftpd=a13a2911…`、`e1webd=ffd9cd3a…`、`drumd=12e9ce2b…`）。因此 C/Rust 源码修复（P0-01～P0-04、P1-01～P1-05、P1-11/12、P2-01/04/05/06 等）尚未在设备上生效，不能在真机宣称已验收。

### 真机测试结果

- `shufflectl.sh start` 后 e1rs 运行，readiness `pid 7359 start 128211`，FIFO2 `/tmp/e1-shuffle-midi.fifo` 存在。
- selfcheck 从 `12 pass / 5 fail / 2 skip` 改善为 **`17 pass / 0 fail / 2 skip`**（S11 launcher idle、S13 ftp stopped 为 skip）。
- e1web API：`POST /api/control` 短请求体返回 `HTTP/1.1 400 short or failed body`；非法 `Content-Length` 返回 `HTTP/1.1 400 bad content length`。
- 设备端 batch awk 输出字节等价：`8080993e7f` ↔ `\200\200\231\076\177`。
- 直接写 drumd/MIDI 镜像 FIFO：5 音 note-on + 5 音 note-off 批量写入，`0.31s` 内 `hits 5→10`、`e1rs midi_seq 1→11`。
- 完整 BLE bridge 会话未测：SMC-PAD 未连接/bluetoothctl 未发现特征，bridge 子进程按设计未启动；未强行注入其 filter FIFO。
- FTP/WebDAV 保持停止；因旧二进制仍含 P0-01/P0-02/P0-03，未运行破坏性写入测试。

### 最终设备状态

- e1rs 运行中（未重启设备）；readiness 正常。
- drumd/bridge 已停止，ALSA 释放；FTP/WebDAV 未启动。
- 未改 boot/hook；未重启设备；无常驻 adb 客户端残留。

## 2026-12-25 · GH 交叉编译产物部署与 P0 真机验收（tree ea2e68a）

在 USB 在线设备上完成 C/Rust 编译型产物上机与 P0 真机验收。

### GH 构建与门禁

- 扩展 `.github/workflows/build-picoloop-e1.yml` 新增并行 job `e1-binaries`，修复 `tools/Dockerfile` 的 rustup 安装与 `libc6-dev-arm64-cross` 依赖，产出独立 artifact `e1-aarch64-binaries`。
- 静态产物：`e1ftpd=bb8e7d55…`、`e1webd=9631b1db…`（含根目录 PUT/MKCOL 修复）、`e1rs=d21a9799…`。
- 动态 `drumd=30ba7f30…`：Xenial arm64 容器构建，EXEC AArch64、interpreter `/lib/ld-linux-aarch64.so.1`、NEEDED `libasound.so.2 / libpthread.so.0 / libc.so.6`、glibc 上限 2.17 ≤ 设备 2.26。
- 真机发现并修复 WebDAV 根级父路径空串 bug（根 PUT/MKCOL 409 → 204/201），CI `51786285470` 全绿。

### 备份与部署

- 二进制备份：`/mnt/sdcard/e1-linux/e1web/backup-20261225-1940-binaries/`（旧 `e1ftpd/a13a2911`、`e1webd/ffd9cd3a`、`e1rs/0b47f3a9`、`drumd/12e9ce2b` + `SHA256SUMS`）。
- 根路径修复备份：`/mnt/sdcard/e1-linux/e1web/backup-20261225-1950-e1webd/`（旧 `e1webd/f46511cd` + `SHA256SUMS`）。
- 设备最终哈希与上述 GH artifact 一致。

### P0/P1 真机结果

- FTP 只读（`-R`）：`STOR p0-ftp-target` → `550 Read-only server`，文件保持 `OLD`；`RETR` 正常；deny 子树 `STOR e1-linux/e1web/e1rs` → `550 Access denied`。
- WebDAV 根级 PUT：`204 No Content`，`OLD→NEW`；截断 PUT 保留 `NEW`；`COPY /` 到 `/p0-root-copy` → `409 Conflict` 且无自递归；deny 子树 GET `/e1-linux/e1web/e1rs` → `403`；超长路径 GET → `414`。
- e1rs：`E1RS_AUTH=1` 且空 token 启动返回 exit=2 并打印 `refusing to start`；`/api/cmd` 257B body 被拒（无 200）；`/api/ping` 200；selfcheck `17 pass / 0 fail / 2 skip`。
- 新 drumd：5 音和弦 note-on + note-off 批量直写 FIFO，`0.13s` 内 `hits +5`、`e1rs midi_seq +10`；启动日志出现 Xenial `libasound.so.2: no version information available` 告警，不影响运行。
- 最终状态：e1rs 运行（readiness `pid 5256 start 642525`），drumd/bridge、FTP、WebDAV 停止；未重启设备、未改 boot/hook。

## 2026-12-25 · USB 断开后 CI 可验证修复 P2-04/P2-07（tree d160106）

本轮 USB adb 中途断开（`lsusb` 仅剩 `04ca:3016` 蓝牙适配器；设备局域网 `192.168.2.194` 仍在线），无法继续 adb 部署或 peer 拒绝注入。已按“构建走 GH”完成两项离线可验证修复，CI `51789826252` checks + build + e1-binaries 全绿，产物待 USB 恢复后备份部署。

- P2-04：`e1web/e1webd.c` 的 `COPY/MOVE` 覆盖由“先删后写”改为事务：原目标原子改名为 `.e1webd.bak.*` → 写入新目标 → 成功删备份、失败删半成品并回滚；同时修复根级父目录空串。
- P2-07：`experiments/e1rs/src/ws.rs` 与 `http.rs` 实现 RFC6455 子集：严格 HTTP/1.1 GET + Upgrade/Connection token + Sec-WebSocket-Version 13 + 16B base64 nonce；客户端帧必须掩码；拒绝保留位、分片、续帧、二进制/保留 opcode、非最小长度、超长帧；Ping→Pong、Close→Close 回帧且通过同一订阅队列唤醒写线程。Rust 单测 18 项通过。
- 产物（run `51789826252`）：`e1webd` 与 `e1rs` 有新哈希，其余 `e1ftpd/drumd` 未变；尚未部署到设备（USB 离线）。
- 待 USB 恢复：备份当前 `e1webd/e1rs` → 部署新产物 → 复测 COPY/MOVE 覆盖失败回滚、WS Ping/Pong/Close 与畸形帧拒绝；补 FTP PASV/PORT 非控制 peer 拒绝、SMC-PAD 完整 BLE 会话。

## 2026-12-25 · USB 恢复部署 P2-04/P2-07、peer 拒绝与 adb 保活加固（tree 5f9c67f）

设备重新以 USB adb 上线（`2207:0011` + `9bf85236432e9459`），完成 P2-04/P2-07 产物部署与真机验收，并修复启动器 adb 保活根因。

### 备份与部署

- 备份目录：
  - `/mnt/sdcard/e1-linux/e1web/backup-20261225-2126-p204-p207/`（旧 `e1webd=9631b1db`、`e1rs=d21a9799`）
  - `/mnt/sdcard/e1-linux/e1web/backup-20261225-2132-wsfix-adbguard/`（旧 `e1rs=3df994c3`、`launcher/run.sh=e2b0abc3`）
- 设备最终哈希：
  ```text
  e1ftpd             bb8e7d555224cf32beff45a6fe81b398dee6c2382c24e4ab462e2e373a735e16
  e1webd             bcf598025317701269a144de9ab470f43910f5981427f08a16f98c7f2e439d27
  e1rs               f8b6e76790cbac6fc47e1be40ab4f597365d360b569bf69fb12404d2089e8b46
  drumd              30ba7f3087b55fb9e50d396bd889236f26e1d19e599c778f5638c3395071124b
  launcher/run.sh    0ef4acd0d8a8feb469aebe3d0396ab2aefca961db52e9b1fce0114b8a4952a15
  ```
- CI：`51789826252`（P2-04/P2-07 初版）、`51792608985`（WS 畸形帧立即关闭 + launcher adb 加固）全绿。

### P2-04 / P2-07 / P2-06 真机结果

- P2-04 WebDAV：`Overwrite: F` → `412` 且旧目标不变；`Overwrite: T` → `204` 且更新；含 symlink 源目录触发复制失败 → `500`，旧目标目录完整保留（`KEEP` 在、`a.txt` 不在、无 `.e1webd.bak.*` 残留）；根 COPY → `409`。
- P2-07 WebSocket：合法握手 → `101` 且 `Sec-WebSocket-Accept` 正确；Ping→Pong 回显 `hi`；Close→Close；POST/Version 12 → `400`；非掩码帧立即回 Close（不再等 15s ping 超时）。
- P2-06 FTP peer：主机临时第二源 IP `192.168.2.250/32` 注入：PASV 非控制 peer 连接被关闭、后续 LIST `425`；PORT 非控制 peer → `501 PORT peer mismatch`；同 peer PASV/PORT 均 `150/226`。临时 IP 与 FTP 测试服务已清理。
- selfcheck：`17 pass / 0 fail / 2 skip`（S11 launcher idle、S13 ftp stopped）。

### adb 状态不保留的根因与加固

- 设备 `/oem/.usb_config` 是 USB gadget 的持久开关（`usb_adb_en` / `usb_mtp_en`），由 `/etc/init.d/S50usbdevice start adb|start mtp|stop adb|stop mtp` 改写并决定 configfs `b.1/f*` 绑定及 `idProduct`（adb+mtp=`0x0011`）；切回原系统/切 USB 模式会把它改成 MTP-only 或注释掉 `usb_adb_en`。
- 旧 `launcher/run.sh` 的 `ensure_adb()` 只看 `UDC` 非空和 `adbd` 进程，且无参调用 `S50usbdevice start`，无法恢复 MTP-only 绑定或注释掉的 `usb_adb_en`。
- 新 `ensure_adb()` 检查 `/oem/.usb_config` 的 `^usb_adb_en$` 与 configfs 的 `*/ffs.adb` 链接，任一缺失才强制 `/etc/init.d/S50usbdevice start adb`；健康态实测 `forcing_lines=0->0`，不触发 USB 重绑、adb 保持在线。

### 最终状态

- e1rs 运行（readiness `pid 26439 start 228819`）；FTP/WebDAV/drumd/bridge 停止；未重启设备、未改 boot/hook。
- SMC-PAD 仍未连接（`bluetoothctl devices Connected` 为空），完整 BLE bridge 会话与 OPT-03 负载量测待外设在线。

## 2026-12-25 · OPT-05 WebDAV 有界流式目录响应（tree b6758b4）

将 PROPFIND/HTML 目录列表从可增长内存 buffer 改为**有界临时文件流式生成 + Content-Length 回传**：内存 O(1)，上限 `MAX_DIR_ENTRIES=20000`、`MAX_DIR_BYTES=8 MiB`、`MAX_DIR_SECONDS=15`，超限返回 `507 Insufficient Storage`，目录扫描跳过 `.e1webd.dir.*` 临时文件。临时文件位于 chroot 根内（相对路径），以 `O_RDWR|O_CREAT|O_EXCL` 打开，响应后 unlink。

### CI 与真机纠偏

- CI `51794806592` 首版全绿；设备真机暴露并修复两个 chroot/流读问题：`/tmp/...` 在 chroot 内不存在、`O_WRONLY` 无法回读，`51795817096` 与 `51796782100` 全绿后部署。
- 备份：`/mnt/sdcard/e1-linux/e1web/backup-20261225-2126-p204-p207/`（旧 `e1webd=bcf59802`，可作回滚点）、`backup-20261225-2148-opt05/`、`backup-20261225-2155-opt05b/`、`backup-20261225-2204-opt05c/`。
- 设备最终 `e1webd=db1eb29505f118baa875f01a596053d9098d467b002046c81f1165f63ce6ad9d`。

### 1k/10k 文件同负载基准（设备临时目录，已清理）

| 负载 | 请求 | 旧版 TTFB / 总耗时 / 峰值 RSS | OPT-05 TTFB / 总耗时 / 峰值 RSS | 响应字节 |
|---|---|---|---|---|
| 1k | PROPFIND | 42.7 / 311.3 ms / ~1 MB | 128.3 / 230.9 ms / 92 KB | 389,465 |
| 1k | GET 目录 | 20.1 / 50.6 ms / <1 MB | 33.6 / 52.9 ms / 800 KB | 47,137 |
| 10k | PROPFIND | 284.9 / 1918.2 ms / ~4 MB | 1178.3 / 1979.9 ms / 796 KB | 3,888,463 |
| 10k | GET 目录 | 131.9 / 241.9 ms / ~1 MB | 254.4 / 361.4 ms / 800 KB | 468,134 |

结论：10k PROPFIND 峰值 RSS 从约 4 MB 降至 796 KB（约 5× 下降），响应字节完全一致；代价是首字节时间上升（先写有界临时文件再发送以保持 Content-Length），总耗时约 +3%。若需更低 TTFB，后续可加显式 chunked 模式并保留当前模式作回退。

### 回归

- WebDAV P0/P2-04：根 PUT 204、deny GET 403、超长 URI 414、根 COPY 409、symlink 触发复制失败 500 且旧目录保留、`KEEP` 在 / `a.txt` 不在、无 `.e1webd.dir.*` 残留。
- selfcheck `17 pass / 0 fail / 2 skip`；e1rs 保持运行，FTP/WebDAV 停止；未重启设备、未改 boot/hook。

## 2026-12-25 · P1-18/P1-19 代码与 CI 完成，待 USB 恢复部署（tree b1b6aa0）

- P1-18：`launcher/run.sh` 的 `cleanup_ui()` 不再 `kill/wait KEEP_PID`，让后台 watchdog 自主完成有界 tail（`E1_KEEP_TAIL=2`、UI 死后不调用 `ensure_bt`）；`launcher/tests/test_run_guard.py` 新增 keeper 存活与结构断言，26 项通过。
- P1-19：新增 `launcher/qml/api-gen.js` 请求代次模块，`launcher/qml/main.qml` 的 7 个服务 GET/POST 对（vmpc/padwolf/ftp/reader/webdav/shuffle/radio）及 `vmpcVolStep` 全部接入；POST 开始与完成各递增代次，旧 GET 与 POST 期间发起的 GET 均不得 Apply。新增 `launcher/tests/tst_api_generation.qml` 并接入 `run-qml-tests.sh`；`run.sh` 同步复制 `api-gen.js` 到运行时目录。
- CI `51876329092` checks + build + e1-binaries 全绿；Python 159 项通过。
- **未部署**：CI 结束后设备重启（`uptime_s=319`），USB adb 未再枚举（`2207:0011` 缺席，LAN 192.168.2.194 在线）。设备仍为旧 `run.sh=0ef4acd0`、`main.qml` 未改；待重新开启 adb 后备份部署并跑 QtTest 双套件。

## 2026-12-26 · ADB 常开 boot hook 与 P1-18/P1-19 真机部署（tree a6e2113）

USB 重新插拔后立即恢复 adb；读取设备证实 `/oem/.usb_config=usb_adb_en+usb_mtp_en`、`UDC=ff400000.usb`、`f1=mtp.gs0`、`f2=ffs.adb`、`adbd pid 751` 均已在位，说明此前“ADB 开关显示已开但仍需拔插”是 **dwc2 UDC/PHY 运行时未重绑**，而非持久配置缺失。`S50usbdevice start adb` 通过 `stop_adb_mtp`（`echo none > UDC` → 重链 f1/f2 → 重绑 UDC）实现软重插；原生设置若只确认 `usb_adb_en` 不清/重绑 UDC，主机就不会重新枚举 `2207:001x`。当前 `idProduct=0x0019`（原生路径直写），不影响 f2 上的 ADB 接口。

### 备份与部署

- `/userdata/system/SogouE1`：旧 `ba46403e` 备份至 `/userdata/system/SogouE1.bak-20261226-0944`（+ `.sha256`），新 `bc517e1c` 在 hook 顶部插入幂等 `ensure_adb()`（检查 `usb_adb_en`、`*/ffs.adb`、`UDC`，缺失时强制 `/etc/init.d/S50usbdevice start adb`；健康态不动 USB），下次 boot/respawn 生效，无需重启。
- `/userdata/system/launcher/backup-20261226-0945-p118-p119/`：旧 `run.sh=0ef4acd0`、`qml/main.qml=262abf98` + `SHA256SUMS`。
- 新部署：`run.sh=5c3ea2a4`、`qml/main.qml=5871676a`、`qml/api-gen.js=7f7bdc58`（新增）。
- 设备当前 e1webd=db1eb295、e1rs=f8b6e767、drumd=30ba7f30 不变；未重启设备、未改 boot 分区/inittab/SogouLunch.sh。

### 真机回归

- `ensure_adb()` 健康态实测 `force_lines` 不变，adb 保持在线。
- QtTest 双套件：`LauncherSwipe 22 passed / 0 failed` + `ApiGeneration 4 passed / 0 failed`，`QML_SUITE_OK`。
- 当前为原生系统页面（`/usr/bin/SogouE1 pid 651`），e1rs 未运行，selfcheck `13 pass / 4 fail / 2 skip` 属原生模式预期；启动器启动后 `run.sh:207` 会复制 `api-gen.js` 到 `/tmp/e1launcher/api-gen.js`。
- 可选未做：启动器 ToolsPage「恢复 ADB」按钮（只强制 `S50usbdevice start adb`、不提供关闭），如需要可与 P2-09/10/11 一起做。

## 2026-12-26 · P2-09/10/11 QML 状态机加固部署（tree 70e3fba）

- P2-09：`api-gen.js` 新增 `isPlainObject`/`stateSchema`，`main.qml` 所有 `*Apply`/`acceptLaunch` 与解析点在 Apply 前校验；字段存在才更新，不再把 `null`/数组/错误类型或 `{}` 误判为停止/清空。`acceptLaunch` 对 start/refresh 要求合法 mode，对 stop 保留 `idle`/空 mode 的既有验收。
- P2-10：VMPC 音量长按 `volRepeat` 在窗口失活、`keyCatcher` 失焦、确认框打开、VMPC 停止时统一停止；新增 `volRepeating`/`confirmOpen` 别名供 QtTest 观测。
- P2-11：`idleTimer` 检测墙上时钟回拨并重建基线；`noteNet()` 拒绝超过当前时间 +2s 的未来活动戳；`used` 不再因负差被钳 0 而长期不触发。
- 备份：`/userdata/system/launcher/backup-20261226-1015-p209/`（旧 `main.qml=5871676a`、`api-gen.js=7f7bdc58`）。
- 最终设备：`main.qml=9a38f9fd`、`api-gen.js=80886e4b`、`run.sh=5c3ea2a4`、`hook=bc517e1c`。
- CI `51880550370`、`51881548198` 全绿；设备 QtTest 双套件 `LauncherSwipe 25 passed` + `ApiGeneration 5 passed`，`QML_SUITE_OK`；Python 160 项通过。未重启设备、未改 boot 分区。

## 2026-12-26 · ADB 冷启动 EBUSY 根因与 hook v3 重试软重插（待重启验证）

重启后 USB 仍未枚举；拔插恢复后读到本次启动日志头两行：

```text
[hook] adb usb function down, forcing S50usbdevice start adb
sh: write error: Device or resource busy
```

证明 hook v2 已触发，但开机早期 dwc2 UDC 忙，`S50usbdevice start adb` 写 UDC 返回 EBUSY 且脚本不报错退出，直到物理拔插才建立主机枚举。hook v2 `bc517e1c` 备份至 `/userdata/system/SogouE1.bak-20261226-1046`（+ `.sha256`）；新 v3 `3b2bd721` 改为**每 boot 一次、等 UDC 节点就绪后最多 4 次重试 `S50usbdevice start adb`**，检测输出含 `Device or resource busy`/`write error` 则 3 秒后重试，成功写 `/tmp/e1-adb-boot-bound` 标记（tmpfs 每 boot 一次），避免周期性断连；`sh -n` 通过。当前设备原生系统、adb 在线，**待用户重启一次验证冷启动无需拔插自动枚举 `2207:001x`**。

### 2026-12-26 · hook v3 冷启动验证失败

用户重启后核实：`uptime_s=249`（新 boot），`lsusb` 仍无 `2207:001x`、`adb devices` 空，LAN `192.168.2.194` 正常。说明 hook v3（`3b2bd721`，4 次 × 3s 重试 `S50usbdevice start adb`）仍未能在冷启动完成 UDC 重绑/主机枚举。待再次拔插恢复 adb 后读取 `/tmp/e1launcher.log` 的 `adb rebind attempt`/`write error` 与 `/sys/class/udc/ff400000.usb/state` 再决定延长等待、等待 UDC 空闲态或改用 extcon/VBUS 侧处理；本轮不再盲改 hook。

## 2026-12-26 · LAN 恢复端点与冷启动 `not attached` 根因（tree 0bc554b）

- 新增 token+CSRF+同源保护的 `/api/usbdiag`（只读 `/oem/.usb_config`、UDC、state、f1/f2、adbd、hook 日志）与 `/api/adb`（`action=rebind|soft_connect`），CI `51889485346`、`51890149125` 全绿；`api.sh=e3000011`。实测未授权 401、无 CSRF 403、bad_action 400；`soft_connect` 在已连接态可免拔插恢复 adb；设备无 `timeout` applet，已改为直接调用 `S50usbdevice start adb`。
- `adb tcpip 5555` 打印 `restarting in TCP mode port: 5555` 但 5555 未监听且 USB 掉线，随后自行恢复；该 Android 4.2.2 adbd 构建无 property 服务，WiFi adb 不可用。
- hook v4 `43408ef2` 在 `S50usbdevice start adb` 成功后增加 `soft_connect` N→Y。自行重启闭环验证（uptime 28s）：`[hook] adb boot rebind ok`、`[hook] adb soft_connect toggled`，但 `/api/usbdiag` 显示 **`udc_state="not attached"`、`idProduct=0x0019`**；LAN `soft_connect` 仍为 `not attached`。证明冷启动失败在 **VBUS/extcon/OTG attach 层**，不是 configfs/UDC 绑定层；需再次拔插恢复 adb 后读 `/sys/class/extcon`、`/sys/bus/platform/devices/ff400000.usb` 等 sysfs，找软件触发 VBUS attach 的入口。

### 2026-12-26 · 冷启动 ADB 最终解决：`otg_mode=peripheral`（hook v6 `3e278d59`）

拔插恢复后对比 sysfs 找到根因：`/sys/class/extcon/extcon0/state` 与 cable.* 全只读，已连接态为 `USB=1 SDP=1 CDP=1`；可写的 `/sys/devices/platform/ff008000.syscon/ff008000.syscon:usb2-phy@100/otg_mode` 接受 `otg|host|peripheral`。冷启动 `otg` 模式下 PMIC `rk816-bat` extcon 未拉高 VBUS，dwc2 UDC 停在 `not attached`，`soft_connect` 无效。写入 `peripheral`（device-only，不等 VBUS）后，LAN `rebind` 在 2 秒内自行恢复 `configured`、adb 在线。

- hook v5 `589066ae` 首次闭环验证：`otg_mode=peripheral`、`udc_state=configured`、主机 `2207:0019` + `9bf85236432e9459 device` 自动枚举；但 4 次 busy 重试日志噪声且延后 12 秒。
- 精简为 hook v6 `3e278d59`：开机写 `peripheral` + 幂等配置缺失兜底（不再 4 次重试/soft_connect）；v5 备份 `/userdata/system/SogouE1.bak-20261226-1158-v5`。
- 第二次重启复验通过：`otg_mode=peripheral`、`udc_state=configured`、主机 `2207:0019` + adb、日志仅一次无害 busy。启动器运行时 `/tmp/e1launcher/api-gen.js=80886e4b`、`main.qml=9a38f9fd`；拉起 e1rs 后 selfcheck `18 pass / 0 fail / 1 skip`（S13 ftp stopped）。
- 备份链：`backup-20261226-1125-api/`、`backup-20261226-1130-hookv4/`、`backup-20261226-1150-hookv5/`、`backup-20261226-1155-hookv5/`。主机临时 `/tmp/e1_recovery_token` 已删除。

## 2026-12-26 · SMC-PAD 真机 BLE 链路核实与 OPT-03 量化（tree a3b460e）

- 设备 `57:05:F9:DA:62:17` 已连接；经 `/api/launch action=start mode=drum` 拉起 drumd `30ba7f30`（dmx 16/16 pads）+ `/tmp/e1-ble-midi-bridge.sh`（`batch=1` AWK，`filter=28279868`），输出至 `/tmp/e1-drum-midi.fifo`。
- 真机抓包 2574 条全部为显式 Note On/Off 对：`808099<note>7f` / `808089<note>40`，Note On=1287、Note Off=1287 完全对称，无半包/丢音；10 秒窗口 105 包（10 p/s），bridge+awk CPU 约 3%，`drumd.log` 无 xrun，LAN `/api/status` 192–271 ms。
- **P1-20 结论**：报告 fixture `80 80 90 3c 40 81 3e 41` 存在编码歧义——`0x81` 与真实 Note Off `0x89` 同属 `0x80..0xBF`（BLE timestamp 末字节与 MIDI channel status 重叠区）；按报告把该区解释为 timestamp 会破坏现有 `80 80 99 3e 7f 89 3e 40` 的真实 Note Off。改动已回退，保持真实 filter；若后续抓到设备实际发出的 running-status + 新 timestamp 样本，再针对性修。
- **P2-12 回归**：bridge cleanup 完整 `80 80 B0 7B 00`（CC123），新增 `test_cleanup_cc123_packet_is_complete`；CI `51895162700` 全绿，Python 162 项通过。
- 当前 drumd+BLE bridge 保持运行以便继续试音；停止用 `sh /mnt/sdcard/e1-linux/e1web/stop-drum.sh`。

## 2026-12-26 · ENG-08 构建环境 digest pin 与构建清单（tree 573e9da）

- `tools/Dockerfile`：`FROM ubuntu@sha256:541f4bc68ba6724c7bbf055e3f8e9fd1be134f690a5521a22e7904249ed82f09`（24.04 OCI 索引），保留 `OLDCRT_SHA256=1c8034d3...` 与 `RUST_TC=1.96.1`；新增 `/opt/e1-build-manifest.txt` 记录 base digest、oldcrt hash、rustc、gcc 与 `dpkg-query -W` 全量包版本。
- `.github/workflows/build-picoloop-e1.yml`：drumd 容器固定 `arm64v8/ubuntu@sha256:f4c51ba054967fd4b06715f1b67078efbe9ca152e8be98d8f3c1f4d08c6042f8`；生成并上传 `E1_BUILD_MANIFEST.txt` 与 `E1_DRUMD_BUILD_MANIFEST.txt`。
- 可复现性声明由“完全 pin”改为准确表述：base digest + oldcrt hash + Rust 版本固定，apt 版本记入清单而非逐包 pin，不承诺跨 apt 更新字节一致。
- CI `51902565734` 全绿（期间修正 Dockerfile RUN 续行与 `bash -lc '...'` 内单引号/变量展开两处问题）；产物 `sha256sum -c SHA256SUMS` 全通过，且与设备已部署二进制逐字节一致：`e1webd=db1eb295`、`e1rs=f8b6e767`、`drumd=30ba7f30`（`e1ftpd=bb8e7d55`）。

## 2026-12-26 · P1-16 安装器持久事务与启动链恢复（tree 5c784e5）

- `launcher/install/install.sh`：备份 `plan.tsv` 增加 `old_sha` 列并在恢复前校验；替换前写并 sync `userdata/e1-install-txn/pending`（含 backup 路径）与逐文件 `progress.tsv`；新增 `recover_pending()` 与 `install.sh --recover` 入口；安装开始自动处理未决事务；EXIT 失败回滚与成功后清理 pending；SIGKILL 后锁持有者 PID 已死时允许恢复/重装立即接管（活进程仍拒绝）。
- `launcher/install/selftest.sh`：3 个 SIGKILL 边界（1、中、末）+ `--recover` 全旧 + 重装全新 + 自动恢复用例；`SELFTEST_OK`；Python 164 项；CI `51906102158` 全绿。
- 设备 boot hook v6 `3e278d59` 备份至 `/userdata/system/SogouE1.bak-20261226-1400-v6`，新 v7 `5e9fce16` 加入 `recover_install()`：启动器/原生之前检查 `pending`，按 `plan.tsv` 校验 `old_sha` 并整包恢复，清除 pending 后启动；当前无未决事务。
- 真机断电持久性另做风险测试，主机 SIGKILL 模拟不替代掉电验证。

## 2026-12-26 · P1-17 蓝牙 bootstrap 与 DRM/退出所有权（tree 691ef0a）

- `launcher/run.sh`：新增 `BT_BOOT_PID` / `ATTACH_PID` 与 `bt_bootstrap_cancel()`；`ensure_bt` 后台启动记录 `BT_BOOT_PID`，`bt_attach` 只记录并复用自有的 `ATTACH_PID`，重试仅杀自有子进程，移除全局 `pidof rtk_hciattach`；`cleanup_ui()` 先取消自有 bootstrap 再进入交接 guard；`UI_UP=1` 从启动 qmlscene 后移至 DRM master 确认后；`HCI_NODE=${E1_BT_HCI_NODE:-/sys/class/bluetooth/hci0}` 便于 stub 回归。
- `launcher/tests/test_run_guard.py`：新增 `BootstrapOwnershipTests`（清理仅杀自有子进程、保留旁路进程、ensure_bt 重试仅杀自有 attach、UI_UP 顺序与无全局 pidof）；29 项通过；Python 165 项；CI `51909036771` 全绿。
- 备份 `/userdata/system/launcher/backup-20261226-1430-p117/run.sh`（`5c3ea2a4`），部署 `run.sh=a1b2430f`；真实射频交接表现待设备验收。

## 2026-12-26 · OPT-01 drumd ALSA avail 调度与短写处理（tree 1e4afc9）

- `drum/drumd.c`：`poll(2)` 超时由 `snd_pcm_avail_update(pcm)` 决定——可用空间小于一个 256 帧块时立即补写，否则仍等最多 20 ms（保留空闲低 CPU）；`snd_pcm_writei` 循环处理短写、`-EAGAIN`、`snd_pcm_recover` 失败打印错误，不再静默丢块；混音与 P1-5 限幅逻辑未改。
- 固定负载 A/B（注入 canonical MIDI 100 hits / 10 s，kit=dmx note 52）：
  - 基线 `drumd=30ba7f30`：hits=100，CPU 41 ticks / 10 s（4%），xrun=0；
  - OPT-01 `drumd=cc5404a7`：hits=100，CPU 43 ticks / 11 s（3%），xrun=0，无 recover failed。
  - CPU 差异在测量噪声内；主要收益为缓冲边界与短写/recover 健壮性。命令到出声延迟未做 ALSA capture 量化。
- 备份 `/mnt/sdcard/e1-linux/drum/backup-20261226-1450-opt01/drumd`（`30ba7f30`）；CI `51910732168` 全绿，Python 166 项通过；测试后已 `stop-drum.sh` 停引擎。
- OPT-02（命令/MIDI 独立线程 + 事件队列）未做，属高侵入音频线程重构，需单独审批与固定负载 A/B。

## 2026-12-26 · 启动器“用户使用中仍自动回原生”修复（tree 08d062b）

- 日志证据：开机发生 3 天级时钟回跳 `idle clock rollback 1798533916->1798268575`，随后 `idle 300s reached (touch=1798268575 net=1798268767 now=1798269067)` while `/tmp/e1-activity` 在退出后仍更新。P2-11 只处理回拨、且 `noteNet()` 把未来戳直接丢弃，时钟偏斜时会把用户活动抹掉导致误退。
- 修复：`api.sh` `/api/radio` 增加 `uptime`（`/proc/uptime`）；`api-gen.js` `stateSchema` 允许数值 `uptime`；`main.qml` 新增 `noteUptime()` 对比 wall/uptime 步长（>5s 判为时钟步进重建基线），`idleTimer` 同时检测前跳与回拨（>5s），`noteNet()` 对未来戳钳到 `now` 而非丢弃，首次到 0 增加 2 秒确认窗口并重查 activity（`idleConfirm`）。
- 备份 `/mnt/sdcard/e1-linux/e1web/backup-20261226-1700-idle/`；设备 `api.sh=40564c80`、`main.qml=6787d880`、`api-gen.js=5c921a49`；CI `51924201351` 全绿，Python 167 项、安装版 QtTest `27+5 passed`，`/api/radio` 实测返回 `uptime=6818`。

## 2026-12-26 · 方案 A：E1 无头 RemoteFM1 面板 + LAN 网页（tree a451774）

- `remote-fm1/e1_remotefm1.c`：C99 无头面板核心，维护 240×240 BE RGB565 面板，调用 RemoteFM1 `rfm_screen_encode` 生成 TILES 差分，用 `rfm_tiles_apply` 做参考解码校验；单线程 poll HTTP/SSE 服务（0.0.0.0:18098），`/stream` 推送 `event: tiles`（hex  Bodies），`/event` 接收 key/knob 控制，`/status` 统计；读取 `/tmp/e1-drum-midi.fifo` 的 canonical BLE-MIDI 点亮琴键；token+`X-E1-Request: 1`+同源校验。
- `remote-fm1/web/index.html`：浏览器 240×240 canvas + PROTOCOL section 3 TILES 解码（RAW/FILL/PAL/RLE/COPY）、SSE 订阅、指针按键/旋钮回传、停止按钮。
- `.github/workflows/build-picoloop-e1.yml`：固定检出 `dororo42/RemoteFM1@ef126587`，在 arm64 Ubuntu 16.04 容器编译 `e1-remotefm1`（含 `screen.c`/`codec.c`/`tiles_ref.c`，glibc≤2.26 门禁），随 `e1-aarch64-binaries` 上传。
- 启动器：`HomePage.qml` 压缩为 5 行新增 RemoteFM1 行；`main.qml` 状态/切换/8s 轮询；`api.sh` `/api/remotefm`（token/CSRF/同源/`note_activity`）与 drum/synth 启动互斥；`remotefmctl.sh` 后台启动停止、逐行 key=value；`targets.conf` 增加脚本与网页条目。
- 备份 `/mnt/sdcard/e1-linux/e1web/backup-20261226-1800-remotefm1/`；设备 `e1-remotefm1=49b8ba20`、`index.html=f7f9e867`、`remotefmctl.sh=6e09d631`、`api.sh=81ccd99f`、`main.qml=ff3fef32`、`HomePage.qml=d26f4f97`。
- CI `51930103064`、`51931623094`、`51932653972`、`51933368908`、`51934048689` 全绿；Python 169 项、安装版 QtTest `29+5 passed`。
- 真机 E2E：`/api/remotefm start` 返回 running/pid/url；SSE 首帧 10386 hex；`/event key=3&down=1` 后 `events=1`、`decode_errs=0`；`/api/remotefm stop` 干净退出。测试后已停止，等用户从启动器按钮启动。
- 后续：接入真实固件核心（目前为内置 FM-1 面板演示模型）与音频输出（当前仅点亮琴键，未占用 ALSA）。

## 2026-12-26 · RemoteFM1 LAN 免 token、按钮第 2 位、仅端口显示与 idle 活动修复（tree 151cb14）

- 用户报告 `192.168.2.194:18098` 显示 `bad token`，且启动器再次自动回原生：日志 `idle 300s reached (touch=... net=0 now=...)` 表明 18098 从未写 `/tmp/e1-activity`，启动器 8s/3s 轮询读不到活动。
- `remote-fm1/e1_remotefm1.c`：`note_activity(fd)` 对非 loopback 客户端请求原子写 `/tmp/e1-activity`（支持 `E1_ACTIVITY_FILE`），与 `api.sh note_activity` 同源；bare URL 免 token（带 token 时仍校验），写操作沿用 `X-E1-Request: 1` + Origin==Host 同源门禁；新增 `POST /stop` 供网页停止按钮调用。
- `remote-fm1/web/index.html`：移除全部 token 依赖，SSE `/stream`、事件 `/event`、停止 `/stop`。
- `e1web/remotefmctl.sh`：`url()` 返回 `http://<ip>:18098/`（无 token），不再要求 token 文件存在。
- `HomePage.qml`：RemoteFM1 行移到第 2 位（Drummer 48 / RemoteFM1 96 / VMPC 144 / Shuffle 192 / Padwolf 240，均 44px 高）；`main.qml` `remoteFmAddr()` 固定返回 `:18098`（与其他行同款，仅端口不显 IP）；时钟步进重建基线时保留 10s 内最近 `lastNet` 并立即 `radioGet()`。
- CI `51940299561` 全绿，Python 169 项、安装版 QtTest `29+5 passed`。设备 `e1-remotefm1=591429da`、`index.html=f27fa5c3`、`remotefmctl.sh=95be8ac0`、`main.qml=6b0d1547`、`HomePage.qml=196e96e2`。
- 真机 E2E：bare `/` 返回 HTML（无 token 字样）、bare `/stream` 首帧 10386 hex、`/event` events=1 decode_errs=0、`/tmp/e1-activity` 与 `/api/radio` 同步为 `1798284441`、`POST /stop` 干净退出。测试后已停止。

## 2026-12-26 · 修复网页仅显示方框（多 TILES 体解析）（tree 87d5b35）

- 现象：用户打开 `http://192.168.2.194:18098/` 只看到一个边框方框。真机抓首帧确认 SSE 一个事件内含 **6 个连续 TILES 体**（5190 字节），仅最后一个 `flags END=1`；旧 `applyTiles()` 把整段当成一个体，读首体 `flags=0`，从未调用 `paint()`，canvas 全黑。
- 修复：`remote-fm1/web/index.html` 的 `applyTiles()` 改为 `while (pos + 4 <= b.length)` 逐体解析 RAW/FILL/PAL/RLE/COPY，仅在 `flags & 1` 时 `frames++; paint()`。
- 验证：CI `51942825245` 全绿、Python 169 项；用设备实际返回的 HTML + 真机首帧在 Node 中运行解码：`frames=1, errs=0, painted_px=57600, distinct_colors=8`。设备 `index.html=232b56f5`，测试后已停止引擎。
- 后续方向核实：RemoteFM1 `WEB-PLAN.md` 明确固件切换与操控主要在网页端（`engine.load/panel/screen/leds/midiIn/flash` 在 AudioWorklet 内运行，21 native WASM 核 + `.rfm1` + `.fwsc` 目录）；当前 E1 18098 仅为 TILES 查看器 + 事件回传，尚无固件切换/核心引擎，下一步应让浏览器跑核心、E1 做 I/O 桥。

## 2026-12-26 · 方向纠正：E1 无头运行固件核心，网页仅固件列表/切换（用户确认）

- 用户明确纠正：此前「浏览器跑固件核心、E1 做 I/O 桥」与初始要求不一致。正确方向为：
  1. **E1 无头服务端运行 RemoteFM1 固件核心**；
  2. 网页端核心需求是**固件列表与切换**，选好后网页可关闭；
  3. 切换后 E1 **独立运行**，通过**音量加减键或触摸翻页**选中/切换固件，无需网页；
  4. 网页端操控需求重要性往后排。
- 现状核实：当前 `e1-remotefm1` 仅为内置演示面板 + TILES/SSE 传输层，**未实现 E1 侧固件核心加载与切换**，也未接音量键/触摸翻页；需要后续实现 E1 侧核心 runner（如 `.rfm1`/WASM 经 wasm3 或原生核心）与设备端固件列表 UI。
- UI 参考核实（上游现成，非从零设计）：
  - `/home/doro/RemoteFM1/web/site/`：`index.html`、`css/site.css`、`css/fw-browser.css`、`js/fw-browser.js`、`js/library.js`、`js/theme.js`、`data/fw-catalog.json`、`img/tiles/*.png`、OFL 字体（GPL-3.0-only，部分模块 MPL-2.0）；
  - `/home/doro/RemoteFM1/design/standalone-mockup/`：作者批准的 480×480 = **240×240 面板 2×** 原型（Jersey10 OFL 像素字体、8 套主题色板、各视图 sprite，对应 E1 设备端列表/翻页 UI）；
  - `Quixotic7/RemoteFM1Android`（GPL-3.0-only）：`ui/FirmwareSidebar.kt`、`firmware/FirmwareListing.kt`、`firmware/FirmwareThumbs.kt`、`ui/faceplate/*`、`ui/theme/Theme.kt`（固件列表/缩略图/主题参考）。
- 授权：复用 GPL-3.0-only 的网页/目录代码需 E1 侧分发兼容 GPL-3.0 并提供源码与署名；MPL-2.0/OFL 素材按文件署名即可。

## 2026-12-26 · 需求优先级再纠正（用户确认）

- 上一条「选好后 E1 通过音量键/触摸翻页独立操作」表述有误。正确语义与优先级：
  1. **E1 无头服务端运行 RemoteFM1 固件核心**（架构不变）；
  2. **第一优先：网页端实现固件列表与切换**（网页核心需求）；
  3. **第二优先：E1 设备端独立固件选择页面**（音量加减键或触摸翻页选固件），它与网页端切换是两条独立路径，而不是「网页选好之后的后续操作」；
  4. **第三优先：网页端操控**（重要性往后排）。
- 因此当前 `e1-remotefm1` 的演示面板与 TILES/SSE 仅作传输层占位；后续应先做网页端固件列表/切换（复用上游 `web/site` 固件浏览器 UI 与目录），再做 E1 设备端固件选择页面，最后才是网页操控。

## 2026-12-26 · E1 本地固件库 + 网页端固件列表/切换/库更新（tree a27876c）

- 按优先级第一项落地：E1 本地固件库 `/mnt/sdcard/e1-linux/e1web/remotefm1/`（`catalog.json` 63 项，`tiles.png` 66 张上游 240×240 缩略图压成 96px 可变高度瀑布流雪碧图，`fw/` 本地固件目录，`site.css`/`fw-browser.css` 上游 GPL-3.0-only 样式与 `LICENSES.txt` 署名）。
- UI：上游 warm-dark 主题 + 瀑布流（`columns:5 136px`），缩略图下方名称居中，当前固件名称高亮；提供「固件库」「面板预览」「固件库更新」三页。
- 网页端库更新（E1 无外网，浏览器拉取/选文件后 POST 落盘）：`POST /library/catalog`（浏览器从上游 GitHub 同步目录或导入 JSON）、`POST /library/tiles`（导入 PNG 雪碧图）、`POST /library/fw`（`X-E1-Fw-Id`/`X-E1-Fw-Format` 导入 `.rfm1`/`.fwsc` 到 `fw/`），`GET /library` 统计；`POST /firmware id=<id>` 切换当前固件并刷新 E1 面板主题，`GET /firmware` 返回目录与 `X-E1-Active-Firmware`。
- C 侧修正：动态请求缓冲至 16MB、非阻塞写 `EAGAIN` 重试、静态路径去掉前导 `/`、逐体 TILES SSE 与 `note_activity` 保活保持。
- 真机 E2E：静态资源全 200（含 52KB CSS、677KB 雪碧图）、切换 `fizz` 后 `/status.firmware=fizz`、SSE 10548 hex、`/library/catalog` 与 `/library/fw` 更新成功、`/fw/e2etest.rfm1` 回读一致、`/stop` 干净退出；CI `51949077217`、`51950013515`、`51951466883`、`51952393338`、`51953235764` 全绿，Python 169 项、安装版 QtTest `29+5 passed`。
- 设备最终：`e1-remotefm1=2eac09df`、`index.html=a6064180`、`catalog.json=8ad12211`、`tiles.png=62130778`；测试后已停止。
- 注意：当前切换更新 E1 面板状态/主题与本地库，**真实固件核心 runner（在 E1 上加载并执行 `.rfm1`/`.fwsc`）尚未接入**；E1 设备端独立固件选择页（音量键/触摸翻页）与网页操控仍排在其后。

## 2026-12-26 · 固件库更新对齐 Android 与网页蓝牙连接（tree b86c64a）

- 固件库更新显示修复：参考 `Quixotic7/RemoteFM1Android` 的 `FirmwareFeeds.kt` / `GetFirmware.kt` / `FirmwareCenter.kt`，网页「固件库更新」改为多 feed 合并（`remotefm1.com/catalog.json`、RemoteFM1FW releases/latest、RemoteFM1FW catalog、RemoteFM1 site catalog），显示 `目录 N 项 · 已安装 I · 可更新 U · 本地固件 M 个` 与每行 `Install/Installed/Update` 徽章、安装/更新按钮与「更新全部」进度；`GET /library/state` 返回本地 `.meta`（id/version/sha256/bytes），`POST /library/fw` 支持 `X-E1-Fw-Version`/`X-E1-Fw-SHA256` 原子落盘并按版本比较。
- 网页蓝牙连接（参考 drummed `api.sh /api/bt` 与 `e1-ble-midi-bridge.sh`）：18098 新增 `/bt`、`/bt/devices`、`POST /bt` 回环代理到 18080 `/api/bt`（避免跨域）；`remotefmctl.sh` 启动/停止 BLE MIDI bridge（写 `drum-bridge.pid` 以被 `api.sh` 识别为 `bridge:yes`），SMC-PAD MIDI 经 `/tmp/e1-drum-midi.fifo` 点亮 E1 面板；网页「面板预览」增加蓝牙状态/扫描/连接/断开卡片。
- C 侧修正：非阻塞写 `EAGAIN` 重试、静态路径前导 `/`、meta sha256 短路、bridge 强制清理。
- 真机 E2E：`/api/bt` 代理 `bridge:yes`，`/bt/devices` 返回 SMC-PAD `57:05:F9:DA:62:17`；导入 fizz 旧版→`updates:1`，导入当前版→`updates:0`，`.meta` 含 `sha256:deadbeef`；切换 fizz、SSE 10548 hex、`/stop` 与 bridge 清理全部通过。
- CI `51955712805`、`51956683852` 全绿；Python 169 项、安装版 QtTest `29+5 passed`；设备 `e1-remotefm1=89db16a0`、`remotefmctl.sh=19c68386`、`index.html=bcdc4b48`，测试后已停止。

## 2026-12-26 · 瀑布流滚动/重叠修复、8bit 帝国 Logo、面板预览首页（tree 4ed8109）

- 滚动与图片裁切根因：上游 `site.css` 设 `body{overflow:hidden}` + `height:100dvh`；覆盖为 `html,body{height:auto;min-height:100dvh;overflow:auto;touch-action:pan-y}`、`main{padding-bottom:48px}`。
- 面板预览/库更新元素重叠根因：上游 `site.css` 的 `.card{height:60px;display:flex;flex-direction:column}` 与 `.row{min-height:46px;justify-content:space-between}` 同本页类名冲突；本页所有自定义类加 `e1` 前缀隔离并显式 `height:auto;display:block;cursor:default`，`.e1side` 改响应式 `grid-template-columns:repeat(auto-fit,minmax(260px,1fr))`。
- 无缩略图固件（37 项）生成 `logos.png`：96px 可变高度雪碧图，8bit 像素字 + 皇冠 + 金色双边框 + 暗黑帝国 dithering，名称居中；`catalog.json` 增加 `logos` 坐标映射，C 侧增加 `GET /logos.png` 与 targets.conf 条目，LICENSES.txt 补充本地生成署名。
- 页面结构：「面板预览与库更新」移到首位且为默认主页，「固件库」标签右移；库更新卡片置于预览之下；启动时调用 `loadCatalog(); btPoll(); loadLib();`。
- 真机 E2E：默认面板首页、滚动与前缀样式生效、63 目录 / 66 缩略图 / 37 Logo、`/logos.png` 200、`/bt` 与 `/library/state` 200；CI `52031607090` 全绿，Python 169 项、安装版 QtTest `29+5 passed`。设备 `e1-remotefm1=8c78e13e`、`index.html=7ce3db7b`、`catalog.json=21b9049a`、`logos.png=966619d0`。

## 2026-12-27 · 滚轮兜底、面板状态更新/安装按钮与页头/蓝牙排布（tree 98c69ef）

- 滚轮：`html,body{height:auto !important;overflow-y:auto !important}` + 显式 `wheel` 兜底监听（`.e1liblist`/`pre` 内部滚动除外）。
- E1 面板状态卡：显示当前固件名与版本号（含 `Installed/Update` 提示），新增【更新当前固件】（无上游下载源时先同步 feeds 再下载安装）与【安装新固件】（切到固件库标签供选择）。
- 蓝牙模块：设备列表 `#btdev` 独占一行、宽度 100%；【扫描】下移与【连接】【断开】同排等宽。
- 页头：连接状态 `#conn` 移到 `RemoteFM1 · E1` 下方；标签「面板预览与更新」与「固件库」上下排列，面板预览为默认首页。
- CI `52033145590`、`52033788796` 全绿，Python 169 项、安装版 QtTest `29+5 passed`；设备 `index.html=0c87fddc`，其余资产不变。

## 2026-12-27 · 单页收敛：搜索/分类标签置于列表上方，点选切换固件（tree 76504e7）

- 取消「固件库」页面及「面板预览与更新」标签按钮，收敛为单页；页头仅保留品牌与下方连接状态。
- 预览页下方列表上方新增搜索框与分类标签 `All / Groovebox / Chords / Synth / Drums / Other`；列表行显示缩略图（上游 tiles / 8bit 帝国 Logo）、名称、版本、作者、状态徽章及安装/更新按钮。
- 列表行点选调用 `POST /firmware id=<id>` 切换当前固件（行内安装/更新按钮 `stopPropagation`），当前行高亮并同步页头状态与面板版本显示。
- 固件库更新（同步 feeds、更新全部、手动导入、日志）仍在列表下方；滚轮、蓝牙模块、8bit Logo 与 `e1*` 样式隔离保持。
- 真机 E2E：单页结构与标签顺序、amb↔fizz 切换、SSE 11040 hex、设备提供 JS 解码 `frames=1/errs=0/painted_px=57600`；CI `52034875981` 全绿，Python 169 项、QtTest `29+5 passed`。设备 `index.html=47b5845f`。

## 2026-12-27 · 面板按钮收敛与列表去缩略图（tree bc01a7b）

- E1 面板状态三按钮同一行且等宽：【停止】置首（原「停止引擎」）、【更新固件】（原「更新当前固件」）、【安装新固件】。
- 固件列表行去掉缩略图（仅名称/版本/作者/状态徽章/安装或更新按钮）；移除「缩略图雪碧图」导入行与处理器。
- 「缩略图雪碧图」释义：把 66 张上游缩略图与 37 张本地 8bit 帝国 Logo 拼成 `tiles.png`/`logos.png` 两张大图，配 `catalog.json` 坐标以单文件部署；不是单张缩略图，列表去图后已不再在页面使用（服务端 `/library/tiles` 与静态路由保留）。
- CI `52036405648` 全绿，Python 169 项、QtTest `29+5 passed`；设备 `index.html=12e11210`。

## 2026-12-27 · E1 接入真实 .rfm1 核心（wasm3）与音频卡顿修复（tree 62465d3+）

- `remote-fm1/e1_core.c`：E1 侧 `.rfm1` 核心宿主，wasm3 v0.5.0（FM1VST `b76c291a` 内置 MIT 源码）解析/链接/编译，ABI 6 布局校验、WASI 导入、`options/init/tick/frame/idle/audio` 设备时钟与 flash 持久化；`e1_remotefm1.c` 在启动时及 `POST /firmware` 时加载 `fw/<id>.rfm1`，面板 LCD（BE RGB565）直接喂入现有 TILES/SSE，按键/旋钮/BLE MIDI 转发到核心。无 `.rfm1` 时回退演示面板。
- CI 在 arm64 Ubuntu 16.04 容器编译 12 个 wasm3 源文件 + `e1_core.c` + ALSA（`libasound2-dev`，`-O3`，glibc≤2.26 门禁）。
- 设备目录合并 140 项（63 基础 + 85 已安装 `.rfm1` + 80 个上游下载链接），`【固件项目】`按钮打开当前固件 `site/source/repo` 页面。
- 音频卡顿根因与修复：① 44.1kHz→`default` 触发 `plug+speexrate_medium+softvol+dmix`（硬件 48kHz）软件重采样 → 改为 C 线性重采样直出 48000Hz；② dmix 固定 4096 帧仅 85ms 缓冲 → 直开 `hw:7,0,0` loopback 设 24576 帧（0.5s）深缓冲、非阻塞写入、核心线程 `SCHED_FIFO`；③ wasm3 `-O2`→`-O3` 使 `step_us` 从 19190µs 降至 ~1119µs；④ 播放期周期写 1MB flash 造成 300–800ms 尖峰 → 仅卸载时保存；⑤ xrun 恢复限速（100ms）。`/status` 增加 `core/xruns/step_us/max_us/audio_us/slow/max_ms/fifo`，网页性能不足时提示。
- 真机 E2E：`386dx` 连续 10s `xruns=0`、`decode_errs=0`、`step_us=1119µs`、`audio_us=8µs`、`fifo=1`；`cs1` 从 1233 xrun/8s 降至 13；`386dx/a22/amb` 切换与按键转发正常；SSE 真实画面帧 27822 hex。CI `52040790142`、`52045383412`、`52049729702` 全绿，Python 169 项、QtTest `29+5 passed`。
- 设备最终：`e1-remotefm1=e1b07f32`、`index.html=b17fdcbc`、`catalog.json=a33e45ee`。**RK3308 wasm3 解释器算力有上限**：`386dx` 可实时无 xrun，个别重核心（cs1/dinghyfw）`step_us>1ms` 仍偶发 xrun，网页会显示性能不足提示，需选轻量固件或更快的原生核心方案。

## 2026-12-27 · 卡顿最终定稿（tree 93bf018）

- 最终修正：loopback `hw:7,0,0` 缓冲从 24576 帧加深到 **65536 帧（1.36s，period 4096）**；追赶实时时钟时跳过一半 `rfm1_idle` 省算力；非阻塞 ALSA 写入 + xrun 恢复限速 100ms。
- 真机 40 秒连续播放 `386dx`：**`xruns=0`、`step_us=996µs`（<1ms 实时线）、`audio_us=7µs`、`decode_errs=0`、`fifo=1`**；此前 10s 为 1119µs/xruns=0，长时 1.36s 缓冲进一步消除累积 xrun。
- 设备 `e1-remotefm1=5d1bd15b`、`index.html=b17fdcbc`、`catalog.json=a33e45ee`。CI `52051375987` 全绿。重核心仍受 RK3308 wasm3 算力上限约束，网页显示性能不足提示。

## 2026-12-27 · 列表状态标签、更新tag/停止与 Matrix TE glitch 预览（tree fdff180）

- 固件列表标签组新增 `Install / Installed / Update`（含数量）状态筛选，与 `All/Groovebox/Chords/Synth/Drums/Other` 分类标签并存；行内徽章保留。
- 「更新全部」后新增「更新tag」：只下载安装当前分类+状态+搜索筛选出的固件；进度条旁同一行加「停止」，通过 `g_cancel_update` 中止批量循环。
- 无上游缩略图的固件（使用本地 8bit 名称 Logo 的 37 项）在面板预览位置覆盖 Matrix TE 风格画面（深网格 + 11 LED + 顶栏），GAIN/TONE 行及其下方方格行统一替换为居中固件名称，统一 `var(--ui)` 字体与 RGB 分离 glitch 抖动动画。注：设备无 `/data/webdav/REMOTE FM1 Matrix TE Interface (1).html`，为自包含实现，用户提供原文件后可逐像素对齐。
- 真机 HTML 校验全通过；CI `52053049104` 全绿。设备 `index.html=86af11ac`。

## 2026-12-27 · 接入用户 WebDAV Matrix TE 原文件作无缩略图固件预览（tree 4e6aa47）

- 定位 `/data/webdav/REMOTE FM1 Matrix TE Interface (1).html` 在**本机** `/data/webdav/`（E1 设备上无此路径），35,915 B；生成离线自包含 `remote-fm1/web/matrix-te.html`（去 Tailwind CDN/Google Fonts，内联所需 utility CSS，统一 `var(--ui)` 字体）。
- 隐藏原文件 `#paramsContainer`（GAIN/TONE/LEVEL/MIX 推子行）、`#fxChainContainer`（6 方格行）与 FX 标签；在原位插入 `#fwname`：由 `?name=` 传入当前固件名，居中显示 + RGB 分离 glitch 抖动。
- `index.html` 预览位以 `<iframe id="matrix">` 载入 `/matrix-te.html?name=<固件名>`，仅对无上游缩略图（使用本地 8bit Logo 的 37 项）显示；C 增加 `GET /matrix-te.html`，targets.conf 与 LICENSES.txt 同步。
- 真机校验：iframe/src、隐藏两行、glitch、离线化全通过；CI `52054856634` 全绿。设备 `e1-remotefm1=92e93fde`、`index.html=d0b666cc`、`matrix-te.html=953cddb5`。

## 2026-12-27 · Install 标签失败根因与最终 UI 收敛（tree f21ea69）

- **Install 失败根因**：此前合并目录只给已安装项补 `download`，55 个未安装项无 `download.url`，所以点安装/更新tag 必然失败；现用上游 RemoteFM1FW release 313 个资产为全部 336 项补齐下载链接与 SHA-256（未安装 251 项中 233 项可装），列表 `Install` 标签只计入可安装项。
- 面板状态删除【更新固件】（保留【停止】【固件项目】）；蓝牙标题去掉「（SMC-PAD · 参考 drummed）」；Matrix TE 预览增加父页面居中 glitch 名称覆盖层 `#mxname`（AMB-1 等无缩略图固件必显示名称），iframe 加 `pointer-events:none` 保证面板按键透传；补回误删的 wheel 兜底。
- 发声说明：`POST /firmware` 会加载已安装的 `fw/<id>.rfm1` 真核心并自动播放（不是后台测试），按【停止】即结束引擎与音频；残余卡顿来自 RK3308 wasm3 解释器算力上限（`step_us≈1000µs`，长时仍累积 xrun）。
- 真机校验：336 目录/313 下载、无 updcur/参考文字、mxname 与 wheel 全通过；CI `52058095188` 全绿。设备 `index.html=91a73829`、`catalog.json=e41ffa6f`。

## 2026-12-27 · 主页五主题切换（tree 8560b44）

- 页头标题行最右侧新增 `#themeBtn`（`margin-left:auto`），按钮显示当前主题名，点击循环切换：**深色 → 8bit → 赛博朋克 → 黑客帝国 → 浅色**，选择持久化到 `localStorage['e1_rfm_theme']`。
- 五个 `:root[data-theme=...]` 变量组覆盖 `--window/--surface/--raised/--well/--border/--text/--row-text/--muted/--accent/--on-accent/--accent-soft` 与 `color-scheme`；8bit/黑客帝国使用等宽字体与直角像素边框，赛博朋克加霓虹描边。
- 真机校验：按钮位于页头最右、五主题与持久化全通过；CI `52058831975` 全绿。设备 `index.html=6c9b5255`。

## 2026-12-27 · 安装双源回退与 Matrix TE 波形区名称定稿（tree 29ddf1a）

- 安装失败双层根因：① 早期目录未安装项缺 `download.url`；② 改 `/fw-cache/` 同源缓存后缓存未就绪导致 404。现 `installFw` 双源回退：优先 `/fw-cache/<file>`，失败自动回退 `upstream_url`（RemoteFM1FW release 资产），并把具体失败来源写入 `#libmsg`。
- CI 新增下载 313 个 `.rfm1` 资产并上传 `e1-fw-cache` artifact（225MB）；本机代理下载该 artifact 过慢，尚未推入 E1 `/fw-cache/`，当前实际安装走上游回退；缓存就绪后自动变为同源秒装。
- AMB-1 性能：实测 `step_us=1684µs`、`xruns=17/8s`，帧率 15→33ms 无效（瓶颈在 tick/audio），RK3308 wasm3 解释器确实无法实时运行 AMB-1，网页「性能不足」提示准确。
- Matrix TE 修正：MATRIX_OD 行保持原样；`#scopeName` 以 MATRIX_OD 同款字体居中覆盖在波形区中间，带 RGB 分离 glitch 动画。
- 真机验证：fallback/404/336 目录/313 upstream_url/Matrix TE 全通过；CI `52063067809` 全绿。设备 `e1-remotefm1=6713ffed`、`index.html=f2c2d602`、`catalog.json=8e24b9c6`、`matrix-te.html=1819322c`。

## 2026-12-27 · Matrix TE 名称下移 1/4 波形高度（tree f6c5733）

- `#scopeName` 由 `inset:0` 改为 `left:0;right:0;top:50%;bottom:0`，名称中心由波形区 50% 下移至 75%（下移 1/4 波形区高度），保留 MATRIX_OD 同款字体与 glitch 动画；CI `52064251494` 全绿，设备 `matrix-te.html=b74da29f`。

## 2026-12-27 · 性能不足专项：分项耗时定位与减负（tree 772ba46）

- 分项诊断：`/status` 新增 `tick_us/frame_us/waudio_us/tick_n/frame_n/audio_n`；wasm3 编译加 `-flto`。
- 瓶颈定位：`waudio_us` 主导（`AMB-1` 原 14628µs/step、`386dx` 1595µs/step），核心是 `rfm1_audio` 在 RK3308 wasm3 解释器上的合成算力超出实时预算；`frame` 每次约 15–20ms。
- 减负优化：`rfm1_frame` 15ms→33ms→50ms，面板 TILES 快照 33ms→66ms（15fps），非阻塞 ALSA + 1.36s 深缓冲 + SCHED_FIFO。实测 `386dx` `waudio_us 1595→554µs`、`step_us=1017µs`、`xruns=0`；`AMB-1` `waudio_us 14628→1614µs`、`step_us≈1995µs`、`xruns=19/10s`，仍约 2× 慢于实时。
- 结论：解释器层面已压到极限；AMB-1 彻底实时需 AOT/JIT（WAMR AOT 或 wasm2c 交叉编译）或 arm64 原生核心。CI `52067924153` 全绿，设备 `e1-remotefm1=3f826715`。

## 2026-12-27 · 核实外部报告并优化性能方案

核实对象：`/home/doro/reports/202612271453-zhipu-按建议，重新给出可实施的详细方案，md格式-turn-2msg.md`（GLM v1.0「RemoteFM1 Core on Sogou E1：可实施优化方案」）。

### 核实结论（与真机/仓库对照）

| 报告论点 | 核实结果 |
|---|---|
| 「先换原生 ARM64 `fm1core`，停止 wasm3」 | **无现成产物**：FM1VST 仓库只有 `core-api/fm1core.h` 与 x86-64 patch，无 arm64 Linux 原生 core 源码；E1 上 313 个固件全是 `.rfm1` WASM。该步不能直接执行，需 AOT/移植 PoC。 |
| 「ALSA `hw:0,0` 44.1kHz/512 帧」 | **与现状不符**：`hw:0,0` 由 SogouE1 loopback 守护进程 pid 633 占用，48kHz/1024/4096；我们的宿主写 `hw:7,0,0` loopback 48kHz/4096/65536（1.36s）。直开 `hw:0,0` 需停掉该守护进程并另接音量控制。 |
| 「解释器约慢 12.5×」 | 为上游 Xeon 对原生核的参考值；实测经减负后 `386dx step_us=1017µs`（≈1× 实时、xruns=0），`AMB-1 step_us≈1995µs`（≈2× 实时）。 |
| 「core worker + ring buffer 与 ALSA 解耦」 | **成立且未做**：当前核心线程直接非阻塞 `snd_pcm_writei`，长时仍有偶发 xrun，这是可立即落地的改进。 |
| 「UI 限帧 ≤30fps / 无浏览器在 E1」 | **已满足**：TILES 15fps；网页在手机/PC 浏览器，E1 无浏览器。 |
| 「BLE 用原生 C/Rust GATT 替换 shell/awk」 | 成立，当前 BLE 桥为 shell/awk/gdbus，属后续隔离项。 |
| 「Rust 只做宿主/IO/控制，DSP 保持 C/C++」 | 认同，与当前 C 宿主 + wasm3 路线一致。 |

### 优化后的分阶段方案

- **阶段 A（立即，低风险）**：保留 `.rfm1` wasm3，采纳报告的解耦思想——核心线程只渲染进 **worker→ALSA ring buffer**（如 8192 帧立体声），独立高优先级 ALSA 线程只拷贝，欠载时静音/重复填充；保留 1.36s 深缓冲兜底。目标：`386dx` 5 分钟 `xruns=0`，`AMB-1` 消除 xrun 风暴并量化残余。
- **阶段 B（根治 PoC）**：**WAMR AOT 或 wasm2c 交叉编译**（CI 预编 arm64 原生码，复用 WASI + ABI 6 导入），先只验证 `amb-1.3.3.rfm1`：`step_us<1000µs`、5 分钟 `xrun=0`；成功再扩展到 313 资产。原生 core 移植仅作 AOT 失败后的兜底。
- **阶段 C（隔离与 ALSA 澄清）**：确认是否停掉 pid 633 直出 `hw:0,0`（需同时接音量）或继续 loopback `hw:7,0,0`；BLE 桥原生化可选。
- **阶段 D（验收）**：1/8/16/32 键和弦 5/30 分钟压测（`.rfm1` 无 polyphony 参数，用 `POST /event` 多键模拟），记录 `xruns/step_us/render_max/CPU`，保留 `remotefmctl.sh stop` + 备份 SHA256 回滚。

## 2026-12-27 · 阶段 A 完成：核心与 ALSA ring buffer 解耦（tree d514963）

- `e1_core.c` 新增 16384 帧 ring buffer 与独立 SCHED_FIFO(20) ALSA 消费线程，核心线程 SCHED_FIFO(22) 只渲染并 `rb_push`；ALSA 欠载时补静音并计 `silence`，满环丢最旧并计 `drops`，`/status` 暴露 `silence/drops`。预填充 4096 帧（85ms）后再启动消费线程。
- 真机 20s：`386dx step_us=938µs/xruns=0/drops=0/silence=775`；`AMB-1 step_us=1755µs/xruns=0/drops=0/silence=1301`。相比阶段 A 前（`AMB-1 xruns=19/10s`），**xrun 风暴已消除**，代价是核心算力不足时以静音替代爆音；AMB-1 仍需阶段 B（WAMR AOT / wasm2c）根治。
- CI `52078455556` 全绿，设备 `e1-remotefm1=68345595`。

## 2026-12-27 · 安装失败根治：CORS 镜像三级回退（tree 4d49451）

- 根因确证：GitHub release 资产 302 到 `release-assets.githubusercontent.com`，最终响应**无 `Access-Control-Allow-Origin`**，浏览器从 `http://192.168.2.194:18098` `fetch()` 必被 CORS 拦截；`/fw-cache/` 未填充时 404，故更新/安装全部失败。
- 修复：`installFw` 三级回退 `/fw-cache/<file>` → `https://gh-proxy.com/<github_url>` → `https://gh-proxy.org/<github_url>`（两者均返回 `Access-Control-Allow-Origin: *`）；目录 313 项补 `upstream_url`/`upstream_url2`，`$('sync').onclick` 同步写入双镜像；SHA-256 校验保持，镜像内容不可篡改。
- 端到端验证：`after_images-3.11.rfm1` 同源 404 → `gh-proxy.com` CORS `*` 200 → SHA-256 一致 → `POST /library/fw` 成功；期间设备 `local_fw` 63→86（用户浏览器并发安装亦已成功）。
- 真机 `catalog.json` / `index.html` 已部署；CI `52082550935` 全绿。后续若推入 CI 的 `e1-fw-cache` artifact，第一级同源即秒装。

## 2026-12-27 · 状态标签冻结修复 + 新方向（无头/MIDI）+ AOT PoC 成功（tree dc26ed7）

- **Install/Installed 数字冻结根因**：`GET /library/state` 响应缓冲仅 8192 字节，安装超过约 65 个固件后 JSON 被截断，浏览器 `r.json()` 抛错导致 `loadLib()` 不更新 `INSTALLED`，标签计数与状态停摆。修复为动态 64KB 缓冲 + 分段写出 + `Content-Length = len + 23`（前缀 20、后缀 3）。真机验证：322 项完整 JSON，`Installed=300/Update=22/Install=21/Catalog=336`，标签随安装实时变化。
- **按 202612271723 报告核实后调整方向**：E1 并不跑浏览器/QML 预览（浏览器在手机/PC），但 E1 在 0 SSE 客户端时仍每 66ms 做 TILES 编码；新增 `POST /preview mode=headless|tiles` 与 `g_headless`，无客户端或显式无头时跳过 TILES 编码；MIDI FIFO 音符范围 52..67 扩至 52..79（覆盖 27 键核心）。
- **阶段 B wasm2c AOT PoC 成功**：CI 用 WABT `wasm2c` 生成 `amb.c`（修 GCC `FUNC_TYPE_T` 宏为 `char[]`、补 `wasm-rt-impl-tableops.inc` 与 `wasm-rt-mem-impl.c`），`e1_core.c` 以 `#ifdef E1_AOT` 接入 AOT 后端，其余 ring buffer/ALSA/面板逻辑完全复用。真机 `AMB-1`：`AOT` 加载、`step_us=466µs`（wasm3 约 1755µs，≈3.8× 提速）、`waudio_us=383µs`、`xruns=0`、`slow=0`、`silence=444`。
- CI `52091211652` 全绿，设备 `e1-remotefm1=43696eb2`。下一步：把 wasm2c AOT 扩展到更多/全部核心。

## 2026-12-27 · 自定义路径安装 + 当前状态评估（tree 6173232）

- 新增 `POST /library/fw/path`：接受 `X-E1-Fw-Path`（仅允许 `/mnt/sdcard/` 或 `/tmp/` 下普通文件，≤15MB，拒绝 `..`）、可选 `X-E1-Fw-Id`（缺省按文件名去扩展名与 `-<version>` 派生）、`X-E1-Fw-Version`/`X-E1-Fw-SHA256`；复用 `install_fw_bytes()` 原子写入 + `.meta` + 热重载。
- 网页新增「自定义路径」输入框与【按路径安装】：E1 本地路径走 `/library/fw/path`，`http(s)://` URL 走浏览器下载 + `/library/fw`（支持 CORS 镜像）；固件可不在目录中，也可用来为 `Catalog` 条目手动指定下载链接。
- 真机验证：`/tmp/custom-demo.rfm1` → 安装为 `customdemo`，`/library/state` 出现该条目；CI `52097082496` 全绿，设备 `e1-remotefm1=1643f956`、`index.html=9309baeb`。
- 当前状态仍可继续优化：① 降低 AMB-1 AOT 的静音补偿比例（调优 ALSA 消费线程优先级/ring 预取）；② 将 wasm2c AOT 从 AMB-1 扩展到更多核心（注册表 + 独立 `.so` + 补齐 WASI 导入）；③ 针对 `Catalog` 条目解析各项目 `repo/release` 自动补下载；④ 如需稳定演奏，USB Host MIDI 或原生 BLE GATT 客户端替换 shell/awk 桥。

## 2026-12-27 · 优化 1 + 优化 2 完成：硬件节流与多核心 AOT .so（tree 657df57）

- **优化 1（静音补偿）**：定位到 ALSA 线程原先瞬间灌满 1.36s 硬件缓冲、把 ring 抽干并大量补静音；改为 `snd_pcm_delay <= 4096` 按硬件时钟节流（缓冲 16384 帧）、1ms 欠载宽限、核心 SCHED_FIFO 22 > ALSA 20。AMB-1 10s `silence` 由 481 降至 34（降 93%），`xruns=0`、`drops=0`。
- **优化 2（AOT 扩展）**：`e1_aot_api.h` + `e1_aot_mod.c` 通用模块模板；`e1_core.c` 用 `dlopen("/mnt/sdcard/e1-linux/e1web/remotefm1/aot/<id>.so")` 加载任意 AOT 模块，失败自动回退 wasm3；宿主以 `-rdynamic` 导出 WASI 导入（clock_time_get/fd_write 等）。CI 用 wasm2c 生成并编译 5 个 arm64 `.so`（amb/386dx/cs1/dinghyfw/sloop3，总 2.9MB）到 `e1-aot-so` artifact。修复了 digit-leading include guard（386dx）、`wasm2c_<id>_instantiate` 符号名与提取前缀。
- 真机 5 核心全部以 `AOT` 加载：10s 稳态 AMB-1 `waudio_us=38µs`（wasm3 约 1616µs，≈42× 提速）、`silence=34/10s`、`xruns=0`、`drops=0`；cs1 `waudio_us=39µs`、`silence=53/10s`、`xruns=0`。
- CI `52111008142` 全绿，设备 `e1-remotefm1=c18020e7`、`aot/*.so` 5 个。后续可按同一模板扩展更多核心。

## 2026-12-28 · 代码审查修复与 handoff 收口（tree c68d4a9）

- 按 code-review-skill / eagle-eye-senior-dev 审查结果收掉全部 3 项 🟡 + 2 项 🟢：
  - `/library` 5s 统计缓存新增 `invalidate_lib_stats()`，在 `install_fw_bytes()` 与 catalog 写入成功后立即失效（真机 `before=341 → t+0=342` 即时生效）；
  - CI 生成步骤补 `GH_TOKEN: ${{ secrets.GITHUB_TOKEN }}` 并改用 `gh api`，消除匿名 403 限流（此前 `52205338820` 失败）；
  - AOT 模块 ID 规范化：CI 同时输出 `<stem>.so/.sha256` 与 `<short>.so/.sha256`，宿主 `aot_open()` 依次尝试两者，兼容带连字符 ID；补 `dlsym/vtable/instantiate` 失败日志；
  - 去掉重复 `static uint64_t res_k;` 声明，`alsa_thread` 增加 `rc == 0` 防御避免忙等。
- 修复过程中发现并解决：C 关键字 `short` 命名冲突、`while read` 缺 `< modules.txt`、生成步骤仍用 `$id` 而非 `$stem`、短名 sidecar 未进 artifact（导致 AOT 回退 wasm3）。
- 真机验证：`amb` 以 `AOT` 加载，`step_us=386`、`silence=0`、`sil_frames=0`、`xruns=0`、`drops=0`；CI `52217556126` 全绿，设备 `e1-remotefm1=7486fca2`。

## 2026-12-28 · 网页预览改为只读（方案 A）

- 核实：`index.html` 240×240 画布显示的是 E1 核心渲染的完整模拟面板图，网页端唯一交互是 `keyAt()` 16 键区 `pointerdown/up/cancel` → `POST /event`；无旋钮/按钮点击控件。
- 按用户选择方案 A：移除 `sendEvent`/`keyAt`/`downKey` 与三处 `pointer*` 监听，网页预览只读、不再因点击发声；保留 TILES/SSE 预览显示与 E1 侧 `POST /event`（真机 MIDI/调试仍可用，真机 `events` 计数已验证）。
- 性能评估：裁剪控制本身几乎无 CPU 收益（仅点击时偶发 HTTP）；真正成本是 TILES/SSE 编码（已由 headless/无客户端/页面隐藏门控）。
- 真机 `index.html=4bb787f7`，CI `52235716139` 全绿。

## 2026-12-28 · FM-1 实体按键映射对齐上游（tree 3ea7228）

- 核实上游 `Quixotic7/RemoteFM1` `proto/rfm1.h:172-202`、`docs/PROTOCOL.md` §4、`host/src/panel.c`、`web/site/js/use-fm1.js`：RemoteFM1 固件以标准 plain MIDI 发送全面板事件（琴键 `9F 53+k`、按钮 `9E b`、编码器 `BE (16+e) 64+d`（十进制 CC16..22）、MASTER 14-bit `BE 07/27`）；此前误将 `16+e` 读成十六进制 CC22..28，已更正。
- 按上游表补齐 `e1_remotefm1.c:read_midi_fifo()`：ch16 琴键 53..79→`e1_core_set_key(0..26)`、ch15 按钮 0..13→`e1_core_set_button`、ch15 CC16..22→`e1_core_set_enc(e, val-64)`、ch15 CC7/39→`e1_core_set_master(adc=(msb<<7|lsb)>>4)`。
- 真机整块 FIFO 注入 7 帧（key on/off + btn on/off + enc + master msb/lsb）：`events` +6（master msb 仅缓存、lsb 提交，与预期一致），无崩溃；CI `52287404838` 全绿，设备 `e1-remotefm1=b2c5f617`。
- 连接前提：BLE MIDI UUID 与上游一致；普通 0.2 版免握手直接发面板事件，standalone 版需 SESSION SysEx 握手（E1 桥目前只读 MIDI，未发握手）。

## 2026-12-28 · 记住上次固件 + Favorite 收藏（tree 26100ab）

- 记住上次固件：`fw_select()` 成功后原子写 `last-fw.txt`（核心 ID），启动时优先级 `E1_RFM_FW` 环境变量 > `last-fw.txt` > 目录首项；真机重启后固件仍为 `amb`。
- Favorite：新增 `GET /favorites`、`POST /favorite`（`id=<id>&on=1|0`，原子写 `favorites.txt`）；网页「E1 面板状态」旁新增 `☆/★ Favorite` 按钮切换当前固件收藏；列表行显示 `★` 前缀，状态标签行新增 `Favorite (n)` 筛选；`loadLib()` 同步读取收藏。
- 修正 `POST /favorite` 的 `on=` 解析需先跳过 `id=...&`（`strstr`），否则 `on` 恒为 0。
- 真机验证：收藏开/关/列表一致（`['amb']`→`['amb','386dx']`→`['386dx']`），测试收藏已清除；CI `52301016868` 三 job 全绿，设备 `e1-remotefm1=84edad83`、`index.html=c516a4e0`。

## 2026-12-28 · drift P3 复验 + P4 启动器集成完成（tree c688935）

- **P3 xrun 修复复验通过**：CI `52298379347` `e1-drift-package` → 设备 `driftd=66c0c1d5` 重部署；清空 `/userdata/drift/pcm` 冷启动 `xruns=0`，`add=rain` 0.54s、`rms=0.041`、`xruns=0`；preset/eq/timer/mute/vol/stop 全链路通过；7 层并发混音压力后仍 `xruns=0`。
- **P4 启动器入口**：`e1web/api.sh` 新增 `/api/drift`（鉴权门 + `driftctl.sh` status/start/stop；`dget` 按空格拆行解析单行输出，默认端口 18099）；`launcher/install/targets.conf` 增加 `driftctl.sh` 与 `drift/web/*`；`HomePage.qml` 新增 Drift 行（y=144，`:18099`）、`main.qml` 新增 `driftGet/driftToggle` 与 8s 轮询绑定。
- 真机 `/api/drift` status/stop/start 均正确；双向互斥复验：start drift → rfm 停止，start rfm → drift 停止。设备已部署 `api.sh`、`remotefmctl.sh`、`driftctl.sh`、`driftd=66c0c1d5`。
- QML 本地回归 `tst_swipe.qml` 28 passed（1 项既有 FTP 字体宽度断言失败，与 Drift 无关）；CI `52398555106` 三 job 全绿，Python 176 项 OK。

## 2026-12-28 · drift LAN 操控对齐 drummed（免 token/二维码）+ 启动器样式校验（tree 82fb560）

- 回答用户「为何需要二维码」：原设计 driftd 直连 18099 强制 token，手机必须带 `?token=` 才能打开，二维码仅为免手输 token 的便利手段；按用户要求改为与 drummed 一致——局域网免 token 网页操控，二维码不再需要（P5 该项关闭）。
- `drift/driftd.c`：GET 免 token；POST 采用 drummed 同款同源写门 `lan_write_ok()`（`X-E1-Request: 1` + `Host` 端口/本机 IPv4 校验 + `Origin`/`Sec-Fetch-Site` 校验，使用 `getifaddrs()`）；顺手修复 `GET /` 404（路径判空格误判）与 `g_web_dir` 无默认值（设备侧 `index.html` 404）。`drift/web/index.html` 去掉 `?token=`→cookie 逻辑。
- 校验：`tests/test_driftd.py` 更新 LAN 免 token 与 CSRF/Origin/跨站门；`launcher/tests/tst_swipe.qml` 新增 `test_home_drift_row()`（Drift 行与 RemoteFM1 行几何/字体/地址层级/顺序一致，`:18099`）；`main.qml` 的 `driftGetting`/`remoteFmGetting` 改显式 `win.*` 写入。本地 QML 回归 29 passed（1 项既有 FTP 字体宽度失败），协议测试 7/7。
- 真机 `driftd=b422f04b`：无 token `GET /`,`/status`,`/catalog.json` 均 200；POST 缺 `X-E1-Request` 或跨站 Origin 均 403；同源 `add=rain` 200、`xruns=0`。CI `52407298613`、`52410638389` 全绿。

## 2026-12-29 · FTP 字体宽度断言修复 + S20 drift_stack selfcheck（tree ef03556）

- `test_tools_ftp_address_fits` 失败根因：ToolsPage `rowRight` 宽度上限 190px，而宿主字体下粗体 17px `192.168.2.194:2121` 实际宽 191.75px；将上限调至 200px（`rr.x+rr.width=280≤280.5` 仍满足不溢出），QML 回归 **30 passed, 0 failed**。
- `e1web/selfcheck.sh` 新增 **S20 drift_stack**（只读）：校验 driftd 可执行、web index/catalog、driftctl.sh、api.sh `/api/drift)`、31 段 `aud_*.mp3`、无 `e1tok=` token 残留、18099 `/status` 200（LAN 免 token，不打印 token）；真机 `S20:pass bin+web+ctl+api+audio=31+lan200`，JSON 与文本模式均正常（其余 4 项 FAIL 为已停的 e1rs 引擎，与 drift 无关）。
- 设备 QML 运行目录 `/userdata/system/launcher/qml/` 已同步 `main.qml`、`HomePage.qml`、`ToolsPage.qml`；CI `52420923868` 全绿，Python 176 项 OK。

## 2026-12-29 · 启动器六行重排与风格统一 + 后续计划收尾（tree 待提交）

- 核实发现 Drift 行 `y=144` 与 VMPC 行 `y=144` 重叠；重排 6 行：Drummer(44) → RemoteFM1(86) → **Drift(128)** → Shuffle(170) → VMPC(212) → Padwolf(254)，统一 `height:40 / radius:8 / x:12 / width:296`，行间 2px 不重叠，提示文字上移至 `topMargin:32`。
- QML 回归更新：`test_home_drift_row` 校验 Drift 紧接 RemoteFM1 下方且 6 行几何/边框/不重叠；`test_home_vmpc_row` 与新行序一致；`test_home_padwolf_row` 行高 44→40。**30 passed, 0 failed**。设备 `/userdata/system/launcher/qml/pages/HomePage.qml=1d98f514`。
- 收尾：P0–P4 + LAN 免 token + S20 selfcheck 均完成；后续计划：P5 8h soak/发热与真机听感（用户参与）、AOT 扩展至全部 341 核心、336 目录项下载补全、FM-1 standalone SESSION 握手可选、三引擎互斥交互方式待用户拍板。

## 2026-12-29 · 报告 c95e9c65 代码审查核实与修复（tree f65ce613）

- 报告 `/home/doro/reports/e1-dev_c95e9c65_代码审查与优化建议_2026-12-29.md` 逐条核实，按 ub-mode TDD 先写失败测试再修：
- **P0-01**：`rs_next()` 输出帧容量与 `out[2048]` int16 元素容量混淆（越界 360B）→ `RS_OUT_FRAMES=1152` 帧常量 + 写入/关闭校验。
- **P0-02**：HTTP 长头+body 无界追加 `buf[4096]` → 头/体分离、严格 Content-Length、413/431、仅 header 参与鉴权、5s 接收超时。
- **P1-01**：XFADE 旧片段读 `L->pos + L->phase` 连续前进；**P1-02**：`layer_begin_fadeout` 统一清 respawn、`cmd_add` 复活淡出/GAP 层；**P1-04**：魔数 + 64-hex SHA-256 校验 + staging + 备份 + `fw_select_core()` 严格重载失败回滚。
- **P1-03**：核实为规范歧义（报告样例与既有合法 fixture 字节结构同构），回退改动，留待真机抓包。
- **P2-02/03/04/06/07/08/09/10**：缓存原子写、SO_RCVTIMEO、driftctl PID 归属校验、SSE `client_close`、无条件 `fclose`、header-only 鉴权、meta JSON 转义、flash 原子替换；**OPT-04**：`tests/test_driftd.py` 启用 ASan/UBSan 门禁。
- 验证：ASan 9/9、Python 178 项 OK；CI `52436715922` 全绿；设备 `driftd=111fcd33`、`e1-remotefm1=8c016870`、`driftctl.sh=0fd1ab6c`，`GET / 200`、`add=rain rms=0.030 xruns=0`、`S20 PASS`。新交接 `handoffs/2026-12-29-111842-review-fixes-20261229/HANDOFF.md` READY。

## 2026-12-29 · 独立 AP 启动 + 右滑页 AP 按钮（tree 22424a39）

- 核实 GLM 方案报告后先出 plan 再实施：新增 `e1web/apctl.sh`（preflight/start/stop/status，失败回滚、密码只落本地 0600 ap.conf、HTTP 永不返回）、`api.sh` `/api/ap`（与 `/api/ftp` 同构 token/csrf 门，含 activity 与数值字段兜底）、`main.qml` `toolModel` 增 `AP` 条目（与 FTP 同一 delegate、样式一致，3s 轮询与行内错误）、`targets.conf`、只读 `S21 ap_wiring`、3 项 API + QML 样式测试。
- 报告前提校正：§3.4 PID 缺陷已在当前 `ap-start.sh` 修复；§3.2 rfkill 判据反了（sysfs `0=soft blocked,1=unblocked,2=hard blocked`，真机已修）；§7 S20 改为 S21；§5 实际为 `toolModel` 单一 delegate。
- 真机闭环：preflight `error=`；POST start → running=1 / 172.31.240.1/24 / AP-ENABLED / ap.conf 0600 / HTTP 无密码；POST stop → 地址/进程/ap.conf 清除，wlan0 192.168.2.194/24 不变；`S21 PASS`。CI `52476371061`、`52478800788` 全绿，Python 181 项、QML 31/31。新交接 `handoffs/2026-12-29-162655-ap-launch-and-tools-button/HANDOFF.md` READY。

## 2026-12-29 · Drift 无声/失真卡滞根因修复 + 网页方形控件（tree 48a53cf5）

- **无声根因**：`eq_coeffs()` shelf 分支 `alpha` 缺 `sqrt(2)` 且 highShelf `a0/a2` 符号反 → 极点在单位圆外（默认 +4dB 低架根 ~2.0）→ biquad 输出 NaN → `(int16_t)NaN=0` → loopback 全零、`eq_drc_process` 不打开 `hw:0,0`。按 RBJ cookbook 修正；`tests/test_drift_eq.c` TDD 先失败（`eq_peak=1.78e38`）后 `bad=0`；真机 `card0/pcm0p` 由 closed 变 RUNNING。
- **失真卡滞根因与修复**：对齐 `e1_core` 实时基线——非阻塞 `hw:7,0,0` `period=4096/buffer=16384` + `SCHED_FIFO` + `avail_update` 门控 `snd_pcm_wait` + HTTP 线程预 mmap（OPT-01）+ 短片段 `fadein_len()` 钳制到交叉淡化起点 + VU 峰值保持；`/status` 增 `max_us/slow/blocks/alsa_*` 诊断。
- **网页控件改方形**：`drift/web/index.html` 按钮 36×36、数字输入 36×36、`.card` `aspect-ratio:1/1`、预设 52×52、chips 28×28、`REMOVE` 改方形 `RM`。
- 验证：CI `52514122919` 全绿；Python 182 项（ASan/UBSan 10 项）连跑 5/5 OK；真机 `driftd=edd93cc6` `period=4096/buffer=16384`、`xruns=0/slow=0/alsa_short=0`、rain+fire `rms=0.038/0.049`、真实声卡 RUNNING、`S20/S21 PASS`、方形 UI 已上线。交接 `handoffs/2026-12-29-191336-drift-eq-nosound-fix/HANDOFF.md` READY。

## 2026-12-29 · 上游播放链核实对齐 + 网页界面回滚（tree f89f2163）

- 核实上游 `probably-oxy/drift-audio`：`Mixer.render()` 100ms 块（4800 帧）输出**立体声**（无下混、无固定低通），链为 `volume×gainTrim → preGain(-max boost) → lowShelf150/peaking1kQ0.7/highShelf6k → SoftLimiter(27000/5000)` → 单 `AudioTrack` 48kHz 立体声 S16 / 500ms 缓冲；淡变用等功率余弦 `cos/sin`；E1 参考 `e1_core` 同样直出立体声 `hw:7,0,0`。
- 对齐 `drift/driftd.c`：补遗漏的 `sd->gain_trim`（rain 0.750、fire 1.076）、移除我方臆加的单声道下混与 5kHz 低通+0.65 衰减、淡入/淡出改等功率余弦；保留 RBJ shelf 修正与 E1 实时 ALSA 基线。
- **界面回滚**：按用户要求撤销 `drift/web/index.html` 方形控件改动，恢复 `fb5f1a0` 原样；后续用户将重新要求修改。
- 真机：`eq_drc_process` 从 adb 会话守护化启动会触发 ALSA dshare 冲突，已重启由 init 恢复 pid 633；`driftd=859a4a47` rain+fire `vol=0.38/0.54`（gainTrim 生效）、`rms=0.028/0.044`、`xruns=0/slow=0`、`card0/pcm0p RUNNING`；CI `52524809972` 全绿、Python 183 项 OK。

## 2026-12-29 · Drift 直出 hw:0,0 绕过原生 LADSPA EQ/DRC 失真（tree 496e78bf）

- 客观波形核实：driftd 环回 PCM 干净（peak 9924、无削波、100ms RMS 稳定 765–1458），但高频能量 38.5% >6kHz（RemoteFM1 AOT 仅 1.4%、peak 4150）；失真发生在下游原生 `eq_drc_process` 的 `ladspa eq_drc_stereo`（`EQ_LOW_POWERMODE=TRUE`）。
- 结合 E1 硬件修改：`e1web/driftctl.sh` 启动 driftd 时默认 `E1_DRIFT_PCM=hw:0,0`，直出真实扬声器 codec，完全绕开 `hw:7,1,0→hw:0,0` 的原生 LADSPA EQ/DRC；保留上游 SPEAKER EQ 曲线（+4/-3）与 gainTrim；与 RemoteFM1 互斥实测双向通过。
- 验证：CI `52529095778` 全绿、Python 183 项 OK；真机 driftd pid 30781 独占 `pcmC0D0p`、`xruns=0/slow=0`、rain+fire `rms=0.025/0.041`、`S20/S21 PASS`。

## 2026-12-30 · 报告 202612301056 的 A–G 修复（tree 5da85ebd）

- 核实 `/home/doro/reports/202612301056-zhipu-你的核实有问题，drift-driftd.c这些应该都在项目里-turn-2msg.md`（上轮 GLM 承认先前树快照过时，`drift/driftd.c` 确在 e1-dev）：A–G 与文档不符项均属实。
- **A**：按上游 `Resampler.kt` 实现 32-tap Blackman 加窗 sinc 多相离线重采样（`HALF_TAPS=32/CUTOFF=0.95/up=160/down=147`，循环接缝无缝），替换线性 `rs_next`；解码整段后一次性重采样写 `.s16` 缓存。
- **B**：多层混音总线按 `1/sqrt(active)` 留余量，避免 SoftLimiter 频繁动作；**C**：`output` 命令按上游 `EqCurve.factory` 切换 SPEAKER(+4/-3)/STEREO·PHONES(flat) 并 `eq_recalc()`；**D**：补 `PTHREAD_EXPLICIT_SCHED` 使 `SCHED_FIFO` 生效，RT 权限被拒时回退普通优先级而非退出；**E**：`layer_setup` 的 `fadein_len(L->cur_s)` 移到 `cur_s` 赋值之后；**F**：音量渐变改为逐样本 `g0 + g_step * i`；**G/文档**：头注释更新为 `E1_DRIFT_PCM` 默认 `hw:0,0`、无单声道下混、逐输出 EQ 曲线。
- 验证：Python 184 项（含 ASan/UBSan 11 项与新报告回归）OK；CI `52668068258` 全绿。设备当前 USB/LAN 均离线，待重连后部署 `driftd`。

## 2026-12-30 · Drift 网页 UI 优化 + 启动器主页面行高统一（tree 待推送）

- 核实报告 `202612301129-zhipu-对于drift的移植网页ui也给出建议...md`：GLM 因抓取失败基于旧契约推断，其中「`output` 不换 EQ 曲线」已过时（上一轮已修 C），其余约束与现状一致。
- **Drift 网页 UI**（`drift/web/index.html`）：ADD/REMOVE 合并为卡片单一 toggle（`ADD` ↔ `ON · ×`，以 `/status` 为唯一状态源）；响应式行列式网格（2/3/4 列 `auto-fill minmax(148px,1fr)`、固定卡片高、已加载优先排序）；底部 8 槽 sticky 托盘（dB 音量滑条 `-40..0 dB`、× 移除、空槽编号）；顶部 sticky 传输区 + 健康灯（`xruns/slow/alsa_recov`）；1s 单轮询防并发。
- **启动器项目要求**：主页面行高由 40 px 提到 **58 px**（与 `ToolsPage.qml` 一致、间距 8 px），6 行超出 320 面板改用可滑动 `Flickable`（`homeFlick`）；已写入 `AGENTS.md` 长期规则并由 `tst_swipe.qml::test_home_rows_match_tools_height` 守护。
- 验证：Python 185 项 OK、QML 32/32 OK；设备 USB/LAN 仍离线，待重连部署。

## 2026-12-30 · 音频移植失真/卡滞经验总结（RemoteFM1 + Drift，含证据分级）

> 证据分级：`FACT` 直接观察源码/设备；`METRIC` 带实测数字；`INFERENCE` 推导未 A/B 证实；`UNKNOWN` 证据不足。本地已提炼 skill：`/home/doro/.codebuddy/skills/e1-audio-porting/SKILL.md`。

### 一、RemoteFM1（wasm3 → wasm2c AOT）已证实原因

| 原因 | 证据 | 修复 |
|---|---|---|
| `default` ALSA 展开 `plug+speexrate_medium+softvol+dmix`（硬件 48 kHz）→ 软件二次重采样 + dmix 4096 帧仅 85 ms | FACT/METRIC（handoff 2026-12-27） | 直开 `hw:7,0,0` 48 kHz + 深缓冲 24576→65536 帧（1.36 s）+ 非阻塞 + `SCHED_FIFO` |
| wasm3 解释器算力不足：`step_us` 19190µs（-O2）→ 1119µs（-O3）→ AMB-1 1755µs（≈2× 实时），`cs1` 1233 xrun/8s | METRIC | `-O3`、降刷新率、按 `snd_pcm_delay<=4096` 节流（AMB-1 `silence` 481→34，-93%）；根治为 CI wasm2c AOT `.so`：`step_us 1755→466→386µs`、`silence=0`、`xruns=0` |
| 播放期周期写 1 MB flash → 300–800 ms 尖峰 | FACT | 仅卸载时保存（P2-10 原子落盘） |
| `hw:0,0` 由原生 `eq_drc_process` pid 633 持有 48 kHz/1024/4096；loopback 48 kHz | FACT | 继续经 `hw:7,0,0`→原生守护，不直碰 `hw:0,0` |

### 二、Drift（本会话）已证实原因与未决项

| 原因 | 证据 | 修复 |
|---|---|---|
| 无声：RBJ shelf `alpha` 缺 √2、highShelf `a0/a2` 符号错 → 极点 >1 → NaN → int16 全 0 | FACT/METRIC：TDD 先复现 `eq_peak=1.78e38 bad=1`，修后 `bad=0`、极点全 <1，`card0/pcm0p` 由 closed 变 RUNNING | 按上游 `Dsp.kt` 修正系数，加 `tests/test_drift_eq.c` |
| 栈越界：P0-01 帧/元素容量混淆 360B；P0-02 HTTP 长头+body 无界 | FACT/METRIC：ASan/UBSan 复现 | 容量常量、头/体分离、413/431、5s 超时 |
| 卡滞/断续：阻塞 200 ms 配置（period 2400/buffer 9600）+ 无 RT + 音频线程 `seg_map()` mmap | FACT | 对齐 e1_core：非阻塞 4096/16384 + `avail_update` 门控 `snd_pcm_wait` + HTTP 线程预 mmap；`/status` 加 `max_us/slow/blocks/alsa_*` |
| **曾误判 `SCHED_FIFO` 已生效**：缺 `PTHREAD_EXPLICIT_SCHED`，inherit 静默忽略 attr | FACT（报告 202612301056 D） | 补 `PTHREAD_EXPLICIT_SCHED`，RT 被拒时回退普通优先级（否则非特权环境启动失败） |
| 短段淡入 `fadein_len(NULL)`、`layer_setup` 顺序错、音量块级阶跃、缺 `gainTrim`、output 不换 EQ、线性重采样 | FACT/METRIC：线性重采样与 soxr SNR 64.1 dB | `fadein_len` 钳制到中点并移到 `cur_s` 赋值后、逐样本音量渐变、补 `gain_trim` 与工厂 EQ、按上游 `Resampler.kt` 换 32-tap Blackman sinc 离线多相 |
| **失真**：环回 PCM 干净（peak 9924、无削波、100ms RMS 765–1458），但 38.5% 能量 >6 kHz（RemoteFM1 AOT 仅 1.4%、peak 4150）；原生 LADSPA `eq_drc_stereo` 处理宽带噪声致失真属 `INFERENCE`（未 A/B 听感证实） | FACT（波形/频谱）+ INFERENCE | `driftctl.sh` 改 `E1_DRIFT_PCM=hw:0,0` 直出绕过原生 EQ/DRC（FACT：driftd 独占 `pcmC0D0p`，xruns=0） |
| **用户仍报失真，最终根因** | **UNKNOWN**：设备 USB/LAN 离线，无法继续抓波形与做 A/B；报告 A–G 修复已 CI 绿但**未上机验证** | 保留为待办，重连后按信号链逐段隔离 |

### 三、后续移植避坑清单（精简版）

1. 先画完整信号链，逐段取证（解码/重采样 → DSP → ALSA → 原生守护 → codec）；**禁止**凭听感描述跳段改代码。
2. 直开硬件 `hw:X`，绝不经过 `default`（`plug+speexrate+dmix` 二次重采样 + 85 ms 浅缓冲）；深缓冲 + 非阻塞 + `SCHED_FIFO` **必须配 `PTHREAD_EXPLICIT_SCHED`** + `avail_update` 门控 + xrun 恢复限速。
3. 音频线程零阻塞 IO：解码、mmap/madvise、flash 持久化全部移出 RT 线程；按硬件时钟节流避免抽干 ring 补静音。
4. 移植第一天就写 DSP 数值回归（极点半径 <1、输出有限、与上游参考 SNR），逐行核对上游系数/gainTrim/工厂 EQ/淡变曲线；不臆加下混、低通或固定衰减。
5. RK3308 wasm3 算力上限需实测 `step_us`，重核心走 CI wasm2c AOT。
6. 诊断优先：`/status` 指标 + `/proc/asound/*/hw_params` 写/读侧 rate + 环回 PCM 抓波形；无 A/B 听感证实不得宣称失真已修复。
7. E1 运维坑：勿从 adb 会话 kill/restart `eq_drc_process`（dshare 冲突且跨会话即死），需恢复时 `adb reboot`。

## 2026-12-30 · Drift 失真/脉冲决定性根因：48 kHz 单声道素材按立体声跨距解码（tree 2dacdcf8）

- **先前 `UNKNOWN` 已澄清（FACT/METRIC）**：用纯 1 kHz 正弦直出 `hw:0,0`（period 1024/4096 与 4096/16384 两种）用户确认均干净 → 排除硬件/ALSA 直出；主机逐块 RMS 探测 `layer_step()` 发现 **每 1024 帧有声 / 每 1024 帧静音严格交替**（约 23 Hz 脉冲串）。
- **根因**：`ffprobe` 与 `drmp3_init_file` 证实上游 31 个 `aud_*.mp3` 为 **48000 Hz 单声道**（非此前假设的 44.1 kHz 立体声）；`decode_segment()` 按立体声跨距 `pcm + got*2` 写入，单声道每次只填 2048 帧中的一半、后一半留零 → 缓存 `.s16` 每 2048 帧交替零块 → 听感失真/脉冲。此前 100 ms RMS 平均掩盖了 21 ms 级交替，且零块跳变虚增了 >6 kHz 频段能量（38.5%），误导了「原生 LADSPA 宽带失真」的 `INFERENCE`。
- **修复**：`decode_segment()` 按 `mp.channels` 解码到临时缓冲，再展开为 L/R 双声道写入缓存；补 `tests/fixtures/drift-audio/aud_monotest_0.mp3`（5 KB）与 `tests/test_drift_eq.c` 单声道交替零块回归；CI `52743093668` 全绿、Python 185 项 OK。
- **真机验收**：清空 `/userdata/drift/pcm` 冷启动新 `driftd=a7742e1b`，rain+fire `rms` 由 `0.029/0.049` 升至 `0.044/0.066`（消除 50% 静音块），`xruns=0/slow=0/alsa_*=0`、`card0/pcm0p RUNNING`；**用户确认「脉冲/失真消失，声音正常」**。
- **经验入 skill**：`e1-audio-porting` 增补「素材真实 rate/channels 必须先 `ffprobe`/`drmp3` 核实，禁止按假设声道跨距解码；逐块 RMS 检查交替静音」。

## 2026-12-30 · 网页 UI `dataset` 致命崩溃修复 + 用户声音模块（tree 58be8d08）

- **WebUI 无法使用根因**：`mk()` 用 `Object.assign(document.createElement(s), v)` 给只读 `HTMLElement.dataset` 赋值，脚本在首张卡片处抛 `TypeError: Cannot set property dataset...` 中止，导致卡片/托盘/预设/事件全部未渲染。修复为逐键赋值（`dataset` 用 `Object.assign(e.dataset, ...)`，`aria-*` 用 `setAttribute`），并改为仅在加载态变化时调整 DOM 顺序（避免每秒移动节点吞掉点击）。用 jsdom 实测 11 卡片/8 槽/7 预设、add/remove 往返与用户声音 toggle 均无异常。
- **用户声音模块**：`driftd.c` 新增 `E1_DRIFT_USER_DIR`（默认 `/userdata/drift/user`，最多 12 个 MP3）、`POST /upload?name=<stem>`（同源门禁、MP3 magic 校验、≤4 MB、文件名 `[A-Za-z0-9_-]{1,20}`）、`GET /user_sounds.json`、`add=user:<stem>` 动态 `SoundDef`（1 段、`gain_trim=1`、缓存 `user_<stem>_0.s16`）；`/event` 仍保持 1024 B 体上限（P0-02 不变）。网页新增 USER SOUNDS 区（MP3 上传 + toggle 卡片）。
- 验证：Python 186 项（含上传/列表/播放集成测试与 UI 静态守卫）OK、CI `52753933231` 全绿；真机 `driftd=59f4b1be`、`index=b6c214ef`：`upload→list→add=user:smoke(rms=0.071)→remove` 全链路通过，清理后 `S20/S21 PASS`。

## 2026-12-30 · 上游主题移植 + 居中布局 + MY SOUNDS/预设 + −/+ 音量按钮（tree 26e15588）

- **上游主题**：按 `probably-oxy/drift-audio` `DriftColors.kt` 精确移植 PHOSPHOR/AMBER/ICE/MONO/DAYLIGHT 5 套设计 token 到 CSS `[data-theme]`，顶部圆形色块切换并持久化 localStorage；整体页面与上方所有元素居中（`header/row/h2/card/tray` 居中）。
- **MY SOUNDS**：区段由 USER SOUNDS 更名为 MY SOUNDS；后端 `MAX_USER=12` 已核实支持多文件，`<input type=file multiple>` 串行上传避免单线程排队；实测 jsdom 2 个用户声音卡片与 toggle 正常。
- **用户预设**：后端 `preset_save=<name>`/`preset_load=<name>`/`GET /user_presets.json`，以 `name|eq|id:variant:vol;...` 存 `/userdata/drift/user/presets.txt`（从右向左解析冒号以支持 `user:<stem>` ID）；网页新增 MY PRESETS 名称输入、SAVE 与加载按钮。
- **−/+ 方形按钮**：每个声音名称旁增加 24×24 方形 `−`/`+` 按钮，按 0.05 步进调音量（已加载发 `vol=`，未加载记录本地默认音量）。
- 验证：Python 186 项（含多文件上传与用户预设保存/加载集成测试及 UI 静态守卫）OK、jsdom 全流程无异常、CI `52761196694` 全绿。设备 USB/LAN 在部署前再次离线，待重连部署最新 `driftd=253bbfe6` 与 `index.html=9d8f6138`。

## 2026-12-30 · 启动器 Drift 预设子菜单（tree 0258186f）

- 点击启动器主页面 Drift 行不再直接启停，而是打开新子菜单 `launcher/qml/pages/DriftPresetsPage.qml`：顶部 `Preset` 标题（右上「返回」），7 个程序预设按钮（Hull Storm / Planetfall / Contact / Green Sector / Canopy Dark / Drift Orbit / Atmospheric Cruise），每行 `296×58` 与启动器按钮完全一致、间距 8、可滑动 Flickable。
- 选中预设：`main.qml::driftPlayPreset()` 若 Drift 未运行先经 `/api/drift` 启动，再 POST `http://127.0.0.1:18099/event` `preset=<name>`（带 `X-E1-Request:1` 与同源 Origin），关闭子菜单并显示状态。
- 验证：QML `33 passed`（新增 `test_drift_presets_submenu` 校验标题/7 行/58 px 一致性/可滑动/点击发预设/返回）、Python 186 项 OK、CI `52860715892` 全绿。设备离线，新 QML 待重连部署。

## 2026-12-30 · 用户沟通方式进化：选项式问答分流（更新本地 skill `e1-audio-porting` §0）

- 用户反馈：**真实用户不等于专业用户**，反馈不可能精确到采样率/频谱/命令输出；要求进化沟通方式，用问答 + 可选项快速定位问题。
- 固化到 `/home/doro/.codebuddy/skills/e1-audio-porting/SKILL.md` §0「与非专业用户沟通协议」：
  - **分工**：所有客观取证（`ffprobe`、`/status`、`/proc/asound/*/hw_params`、逐块 RMS、纯正弦 A/B、jsdom 实跑）由 agent 完成；用户只回答主观听感/视觉选择题。
  - **提问**：一次只问一个问题，给 2–4 个具象互斥选项（用「一卡一卡/沙沙毛刺/闷糊/突然断一下」而非术语），每项写明后续动作；禁止开放式参数题；先摆好零风险 A/B 再问一句「哪段正常」；客观指标全绿不等于修好，未拿到用户选项回复保持 `UNKNOWN`。
  - **分流树**：纯正弦双 period A/B → 排除硬件/ALSA；逐块 RMS → 抓交替零块与解码跨距错；临时 EQ/路径切换 → 听感收敛。
- 复盘：本次 Drift 多轮返根因正是因为反向要求用户描述参数、未按选项分流；后续 UI/音频问题一律先自查再给选择题。

## 2026-12-31 · 启动器 Drift Preset 子菜单定稿（用户逐项确认）

- 子菜单 `DriftPresetsPage.qml` 定稿：不透明背景消除与首页标题重合；顶部 `Preset` 标题；58 px「返回」行；7 个 58 px 预设行（右侧说明 11 px 可读）；最底部 58 px「关闭 DRIFT」按钮；**每次点 Drift 都进子菜单**（不再运行中点按直接停止），选预设即切换播放、点底部「关闭 DRIFT」停止。
- **选中高亮**：`driftd.c` `/status` 新增 `preset` 字段（`cmd_preset` 设置、`cmd_add`/`stop` 清除）；`main.qml::driftStatusGet()` 直接读 `127.0.0.1:18099/status`，打开子菜单瞬间刷新 `driftActivePreset`，8 s 轮询与选预设后即时同步；`DriftPresetsPage.selectedPreset` 使选中预设绿色字体/边框 + `●` 标记。
- 验证：QML `33 passed`、Python 186 项 OK、CI `52910567131`/`52911575805`/`52915562933`/`52921275323` 全绿；真机部署 `driftd=a7bbd3f7`、`main.qml=6e54e095` 并重启，S20/S21 PASS；**用户逐项确认「高亮和底部关闭都正常」**。

## 2027-01-01/02 · 代码审查（code-review-skill + eagle-eye-senior-dev）与修复（branch review-20270101-drift-hardening, 325521b）

- **范围**：核实项目状态（tree 与 API 远端一致、Python 基线 186 项 OK、QML 33 通过、设备离线不可部署）后逐文件审查 `drift/driftd.c`、`drift/web/index.html`、`launcher/qml/main.qml` + `DriftPresetsPage.qml`、`e1web/{driftctl,apctl,api}.sh` + `tools/ap-{start,stop}.sh`、`remote-fm1/e1_remotefm1.c`，每缺陷先写失败测试复现再修。
- **🔴 B1** 单段声音（crickets、所有用户上传）交叉淡化后永久静音：`layer_step` 淡出结束时把 `L->cur_s` 与 `L->nxt_s` 同对象的映射 munmap 掉 → 只在 `L->cur_s != L->nxt_s` 时 unmap。
- **🔴 B2** 段表（`g_segs[NCAT*4]=44`，目录占 31）耗尽 → `seg_map(NULL)`/`L->cur_s->frames` 空指针崩溃：`seg_get` 满时返回 NULL、`seg_map/seg_unmap` NULL 安全、`Seg.failed` 标记、音频线程 `seg_gc()`（HTTP 线程 `seg_mark_garbage()` 标记已消失声音的槽位，音频线程在未被层引用时释放；GC 命令 `gc`）、API 对全部段解码失败返回 503 `audio_unavailable`。
- **🔴 B3** `user_registry_refresh` 把用户目录任意 `*.mp3` 文件名整串拷进 `char stem[32]`（36+ 字符文件名踩栈）：先长度校验 + `d_type` 常规文件再注册，qsort 按名排序；`valid_stem` 1–20 字符。
- **🔴 B4** 短于 4.5 s 交叉淡化时长的片段（所有短上传）：`len - cf` 无符号下溢，`start` 变巨大值 → 1.5 s 淡入结束后永不再交叉淡化；抽出 `xfade_start(len) = len > cf*2 ? len - cf : len/2`（fadein_len 与 layer_step 共用）。
- **🔴 SIGTERM** 空闲时被忽略（glibc `signal()` 带 SA_RESTART，accept() 重启；`driftctl.sh stop` 等 6 s 超时后 SIGKILL）：`sigaction` 带 `sa_flags = 0` 安装 SIGTERM/SIGINT，建音频线程前 `pthread_sigmask(SIG_BLOCK)` 屏蔽、主线程解除。
- **🟡 I1** `Layer.sd` 指向 `g_user_defs[]`（每次刷新重排 → 层悄悄改成另一个声音）+ RT 线程做目录 I/O：用户声音按值拷入 `Layer.udef/L.uid`，RT 线程只凭 id 解析。
- **🟡 I2** `max_us/slow` 恒 0（`clock_gettime` 差值无 `tv_nsec` 借位）：`dt = (unsigned long long)(ds*1000000LL + dns/1000LL)`。
- **🟡 I3 (P2-01)** 状态/RMS 线程竞争：音频线程每块在 `g_ui_lock` 下发布 `StatusSnap`（`publish_status()`，逐层自身能量 VU），HTTP 线程只读快照；`cache_bytes` 真正计算（`cache_dir_bytes()`）。
- **🟡 I4** 音量单位不一致（add 为用户单位 × gainTrim，vol 为有效值，预设存有效值 → 预设重载 gainTrim 叠两次）：`vol` 与预设统一用户单位，混音器内乘一次 `gain_trim`，预设存 `vol_target / trim`。
- **🟡 I5/I7** 上传：截断 body 曾被当声音写入、无 12 个上限（第 13 个存了但列表/播放看不到）、非原子覆盖（可能截断旧好文件）、重传旧缓存不失效、32 kHz 等不支持采样率播放时才失败（RT 线程解 MP3）、无总超时（慢速滴入可占死单线程 accept 循环）：Content-Length 严格 + 不足 400 `truncated_upload` / 408 `upload_timeout`（`E1_DRIFT_UPLOAD_DEADLINE`，默认 30 s 总截止）、魔数/drmp3/帧数/采样率 44.1k 或 48k/声道 1–2 否则 415、新声音超限 409 `sound_limit_reached`、临时文件 + rename、重传 unlink 缓存 + 解码 + `seg_request_remap` + `reload` 命令（音频线程淡出→映射新文件→淡入，只由音频线程 munmap）；MP3 解码移出 RT 线程。
- **🟡 I6** `preset_save` 恒 `ok:true`、非原子、超 32 静默丢弃：基于快照 temp+rename、跳过淡出中层、写用户单位；超 32 淘汰最旧（文件最新在前）并在 `evicted` 回报，写失败 500 `preset_write_failed`，非法名 400 `bad_preset_name`。
- **🟡 I8 (P2-05)** `e1_remotefm1.c` 非 SSE 客户端无进展可永久占 8 槽之一：`client_t.since` + `CLIENT_DEADLINE_S 15` 无进展关闭、`SO_KEEPALIVE` + `TCP_KEEPIDLE/INTVL/CNT`、统一 `client_close(i)`（本地仅 stub 头语法检查，需 CI arm64 构建）。
- **🟡 I9** `apctl.sh start` 半启动死局（一个 daemon 死了、pid 文件与 172.31.240.0/24 路由残留 → preflight `route_conflict` 死到重启）：start 前检测 pid 文件或路由残留先跑 `tools/ap-stop.sh`；ap-stop 清理 cmdline 匹配本配置目录的孤儿 daemon。
- **🟡 I10** 网页上传错误不显示（`r.json()` 未看 `r.ok`，纯文本错误抛异常 → 批量静默中断）：`ERR` 错误码→中文文案表、`uploadFile` 返回 `{stem,ok,reason}`、批量不中断且最终提示列出失败与原因、`post()` 永抛（非 JSON → `{ok:false,error:'http_<code>'}`）并 toast 服务端错误；slider/± 按钮改用用户单位（`userVol = vol / gainTrim`）；预设保存 toast 显示 `evicted`。
- **🟡 I11** 启动器预设高亮：`driftStatusGet` 与 `driftGet` 共用 `driftGetting` → 8 s 状态轮询常被跳过；停止/离线后 `driftActivePreset` 不清：独立 `driftStatusGetting` 标志、`driftApply` 在 `running=false` 清除、status≠200 清除、`playing==0` 清除。
- **🟢** 空 POST 读未初始化 `kv[0]`（`char kv[8][80] = {{0}}`）、`queue_cmd` strdup 未检查、死 `%20` 预设解析（改从右解析 `user:<stem>`、`sscanf>=2` 可载空预设）、NaN/inf 音量/EQ 钳位、header 查找改为逐行锚定且值必须为 `"1"`（`Referer: http://x/X-E1-Request: 1` 不再伪造通过）、错误回复统一 JSON `{"ok":false,"error":...}`、上传错误路径 FILE 泄漏、测试 ResourceWarning、预设三源（C PRESETS / catalog.json / DriftPresetsPage.qml）一致性测试、`ap-start.sh` SSID 1–32 / 口令 8–63 校验。
- **验证**：新增 `tests/test_drift_mixer.c`（C 夹具，ASan/UBSan：短片段静音、段表耗尽+GC、用户目录越界、Layer.sd 值拷贝、替换上传 remap）与 `tests/drift_web_harness.js`（node DOM/fetch 桩测网页行为）；`tests/test_driftd.py` 扩到 32 项（HEAD 代码上 17 项 RED → 新代码 32/32 OK 跑两遍）；`tests/test_e1web.py` 162 项 OK（新增 AP 半启动自愈行为测试 HEAD 上 RED、ap-start 长度校验、P2-05/静态门禁）；全量 Python 210 项 OK（skipped=1）；QML 33+5 通过；`selftest` OK；drumd 1924 checks 0 failures；experiments/e1rs `cargo test --offline` 18 passed；`sh -n` 通过；`driftd.c` `-Wall -Wextra` 零警告。
- **未部署**：设备 USB `9bf85236432e9459` / LAN `192.168.2.194` 全程离线，全部改动只在主机验证；真机仍为 `driftd=a7bbd3f7` / `index.html=9d8f6138` / `main.qml=6e54e095`，待重连后构建部署并复验（见 HANDOFF.md）。

## 2027-01-02 · 部署与推送：分支 review-20270101-drift-hardening 已上机并真机复验

- **分支推送**（GitHub API，基于远端 main `9501a47`）：`review-20270101-drift-hardening` = `894e17fb`（代码+docs，树与本地 `19f6894` 一致）+ `66145db4`（`close_graceful`）。CI run `53230932197`：checks 绿、e1-binaries 绿（`e1-drift-package`、`e1-aarch64-binaries` 可用）、build 在「Run local regression tests」失败（CI python3.14 上早期拒绝上传 400 回包后 `Connection reset by peer`）；修复后 run `53231664490`（`66145db4`）：checks 绿、build 绿，e1-binaries 完成前已取用上轮产物。
- **🟢/🟡 新发现并修复**：`handle_client` 关闭连接前不读走对端已发未读的请求体（如被早期拒绝的上传 5 KB），Linux 收包缓冲非空时 close 发 RST 打掉在途错误回复 → 加 `close_graceful()`（非阻塞排空接收缓冲后 close，handle_client 18 处分站全改）。
- **上机**：`host-deploy.sh` 安装 67 文件（备份 `/userdata/e1-install-backup/20270102-100148`）——`drift/web/index.html`=`e662bc0e`、`launcher/qml/main.qml`=`10f7e6cd`、`e1web/apctl.sh`=`a1f675f9`、`e1web/tools/ap-start.sh`=`071b53be`、`e1web/tools/ap-stop.sh`=`ee6afda9`；二进制按 sha 校验原子替换：`driftd`=`56527bba3b57e6b8a7612a5f7cf8caa2a00b30d90a9dde0b4560685162f3b392`（run 53231664490 产物）、`e1-remotefm1`=`37e4e0a8d8608f533205d54a2dbd50a300599683a55a245e4746403688c297b5`（run 53230932197 产物）。
- **真机复验（192.168.2.194:18099）**：`GET /` sha=`e662bc0e`（新网页）；`/status` 含 `max_us=558/3890`、`cache_bytes=145669892`、`blocks>0`；`add=rain&vol=0.5` → `vol=0.38`（0.5×0.75）、`rms=0.058`、`xruns=0`；`vol=rain&v=0.9` → `vol=0.67`（用户单位语义确认）；`POST /upload?name=smoke` → `{"ok":true,"id":"user:smoke"}`，`add=user:smoke&vol=0.5` → 两层 `rms>0`、`xruns=0`；`remove`/`stop` 清理，`driftctl.sh stop` **0 秒返回、进程退出**（SIGTERM 修复确认）；测试文件与缓存已删，driftd 恢复为部署前的停止状态。
- **未验**：启动器新 QML 的预设高亮（真机 launcher 需用户查看）、真机听感（需用户确认）、RemoteFM1 P2-05 客户端超时（无真机慢连接场景）。
