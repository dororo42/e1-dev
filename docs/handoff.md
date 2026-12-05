# E1 2.5 借用项：批次 0/1 交接（2026-12-05）

本文给接手的人用：不读聊天历史，也能知道设备现在是什么状态、这一批改了什么、
哪些已经实测、哪些还没上机、下一步做什么、常用命令怎么敲。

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
- **token 纪律**：token 只从设备 `e1web/token` 读取；不打印、不写进文档、不进 URL
  日志；测试脚本把 token 写进 600 的临时文件并在结束时删掉。二维码只比较 URL
  的 sha256。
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

（launcher 文件把 `D` 换成 `/userdata/system/launcher`，QML 还要重建运行时副本：
启动一次 `run.sh` 会把 `qml/` 拷到 `/tmp/e1launcher/`。）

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
# 启动器重启（不重启设备）：杀 qmlscene 后
setsid /bin/sh /userdata/system/launcher/run.sh >>/tmp/e1launcher.log 2>&1 </dev/null &
```

桥接脚本已还原：`picoloop/tools/e1-ble-midi-bridge.sh` 回到原件
`08c14aa1332c03016ae8b21db7a1fe07`；注入版留档 `.bak-injected-20261205`（`f93b5d85…`）。
本次未重启设备；结束时 drum / picoloop 均未运行，启动器保持运行。
