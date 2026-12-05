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
  构建配方见 §8。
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