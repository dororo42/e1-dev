# launcher/install — 可验证的部署器

借鉴 E1 2.3 一键包的做法重写，**不安装 2.3 本身**，只保留其中有用的工程约束。
所有文件都可离线自测（`selftest.sh` 用假根目录，不需要设备）。

## 文件与职责

| 文件 | 作用 |
|---|---|
| `target.conf` | 期望固件版本 `1.2.6`、`/usr/bin/SogouE1` 的 sha256、userdata 最小空闲、端口 |
| `targets.conf` | 覆盖矩阵：`源|目标|权限`，共 53 项 —— launcher（`run.sh` + qml/组件/图标）、e1-lite（`start.sh`、`api.sh`、qml、scripts）、e1web（api/control/start/stop/status/ftp/webdav/shuffle/vmpc/bt-up/logcap/selfcheck/reader/poweroff/qr-diag/drum.html/tools/*）、padwolf、picoloop MIDI 桥接脚本。二进制与运行态（token、`*.conf`、`*.pid`、leases、presets）不入矩阵；`e1-lite/SogouE1-wrapper` 因设备侧权限是 666、本脚本只校验 755/644 而单独排除，理由写在文件头注释里 |
| `stage.sh` | 按 targets 组装 stage 目录，生成 `files.tsv`，产出并自校验 `manifest.sha256` |
| `install.sh` | 设备侧执行：preflight → 校验 → 备份 → 安装 → 装后校验；失败走 EXIT trap 回滚 |
| `host-deploy.sh` | 设计主机侧：stage → 本机 manifest 复验 → adb 身份检查 → push → 远端执行 → 日志 |
| `selftest.sh` | 假根六场景：矩阵一一对应（payload 名与目标都不重复）、成功、篡改、装后失败回滚、锁占用、stager 拒绝重复目标且允许同名不同路径 |

## Preflight（为什么是这几项）

1. **固件版本**：读 `/etc/sogou/system_version.info` 的 `"system_version": "1.2.6"`。
   版本不符时脚本位、路径、二进制都可能不同，先拒绝比装坏再修便宜。
2. **SogouE1 sha256**：`802e70e6...c435`。它决定启动链行为；换固件但版本号未变时，
   哈希能兜住。只做身份判断，**不替换它**。
3. **sdcard 挂载**：`/proc/mounts` 里必须出现 `/mnt/sdcard`，否则目标目录可能落到只读根或内存盘。
4. **userdata 剩余空间**：`df -Pk` ≥ 2 MiB。备份写在 `/userdata/e1-install-backup/<ts>/`。
5. **单实例锁**：优先 `flock`（fd 9，`-xn`），没有 flock 时退回 `mkdir` 锁目录 + pid 存活判断；
   锁与“sdcard 是否被其他进程占用（`/proc/$pid/fd`）”分开做，避免误杀。
6. **adb 身份**（host 侧）：`adb devices` 必须正好是 `E1_SERIAL`（默认 `9bf85236432e9459`）且 `device` 状态，
   再 `shell true` 探活，防止 144 上多设备/离线时盲推。

## 完整性与回滚

- `stage.sh` 生成 `manifest.sha256`（逐个 payload 的 sha256），安装前 `install.sh` 全量复验并计数；
  不一致立即 `INSTALL_FAIL payload_hash`，不动任何目标文件。
- stage 目录是平铺的，`files.tsv` 第一列就是文件名，因此 payload 名取**源路径把 `/` 换成 `-`**
  （`e1web-start.sh`、`e1-lite-start.sh`），不再用 basename：`e1web/start.sh` 与 `e1-lite/start.sh`
  在旧规则里会撞成同一个 `start.sh`，后一个 `cp` 覆盖前一个，装完的 manifest 依然全绿，
  但其中一个目标装的是别人的脚本。撞名或撞目标路径都在 stage 阶段直接 `stage: duplicate ...` 退出。
- 备份：`plan.tsv`（f|dest|mode|existed）+ `files/<n>` 原件，全部落在 userdata。
- 安装：先写 `dest.tmp.$$` 再 `mv -f`，避免半截文件；随后统一 `chmod`。
- 回滚：`trap ... EXIT`，任何一步失败都按 plan 逆序恢复原文（不存在则删除新文件），
  日志出现 `ROLLED_BACK`。`E1_TEST_FAIL_AFTER_INSTALL=1` 仅用于自测注入。

## 装后校验

1. 每个目标文件的 sha256 与 manifest 一致；权限位 `ls -l | cut -c1-10` 与目标一致。
2. 关键字符串存在：`ensure_bt`、`ftpGetting`、`ShuffleDrummer`、`bt-up.sh`、`shufflectl.sh`、
   `E1RS_TOKEN_FILE`、`rtk_hciattach`、`function btPost`，以及 P1-2 的 `input_nodes`
   （`launcher/run.sh` 与 `e1-lite/start.sh` 各一处 —— e1-lite 之前不在矩阵里，仓库里已提交的
   能力探测从来没落到板子上，这类静默失配只能靠字符串挡）。
3. 监听检查：解析 `/proc/net/tcp{,6}`，比对十六进制端口且 `st == 0A`（LISTEN），
   而不是 `ss`/`netstat`（设备上没有）。PoC 默认端口 18080，可被 `target.conf` 覆盖。
4. 可选运行中二进制校验：给 `E1_RUNTIME_ELF`/`E1_RUNTIME_PID` 时比对 `/proc/<pid>/exe` 的哈希
   （用于 wrapper 类替换后确认实际执行体）。

## ShuffleDrummer（e1rs）部署

- 固定端口 **18090**（不与 18080 控制口 / FTP 2121 冲突），由 `e1web/shufflectl.sh` 启停，
  `api.sh` 通过 `/api/shuffle`、`/api/shuffle/qr` 转发给 launcher。
- 网页根目录 `/mnt/sdcard/e1-linux/shuffle/webroot/`，安装时创建；**放入 `index.html` 即替换内置页面**，
  不放则回退到二进制内嵌的占位页。UI 目前仍是 PoC 占位，可整体替换。
- **默认局域网免登录**：e1rs 自 2026-12-04 版起默认不校验访问码（`E1RS_AUTH` 未设置/`0`），
  LAN 内直接打开 18090 即可；`shufflectl.sh` 默认传 `E1RS_AUTH=0`，启动前 `export E1RS_AUTH=1`
  可恢复门禁。**安全边界：同网段任何人都能打开页面、发 `/api/cmd`、订阅 WS，仅在可信网络使用。**
- 访问码（门禁开启时）复用 `e1web/token`，以文件方式传给 e1rs（`E1RS_TOKEN_FILE`），不出现在进程列表；
  二维码编码 `http://<LAN-IP>:18090/t/<token>/`，两种模式下 `/t/` 入口都 302 到 `/` 并种 cookie。
- e1rs 二进制**不进 git、不进 payload**（架构相关），需单独推送到设备：
  `adb push target/aarch64-unknown-linux-gnu/release/e1rs /mnt/sdcard/e1-linux/e1web/e1rs`
  并 `chmod 755`（或设 `E1_SHUFFLE_BIN` 指向实际路径）。未推送时按钮报「缺少服务程序」。

## 设计取舍

- **不覆盖 `/usr/bin/SogouE1`**：2.3 的做法是用 `override.sh` 抢在 SogouE1 前启动；本项目已有
  自己的 launcher 入口，直接改 `run.sh`/QML 更可控，也避免与固件升级打架。
- 覆盖矩阵只包含脚本、QML、HTML：都可回滚、无 ABI 依赖；不改 init/inittab/SogouLunch.sh。
- 失效即停：任一 preflight 失败都返回 `INSTALL_FAIL <reason>`，不会“尽力装”。

## 控制口与 LAN 口分离（评估）

现状：**没有分离**。`api.sh` 监听 `0.0.0.0:18080`，同一 token 同时服务 QML（127.0.0.1）
和局域网浏览器；QML 走回环只是访问方式，不是隔离。设备上已有 `e1qr` 可生成二维码。

建议（未实施）：
- 控制面（走带、装/卸载、BT 配对）只绑 `127.0.0.1`，由 QML 或本机代理访问；
- LAN 面另起端口，只暴露静态页/WS + 只读状态，写操作经一次性会话码或 CSRF；
- 两端口分别限流，LAN 面可加 `bind` 白名单（仅 AP 网段）。

## 每会话一次性访问码 + 二维码（评估）

- 今天：静态 token 在 URL 里 + 二维码，简单但长期有效、可被截图转发。
- 一次性码的收益是“限时、单次、可追溯”，代价是设备端要有签发/过期/消费状态和时钟可靠性
  （E1 无 RTC 时依赖网络/启动时间）。在家庭/排练室隔离 LAN 场景收益有限，**暂不实现**。
- 若做，落点：`api.sh` 新增 `/api/session`（签发）与校验函数；`e1qr` 负责渲染 URL；
  不需要动 launcher。

## 空闲热点（仅评估，未实现）

2.3 的做法是 `hostapd` 起 `p2p0`（WPA2）+ `dnsmasq`（172.31.240.20-29）+ 3 分钟空闲关闭。
硬件/驱动具备可行性（同固件已验证过），但会与现有 WiFi 客户端模式互斥，且需改启动链/网络管理，
与本项目“不改启动链”的约束冲突，故本轮只记录不落地。若要做，独立脚本 + 手动触发（不挂 init）。

## 自测（离线，144 上实测）

```sh
sh launcher/install/selftest.sh
# SELFTEST_OK (success, tamper, rollback, lock)
```

四场景覆盖：正常安装（含备份与 755 权限）、payload 被改（`INSTALL_FAIL payload_hash` 且目标未动）、
装后注入失败（`ROLLED_BACK` 且原文恢复）、锁被占用（`INSTALL_FAIL another_install_running`）。
