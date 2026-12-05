# E1 改造版 2.5（For 原厂 1.2.6）安装包研读

- 研读对象：`/data/webdav/E1改造版2.5正式版（For 原厂1.2.6） 一键安装包（Mac）.zip`
- 解包位置：`/tmp/e1-study-25/E1改造版2.5正式版（For 原厂1.2.6） 一键安装包（Mac）/`（144 临时目录，只读研读）
- 对照对象：`/home/doro/E1-dev` 的 `launcher/`、`e1web/`
- 研读日期：2026-12-04
- 边界：**没有在 E1 上安装这个包**，没有动设备、webroot 或服务。下面的“运行行为”来自脚本/QML/二进制静态证据；凡是推断而非实测的，文中标为“推断/未实机验证”。

## 0. 结论摘要

这个包不是“另做一个启动器”，而是**把原厂 SogouE1 应用整体换成一个改造副本**：在 `/userdata/system/SogouE1` 放一个 shell wrapper，原厂 `SogouLunch.sh` 每次启动仍读这个路径，wrapper 转去启动 `/userdata/system/e1wireless` 里的改造版 `SogouE1`。原厂 `/usr/bin/SogouE1`、启动分区、init/inittab 都不改；安装、备份、回滚都在 `/userdata/system` 内完成。

因此它的能力边界和我们相反：

- 它**保留了原厂全部功能**（录音、回放、设置、WebKit、转写 SDK、设备 IO），只在其上增页；代价是必须绑定原厂 1.2.6 的具体二进制哈希，并且分发一个 8.5 MB 的改造 ELF。
- 我们则是独立的 `qmlscene` 前端，只做入口/工具页，原生功能通过 `Qt.exit(42)` 交回原厂；体积小、可随时回原生，但原生能力不能直接复用。

最值得借鉴的不是它的业务代码，而是四类“工程做法”：**一次性扫码票据、控制口超时/状态契约、热点空闲回收与原 Wi‑Fi 恢复、安装后的运行态自检**。

---

## 1. 包结构、组件与体积

### 1.1 总体

```text
$ ls -l "/data/webdav/E1改造版2.5正式版（For 原厂1.2.6） 一键安装包（Mac）.zip"
-rw-r--r-- 1 doro doro 14774079 Dec  4 21:42 ...zip

$ sha256sum "...zip"
8eac9536f1092a45fc91276c213a9b6a13197b28925916d34c23563468430895  ...zip

$ find "<解包目录>" -type f | wc -l
134
$ find "<解包目录>" -type f -printf '%s\n' | awk '{s+=$1} END {print s}'
34238450
```

- 压缩包：14,774,079 B（约 14.1 MiB），sha256 `8eac9536…430895`
- 解包后：134 个文件，34,238,450 B（约 32.7 MiB）
- 其中设备 payload：124 个文件，32,656,251 B（`du -sk payload` = 32,176 KB）
- **没有任何固件/分区镜像**：`find` 未发现 `*.img/*.bin/*.ubi/*.squashfs/*.rcc`。`boot-original.png` 只是 320×320 开机画面素材，不是 boot 分区镜像。

### 1.2 组件清单（按作用）

| 组件 | 关键路径 | 作用 | 体积/形态 |
|---|---|---|---|
| Mac 安装器 | `E1 一键安装器.app/Contents/MacOS/E1Installer` | 找/下载 adb、把 payload 送到设备、调用设备脚本、显示进度 | Mach-O arm64，226,848 B；bundle 2.5，macOS 11+ |
| 设备安装脚本 | `Resources/device-install.sh` | 校验、备份、原子替换、回滚、启动核验 | 8,048 B shell |
| 设备恢复脚本 | `Resources/device-restore.sh` | 用上一份备份恢复改造版/回退 | 2,409 B shell |
| 主程序 | `payload/SogouE1` | 改造后的原厂 Qt 应用（录音/回放/设置 + 新增页） | aarch64 ELF，8,562,352 B，not stripped |
| 本地控制服务 | `payload/serve-local.sh` + `api.sh` | 127.0.0.1:18081，QML 调本机动作 | inetd + 20,622 B shell |
| 无线管理服务 | `payload/remote-control.sh` + `remote-http.sh` | 8081，浏览器管理页/文件传输/录音控制 | 23,152 + 38,781 B shell |
| 网页管理页 | `payload/web-management.html` | 手机/电脑单页管理：录音、媒体、转写、设置、电台 | 115,455 B HTML |
| AI/整理服务 | `payload/e1-bailian` | 转写/整理/后台任务（18083） | aarch64 ELF，7,471,264 B |
| 电台 | `payload/e1-radio-sync`、`e1-radio-config` | 网络电台同步/配置 | 5,832,888 + 3,145,888 B |
| 媒体/书籍 | `payload/e1-media-files`、`book-reader`、`epub-reader` | 媒体索引、TXT/EPUB 阅读 | 2,293,944 + 66,592 + 63,368 B |
| 蓝牙 | `payload/e1-bt-list`、`btmic-dbus`、`bluetooth-player.so` | 设备列表、蓝牙麦克风、耳机按键 | 15,776 + 24,400 + 21,000 B |
| 运行时封装 | `payload/unified-start`、`runtime-scope.so`、`libbtmic-guard.so`、`libe1rtc.so` | 私有 mount namespace、LD_PRELOAD、RTC/麦克风隔离 | 12,288 + 4,616 + 9,296 + 22,336 B |
| QML 页面 | `payload/*.qml` | 新增页 + 改造后的原厂页 | 41 个，272,331 B |
| 脚本 | `payload/*.sh` | 安装/网络/录音/定时/删除/转写/游戏等 | 36 个，196,988 B |
| Web 资源 | `payload/*.html` | 管理页、下载页、配对页、登录页 | 5 个，144,510 B |
| GB/GBC 运行时 | `payload/gb-runtime.tar.gz` | Gambatte libretro + 控制脚本 | 462,372 B，解包约 3.2 MB |
| 开机素材 | `payload/boot-original.png`、`boot-doge.jpeg` | 开机动画 | 8,266 + 103,062 B |
| 许可/说明 | `使用说明.txt`、`Go运行库许可.txt`、`GB模拟器源码与许可.zip`、`local-name-LICENSE.txt` | 使用说明与第三方许可 | 3,202 + 1,453 + 1,293,864 + 5,972 B |

分类合计（payload 内）：

```text
QML 41 个 272,331 B；shell 36 个 196,988 B；HTML 5 个 144,510 B
主要 ELF 15 个，合计 31,150,648 B；.so 4 个，合计 57,248 B
```

### 1.3 许可/禁止修改声明

包内 `使用说明.txt` 第 6 行原文：

> 仅适用于已验证的原厂 1.2.6。旧版本须先升级原厂固件。本安装包修改应用功能，不刷写启动分区。基于搜狗 E1 原厂系统进行功能改造，非官方版本。

第 31 行原文：

> 改造功能及交互由 iFenix 持续开发维护。分享时请保留版本、作者和来源信息。原厂程序与第三方组件各自的来源及许可不变，详见包内附带说明；不附商业游戏。

没有看到“禁止反编译/禁止修改”的单独条款；第三方许可见 `Go运行库许可.txt`（Go BSD 三条款）和 `GB模拟器源码与许可.zip`。这是**包内声明**，未在设备上验证。

---

## 2. 安装机制：怎么装、改了哪里、怎么回滚

### 2.1 Mac 侧：adb 是通道，设备脚本才是安装逻辑

`Info.plist`：

```text
CFBundleIdentifier = local.e1.installer
CFBundleShortVersionString = 2.5
LSMinimumSystemVersion = 11.0
```

二进制里能看到（`strings`）：

```text
/opt/homebrew/bin/adb
/usr/local/bin/adb
~/Library/Android/sdk/platform-tools/adb
~/Downloads/platform-tools/adb
https://dl.google.com/android/repository/platform-tools_r37.0.1-darwin.zip
devices
shell
busybox mktemp -d /userdata/system/.e1-install.XXXXXX
^/userdata/system/\.e1-install\.[A-Za-z0-9]+$
```

以及 Swift 符号 `E1Installer.perform(adb:checkOnly:)`、`downloadADB()`。`使用说明.txt` 第 11 行也说“首次所需连接工具按安装器提示下载”。

**已验证**：安装器会找本机 adb，找不到就下载 platform-tools；通过 adb 与设备交互，设备侧 stage 目录固定为 `/userdata/system/.e1-install.*`。
**未验证**：具体的 `adb push` 参数是 Swift 内联字符串，未在二进制明文中出现；只能从 stage 目录约束推断它先把 payload 传到该目录。

### 2.2 设备侧安装顺序

`device-install.sh` 的关键顺序（行号为该文件）：

1. **只接受固定 stage 路径**（4 行）：`case "$stage" in /userdata/system/.e1-install.*)`，防止从任意目录安装。
2. **payload 完整性**（8 行）：`busybox sha256sum -c "$stage/payload.sha256"`。
3. **原厂身份**（9 行）：`sh ./firmware-check.sh`。该脚本要求 aarch64、`system_version=1.2.6`，并且 `/usr/bin/SogouE1` 的 sha256 必须是 `802e70e60bb8ca4e…d448c435`。
4. **安装锁**（10–11 行）：`flock -xn /tmp/e1-install.lock`，拒绝并发安装。
5. **空间预留**（12 行）：`install-storage.sh reserve ./install-space.conf`；预算见 §2.4。
6. **系统资源校验**（16 行）：`sha256sum -c system-resources.sha256`；并检查 `/etc/sogou/front-config` 存在。
7. **必备文件清单**（17–19 行）。
8. **root + 忙碌门**（20–38 行）：AI 整理、GB 游戏、转写 job.lock、蓝牙麦克风、无线管理、删除恢复、多个 SogouE1、录音/回放占用 sdcard/欢迎音、定时录音 armed/claimed/saving，任一命中就拒绝。
9. **安装前检查**（39 行）：`install-precheck.sh`；检查 root/架构/原厂入口、`/dev/fb0`、`/dev/input/event0/3`、sqlite3/busybox/netstat、数据库完整性和 schema、`ld-linux-aarch64.so.1 --list` 依赖。
10. **解包 GB 运行时**（40–45 行），保留旧 `gb/options.conf`，拒绝未同步的游戏设置。
11. **保留用户数据**（46–58 行）：`profile`、热点/访问配置、`organizer-task.json`、`schedules`、`transcription`、`transcript-web`、`organizer-config`。
12. **token/版本/占位**（61–69 行）：沿用旧 token，或生成 32 字节 hex；写 `ControlConfig.qml`；写 `version` = `2.5 / release-native126-20261204-250`；先 `touch disabled`，让 wrapper 在新 payload 未就绪时仍回原厂。
13. **备份旧 wrapper**（74 行）、**创建带时间戳的旧版本备份**（80 行）：`/userdata/system/e1wireless.backup.YYYYmmdd-HHMMSS.$$`。
14. **注册回滚 trap**（81–102 行）：只要还没 `committed=1`，任何失败都会杀掉新 UI、把失败目录移到 `failed-payload`、把 backup 移回 `e1wireless`、恢复旧 wrapper，输出 `E1_INSTALL_FAILED`。
15. **停旧 UI**（103–112 行）：如果当前 `SogouE1` 的父进程是 `base/launch.sh`，杀父进程；否则杀 SogouE1；最多等 10 秒，未退出就停止安装。
16. **原子换目录**（113–119 行）：`mv base backup`、`mv stage/payload base`、把 `override.sh` 以 `.new + mv` 方式装到 `/userdata/system/SogouE1`，再 `rm disabled`、`sync`。
17. **重启并核验**（123–148 行）：杀掉旧 UI 后等新的 `SogouE1`；要求 `/proc/<pid>/exe` 指向 `base/SogouE1`、`127.0.0.1:18081` 在听、运行中 ELF 与磁盘 ELF 的 sha256 一致、`post-install-check.sh` 通过；然后 `install-storage.sh commit "$backup"`，输出 `E1_INSTALL_OK`。
18. **核验失败**（150–152 行）：输出 `E1_INSTALL_CHECK_FAILED`，由 trap 回滚。

关键片段（原文）：

```sh
# device-install.sh:4,8-12
case "$stage" in /userdata/system/.e1-install.*) ;; *) exit 2 ;; esac
...
busybox sha256sum -c "$stage/payload.sha256"
sh ./firmware-check.sh
exec 8>/tmp/e1-install.lock
busybox flock -xn 8 || { echo '另一项安装正在进行，请稍后重试。';exit 1; }
storage=$(sh ./install-storage.sh reserve ./install-space.conf) || ...
```

```sh
# device-install.sh:113-119
mv "$base" "$backup"
mv "$stage/payload" "$base"
...
cp "$base/override.sh" "$wrapper.new"
chmod 755 "$wrapper.new"
mv -f "$wrapper.new" "$wrapper"
rm "$base/disabled"
```

### 2.3 “不改原厂系统”与可逆性

它做到“不改原厂”的方式不是 overlay/挂载分区，而是**只改 `/userdata/system` 下的应用入口**：

- `/usr/bin/SogouE1` 不覆盖，只读校验哈希。
- `/usr/bin/SogouLunch.sh`、inittab、init 脚本、boot 分区都不碰。
- 所有安装物在 `/userdata/system/e1wireless`；入口是 `/userdata/system/SogouE1` 这个 shell wrapper（原厂启动脚本本来就读它）。
- 运行时的 `unified-start` 只给**当前进程**建私有 mount namespace，把 `/userdata/system/front-config` bind 到 `/etc/sogou/front-config`；不是系统级 overlay，也不改分区。
- 回滚有两层：
  1. 安装失败的 trap：自动换回旧目录和旧 wrapper；
  2. 显式恢复：`device-restore.sh <backup>`，先把当前版本移到 `e1wireless.restored-from.*`，再把 backup 换回来，保留 profile/schedules/transcription/organizer/游戏选项，输出 `SAVED_CURRENT …` 和 `E1_RESTORE_OK`。

但要注意：**装好之后，改造版就是默认 UI，不是“每次开机可选的启动器”**。包内没有 QML/脚本提供“回原生”按钮；`launch.sh` 在改造版正常退出时会 `exec /usr/bin/SogouE1`，但下一次 `SogouLunch` 拉起仍走 wrapper，还是改造版。要长期回原厂，得跑恢复脚本/卸载。

`override.sh` 只有 6 行：

```sh
#!/bin/sh
base=/userdata/system/e1wireless
if [ ! -x "$base/launch.sh" ] || [ -f "$base/disabled" ]; then
    exec /usr/bin/SogouE1 "$@"
fi
exec "$base/launch.sh" "$@"
```

### 2.4 空间预算与“只留一份完整备份”

`payload/install-space.conf`：

```text
payload_kb=32176
unpack_kb=6468
reserve_kb=32768
```

`install-storage.sh`：

- `preflight`：`required = payload_kb + unpack_kb + saved_kb + reserve_kb + 256`；不足时先尝试清理旧备份，再报“还差多少 MB”。
- `reserve`：安装前只要求 `unpack_kb + saved_kb + reserve_kb`。
- `commit`：验证新 backup 是完整版本（`SogouE1/launch.sh/version` 都存在且非符号链接），写 `e1wireless.previous` 标记，然后 `prune`。
- `prune`：只保留 `keeper`（标记指向的完整备份，否则最新一份）；删除前扫描 `/proc/*/{exe,cwd,maps,fd}`，仍被引用的备份跳过；删除前再校验一次完整性；从不跟随内部符号链接。

这套策略的价值：**1 GB userdata 上不会因为反复升级堆满备份**，并且“备份正在被使用”时不会误删。我们的 `launcher/install/install.sh` 目前是每次 `TS` 建一个备份，没有保留策略/空间预算（见 §4.5）。

---

## 3. 启动器实现与逐项对比

### 3.1 技术栈

`readelf -d payload/SogouE1` 的 NEEDED：

```text
libQt5Quick.so.5  libQt5Qml.so.5  libQt5Multimedia.so.5
libQt5WebKitWidgets.so.5  libQt5WebKit.so.5  libQt5Widgets.so.5
libQt5Gui.so.5  libQt5Network.so.5  libQt5Sql.so.5  libQt5Concurrent.so.5
libsttsdk.so  libDeviceIo.so  libssb1.so  librecovery.so
libasound.so.2  libsqlite3.so.0  libnnse.so  libmp3lame.so.0
```

结论：**改造后的原厂 Qt5 应用**（QtQuick 2.9 / Controls 2.2），不是 qmlscene，也不是网页壳。它复用原厂的 WebKit、录音 SDK、设备 IO、SQLite 和设置页。

我们的 `launcher/run.sh` 是 `qmlscene /tmp/e1launcher/main.qml`，QML 只用 QtQuick 2.9 + Window；没有 QtWebKit，也没有原厂 SDK。

### 3.2 启动链路

改造版（每次开机）：

```text
inittab
  -> /usr/bin/SogouLunch.sh
  -> /userdata/system/SogouE1            (payload/override.sh)
  -> /userdata/system/e1wireless/launch.sh
       - 等残留原厂进程退出
       - 恢复 btmic / record session
       - 起 serve-local.sh (127.0.0.1:18081)
       - 起 e1-bailian organizer (127.0.0.1:18083)
       - 起 bluetooth-player.sh
       - 写 BootConfig.qml（按 boot_id 只播一次开机动画）
       - XDG_CACHE_HOME=/userdata/cache/mod-<SogouE1 sha 前16位>
  -> unified-start
       - unshare(CLONE_NEWNS)，make / private
       - bind /userdata/system/front-config -> /etc/sogou/front-config
       - LD_PRELOAD=runtime-scope.so:libbtmic-guard.so:libe1rtc.so
  -> /userdata/system/e1wireless/SogouE1
```

我们的启动链路：

```text
inittab -> SogouLunch.sh -> /userdata/system/SogouE1 (hook)
  -> /userdata/system/launcher/run.sh
       - ensure_adb / ensure_net / ensure_bt
       - qmlscene /tmp/e1launcher/main.qml
  -> Qt.exit(42) -> hook 记 native，本 boot 回 /usr/bin/SogouE1
```

两者都利用 `SogouLunch.sh` 读 `/userdata/system/SogouE1` 这个既有 hook，**都不改 inittab/启动分区**。差别是：改造版把 hook 换成“启动改造应用”，我们把 hook 换成“启动独立 launcher，失败/退出回原厂”。

### 3.3 页面结构与功能项

payload 的 41 个 QML 文件（另有 4 个 JS）可以分成三类：

1. **新增页**：`UtilitiesPage.qml`、`MediaHubPage.qml`、`WebManagementPage.qml`、`ConnectionQrCode.qml`、`AudioPlayerPage.qml`、`TextReaderPage.qml`、`NetworkRadioPage.qml`、`SchedulePage.qml`、`BluetoothMicPage.qml`、`GameBoyPage.qml`、`TranscriptionPage.qml`、`AsrSetupPage.qml`、`BackgroundTask*`、`AboutModPage.qml`、`HelpGuidePage.qml`。
2. **改造后的原厂页/基础件**：`SogouPage.qml`、`MyRecordsPage.qml`、`RecordManagerPage.qml`、`TransferPage.qml`、`TransferQrOverlay.qml`、`SwipeBackController.qml`、`BackNavigation.js` 等。从 import 可看出它们嵌在原厂页面树里，例如 `MyRecordsPage.qml` 引 `../../../base_widgets` 和 `../../../config.js`，`RecordManagerPage.qml` 引 `qrc:/sogou/qmls/base_widgets`。
3. **状态/守卫件**：`LocalControl.qml`、`NetworkAdmission.qml`、`PlayerAdmission.qml`、`RecordAdmission.qml`、`RemoteAgent.qml`、`ScheduleAgent.qml`、`BluetoothMicAgent.qml`。

新增页的加载方式是明确的 `file://`：

```qml
// UtilitiesPage.qml:33
stack.push("file:///userdata/system/e1wireless/" + modelData.file, StackView.Immediate)
```

功能入口清单（从 QML 和帮助页整理）：

- **媒体播放**（`MediaHubPage.qml`）：网络电台、音乐播放、有声读物、文本阅读（TXT/EPUB）。
- **实用工具**（`UtilitiesPage.qml`）：定时录音、蓝牙麦克风、GB/GBC 游戏。
- **无线管理**（`WebManagementPage.qml`）：同网连接模式、录音笔热点模式；二维码；网址与账号；结束管理；WLAN/热点/登录设置。
- **录音文件**：原厂录音列表 + `RecordManagerPage.qml` 批量管理/删除/恢复界面。
- **转写与整理**：`TranscriptionPage.qml`、`AsrSetupPage.qml`、`BackgroundTaskPage.qml`；网页端配置 AI 服务、查看/编辑/导出 Word/TXT。
- **关于/帮助**：`AboutModPage.qml`、`HelpGuidePage.qml`。
- **原厂保留**：录音主屏、回放、设置、蓝牙、WLAN 等（没有在 payload 中重写，直接在改造二进制/qrc 内）。

我们的 `main.qml` 页面只有两类：

- 启动器页：Drummer / ShuffleDrummer / E1 原生系统 三整行；
- 工具页（右滑）：FTP、PicoLoop；
- 外加一个全屏二维码页（drum/synth/shuffle 共用）。

**对比**：改造版是“在原厂完整应用上增页”，我们是“独立入口 + 交回原厂”。它的功能面大得多，但每一项都依赖原厂二进制/库；我们的页面少，但不绑定原厂内部实现。

### 3.4 320×320 排布、主题、字体

改造版没有引入自定义字体，QML 只设 `font.pixelSize`，用系统默认字体；颜色以黑底、浅灰字为主：

- 标题：`pixelSize: 20`，`color: "#e8e9e9"`，顶部 y≈12，下面 1 px 分隔线 `#292a33`。
- 列表行：`MediaHubPage` 用 296×59 圆角 7 的卡片，标题 22 px、说明 15 px；`UtilitiesPage` 用 320×86 整行，标题 22 px、说明 15 px，右侧 `›`。
- 底部操作：`WebManagementPage` 两个 156×56 按钮（网址与账号 / 结束管理），边框色 `#454750`、`#584235`。
- 二维码：组件默认 148×148，管理页按 200×200 使用（`ConnectionQrCode`，x=60,y=52），用原厂 qrc 里的 `qrcode.js` 在 Canvas 上画。
- 次级文字：`#b0bbc6`；强调橙：`#ff874e`；按下态：`#292a33` / `#343644`。
- 基数就是原厂 320×320，页面自身写死 `width:320; height:320`。

我们的排布：

- 背景 `#0a0e12`；标题 20 px 加粗 `#e6f0f6`；三行按钮 296×56、间距 8、圆角 8；
- Drummer 绿 `#35e07a`、ShuffleDrummer 黄 `#fbbf24`、原生行深色底 `#0d1319` + 边框 `#2a3b4c`；
- 状态/提示/闲置倒计时在按钮下方；右滑工具页用同样的 296 宽行；
- 字体来自 `QT_QPA_FONTDIR=/usr/share/fonts`，未打包字体。

**结论**：两边都能在 320×320 放下；改造版更接近原厂视觉（黑底、灰字、细分隔线），我们的视觉更“面板化”（圆角卡片、彩色强调）。改造版的字号体系（20/22 标题、15 说明）可以直接作为我们后续页面的一致性参考，但不需要抄具体颜色。

### 3.5 逐项对比

| 项目 | 改造版 2.5 | 我们 `launcher/qml/main.qml` | 评价 |
|---|---|---|---|
| 技术栈 | 改造后的原厂 Qt5 应用（QtQuick/WebKit/sttsdk） | qmlscene + QtQuick 2.9 | 它复用原厂能力；我们轻量、独立 |
| 体积 | 主程序 8.56 MB + payload 32 MB | qml 37.8 KB + run.sh 11 KB | 我们更适合 1 GB userdata |
| 接管方式 | 替换 `/userdata/system/SogouE1` wrapper，启动改造 ELF | 同一 hook 启动 `run.sh` + qmlscene | 同一入口，不同策略 |
| 原生功能 | 保留全部（录音/回放/设置/转写/WebKit） | 通过 `Qt.exit(42)` 交回原厂 | 它无需重写；我们必须回原生才能用 |
| 回原生 | 包内无 UI 按钮；进程退出回 `/usr/bin/SogouE1`，下次启动仍改造版；长期回退靠 restore 脚本 | 第三行按钮/闲置超时 `Qt.exit(42)`，hook 记 native，本 boot 生效 | 我们的“一次性回原生”更清晰 |
| 开机默认 | wrapper 在既有 hook 路径，默认进改造版 | 同左，默认进 launcher | 一致 |
| 闲置返回 | 没有“回启动器”逻辑；保留原厂页面栈；热点空闲 180 s 自动关 | 300 s 无操作 `Qt.exit(42)`；有操作/传输/QR 时暂停 | 我们的闲置策略更明确 |
| adb 保活 | 不自己管；继续跑原厂二进制，原厂负责 adb/USB | `ensure_adb` 主动起 `S50usbdevice`/adbd，30 s 巡检 | 它“绕开问题”，我们“补上问题” |
| WiFi 保活 | 不自己管；原厂负责 wlan0；AP 模式临时接管并恢复 | `ensure_net` 起 wpa_supplicant/dhcpcd；AP 工具是可选 | 它依赖原厂；我们必须自己拉起 |
| 蓝牙 | 原厂 BlueZ + 额外 `e1-bt-list`/bluealsa/MPRIS 预载 | `ensure_bt` 起 rtk_hciattach/bluetoothd；`/api/bt/devices` 快照 | 它多了音频/麦克风；我们扫描链路已够用 |
| 页面数 | 原厂全部 + 41 个 QML 文件 | 1 个 QML，2 页 + QR | 它功能多；我们可维护性靠单文件，后续可拆 |
| QR | 200×200 Canvas，URL 正则 + 48 hex 票据 | 服务端 `e1qr` 生成 PBM，QML Canvas 288×288 绘制 | 都能用；它的票据设计更安全 |
| 控制口 | 18081 仅本机 + header token/envelope + 70 s deadline | 18080 局域网 + `csrf` 查询参数，无超时 | 它的契约更稳，见 §4.2 |

---

## 4. 值得借鉴的点（按价值/改动排序）

> 原则：只提炼做法，不把它的代码/资源搬进项目。下面每条都给出“落到我们的哪个文件”。

### 4.1 一次性扫码票据 + URL fragment + 手动回退（价值高，改动中低）

**它怎么做**

- 每次开启无线管理，生成 24 字节随机数 → 48 hex 票据（`remote-control.sh:199`：`hexdump -n 24 /dev/urandom`）。
- 二维码内容是 `http://<endpoint>/pair#<48hex>`（`remote-control.sh:106`），票据放在 `#` 后，**不会随 HTTP 请求发给服务器/写进访问日志**。
- 手机打开 `qr-login.html`，从 `location.hash` 取票据，POST `/pair/session`；服务端校验长度 48、hex、与当前票据完全相等（`remote-http.sh:58-69`），成功后下发 `E1Session` cookie：
  `HttpOnly; SameSite=Strict; Max-Age=7776000`（90 天），并带 `Referrer-Policy: no-referrer`、`no-store`。
- 同时保留“网址与账号”手动入口（`WebManagementPage.qml:43`），显示 IP/账号/密码，扫码失败可手输。
- 票据只在本次管理会话有效；关闭管理即删除 `qr-ticket/qr-cookie`（`remote-control.sh:122`）。

**我们怎么落**

- 在 `e1web/api.sh` 增加 `POST /api/pair`（或 `/pair/session`）：生成 48 hex 票据，存 `/tmp/e1-pair.<pid>` 或 `$BASE/pair.ticket`，绑定当前 drum/shuffle 模式与过期时间；校验后设 `E1Session` cookie，再 302 到目标页。
- QR 生成仍用现有 `e1qr`（`e1web/api.sh:1378`、`:1494` 已经在生成 PBM），只把 URL 从 `http://IP:18090/t/<长期token>/` 改成 `http://IP:18090/pair#<一次性票据>`。
- 新增 `e1web/pair.html`（可参考它的 `qr-login.html` 思路：读 hash → POST → `location.replace`；不复制代码），失败时给“手动输入网址/账号”链接。
- `launcher/qml/main.qml` 的 `loadQr()`/`refreshQr()` 只改 URL 形态，Canvas 渲染不变。
- 兼容：长期 token 仍保留给 curl/调试；浏览器入口优先票据。

**收益**：二维码不再泄露长期 token；票据一次性、短命；扫码失败有手输兜底。改动主要在服务端 + 一个小 HTML，QML 几乎不动。

### 4.2 本机控制口契约：header token + envelope + 70 s deadline（价值高，改动低）

**它怎么做**

- `LocalControl.qml:38-40`：所有 QML 请求发到 `http://127.0.0.1:18081/e1/<route>`，带 `X-E1-Token`、`X-E1-Envelope: 1` header。
- `LocalControl.qml:11`：每个请求挂 70,000 ms 的 `Timer`；超时就 `callback(0, "timeout")` 并 `xhr.abort()`，不会让 UI 永久卡在 busy。
- 服务端 `api.sh:14-35` 解析 header；token 不对直接 403；`Envelope: 1` 时 HTTP 状态统一 200，真实语义放 `X-E1-Status`，客户端 `LocalControl.qml:30` 再取回来。
- 业务路由用语义错误（`ai_busy`、`transfer_busy`、`recording_busy`、`transition_busy`、`timeout`），QML 直接显示对应中文。

**我们怎么落**

- `launcher/qml/main.qml` 的 `post()`、`loadQr()`、`ftpGet()`、`shuffleGet()` 目前没有超时；如果 `inetd`/脚本挂住，`busy` 会一直为 true，闲置计时也被抑制。加一个统一的 `rpc()`：`XMLHttpRequest` + `Timer(70000)` + `abort()`，所有请求走它。
- `e1web/api.sh` 的 `reply()` 增加可选 `X-E1-Status`（保持现有 JSON 不变）；`has_csrf()` 增加接受 `X-E1-Token` header（保留 query/body 兼容）。
- 请求头从 `csrf=` 查询参数逐步迁到 header，减少 token 出现在 URL/日志里的机会。

**收益**：解决“控制口半死不活 → UI 永远 busy”的一类真实故障；不改协议主体，只加超时和兼容 header。

### 4.3 热点空闲 180 s 自动关闭 + 恢复原 Wi‑Fi（价值高，改动中）

**它怎么做**

- 热点模式不是简单起 hostapd：`management-ap.sh` 生成 `p2p0` 的 hostapd/dnsmasq 配置，网段 `172.31.240.20-29`，网关 `172.31.240.1`。
- `ap-idle-hotspot.sh:239-264`：`initial_deadline = uptime + 300`，`idle_seconds = 180`；有传输/录音等活动时刷新 deadline，空闲 180 s 就关热点。
- 关闭时恢复：
  - 保存 `wpa_supplicant.conf`、`hostapd.conf`、`dnsmasq.conf` 的 sha256；
  - 保存 `wpa_cli list_networks` 中被启用的网络 id；
  - 关 hostapd/dnsmasq，删 `172.31.240.1/24`，把 `p2p0` 设回 managed；
  - 重新 enable 原网络并 `select_network/reconnect`，恢复 `update_config`；
  - 恢复 `p2p0` 原地址。
- 同网模式不自动关，需要手动结束（帮助页也这么写）。

**我们怎么落**

- 现有 `e1web/tools/ap-start.sh` 已经会起 hostapd/dnsmasq、保存 `p2p-addr-original`；`ap-stop.sh` 会恢复 p2p 地址。缺口是：
  1. 没有空闲计时/自动 stop；
  2. 没有保存/恢复 `wlan0` 的 wpa 网络启用状态和 `update_config`；
  3. 没有把“有传输/有连接”作为活动信号。
- 在 `e1web/tools/` 增加 `ap-idle.sh`（或把逻辑并进 `ap-start.sh` 的后台 watchdog）：启动时快照 `wpa_cli -i wlan0 list_networks` 的 enabled id、`get update_config`、`/data/cfg/wpa_supplicant.conf` 哈希；每 5 s 检查 `/proc/net/tcp` 是否有活跃连接或 `e1ftpd`/`shufflectr` 传输；180 s 无活动调用 `ap-stop.sh`，并按快照恢复 wlan0。
- 不复制它的 `management-ap-worker.sh` 代码，只按同样的状态机实现；我们的 busybox 环境已经具备 `wpa_cli/iw/ip/hostapd/dnsmasq`。

**收益**：热点不会一直开着耗电/干扰原厂 WiFi；退出热点后原生 UI 能直接拿回网络。改动集中在我们已有的两个 AP 脚本，属于“补状态机”。

### 4.4 安装后的运行态自检（价值高，改动低）

**它怎么做**

`post-install-check.sh` 不是只看文件存在，而是等“应用真的起来”：

- 轮询 `pidof SogouE1`，要求 `/proc/<pid>/exe` 指向新目录，并且 `/userdata/log/e1.log` 出现 `E1_RELEASE_READY 2.5 正式版`（QML 树加载完成的哨兵）。
- 检查 `127.0.0.1:18081`、`127.0.0.1:18083` 在听。
- 检查 `/proc/<pid>/maps` 里有 `libe1rtc.so`、`runtime-scope.so`、`libsttsdk.so`、`libDeviceIo.so`。
- 检查 mount namespace 与 pid 1 不同，`/etc/sogou/front-config` bind 存在。
- 检查 SQLite `PRAGMA integrity_check`、蓝牙服务进程、所有可执行位、网页/QML 关键文件。
- 失败就 `E1_INSTALL_CHECK_FAILED`，trap 回滚。

**我们怎么落**

- `launcher/install/install.sh` 现在已有：payload 哈希、目标文件哈希/权限、关键字符串、18080 监听、可选 ELF 哈希。缺的是“UI 真的接管了屏幕”和“18090 也在”。
- 新增 `launcher/install/postcheck.sh`，在现有 install.sh 的 post 段调用：
  - `qmlscene` 进程存在，`/proc/<pid>/fd` 里有 `/dev/dri/card0`（说明 DRM 接管成功；这正是 `run.sh` 启动 watchdog 判定的同一条件）；
  - `/tmp/e1launcher.log` 在最近 N 秒没有 `qml:` 报错；
  - `127.0.0.1:18080` 和 `:18090` 都在听（18090 只在 ShuffleDrummer 启动后才有，可做成“若 webroot 存在则要求可启动一次再停”）；
  - `token.js` 权限 600，`main.qml` 哈希与 manifest 一致。
- 在 `run.sh` 里等 qmlscene 拿到 DRM fd 后写 `/tmp/e1launcher.ready`（带 pid、时间），postcheck 等这个哨兵，而不是只 `sleep`。

**收益**：把“文件装对了但屏幕黑/没接管”的失败挡在部署阶段；改动就是加一个脚本和几行调用。

### 4.5 空间预算 + 只留一份完整备份 + 安装忙碌门（价值中高，改动低）

**它怎么做**

- `install-space.conf` 明确 `payload_kb/unpack_kb/reserve_kb`，安装前用 `df -Pk` 算 `required`，不足先清理旧备份，再报差额。
- `install-storage.sh commit` 只保留一份完整旧版本（`e1wireless.previous` 标记），`prune` 删除前检查 `/proc` 引用、再校验完整性、拒绝符号链接。
- 安装前的忙碌门用 `/proc/<pid>/fd` 看是否占用 sdcard/snd/欢迎音；还检查定时录音 phase、转写 lock、游戏进程、蓝牙麦克风、无线管理、删除恢复、多个 SogouE1。

**我们怎么落**

- `launcher/install/install.sh` 的 `BACKUP=$ROOT/userdata/e1-install-backup/$TS` 目前只增不减。加：
  - `launcher/install/space.conf`（payload 大小、解包大小、reserve 32 MB）；
  - 安装前 `df -Pk /userdata` 预算检查；
  - `commit` 后只保留最新一份完整备份（先验证 `SogouE1/run.sh/main.qml` 等关键文件存在且非链接），旧备份删除前检查 `/proc/*/maps|fd` 是否引用；
  - 安装前检查 `pidof qmlscene`（应 0 或 1）、`/proc/<pid>/fd` 是否占用 `/mnt/sdcard`/`/dev/snd`、是否有原生 `SogouE1` 在录音。
- 我们的备份比它小得多（脚本+QML，约几百 KB），但策略仍值得有，尤其是以后把 e1web/媒体文件纳入部署时。

**收益**：避免 userdata 被历史备份占满；避免在录音/传输中替换 UI；改动集中在一个安装脚本。

### 4.6 页面基础件 + 滑动返回预览（价值中，改动中）

**它怎么做**

- 所有原厂风格页继承 `SogouPage.qml`，用 `Config.SIZE_SCREEN_WIDTH/HEIGHT`、`Config.COLOR_THEME_BACKGROUND`，并声明：
  - `canSwitchToRecord` / `canSwitchToAssistant`：当前页是否允许原厂内核切回录音/助手；
  - `enableSlidePop`：是否允许左边缘右滑返回；
  - `swipeBackPreview()` / `swipeBackContext()`：拖动时预览上一页的状态，松手取消要恢复。
- `SwipeBackController.qml` 统一处理：按下→拖动→预览→释放→真正 `pop` 或回滚；保存 `contentX/contentY` 等滚动状态，失败时恢复。
- 页面用 `stack.push(file:///…, StackView.Immediate)`，返回用 `stack.pop()`。

**我们怎么落**

- 我们目前是一个 37.8 KB 的 `main.qml`，用 `Flickable.contentX` 做两页滑动；功能少时没问题，但继续加页会膨胀。
- 低成本拆法（不引入 StackView）：
  - `launcher/qml/pages/Home.qml`、`Tools.qml`、`QrPage.qml`，各自暴露 `enter()/leave()/canIdle`；
  - `launcher/qml/components/SwipeBack.qml` 只做“拖动预览 + 取消恢复”，先服务工具页；
  - `run.sh` 从 `cp main.qml` 改成 `cp -r qml/.` 到 `/tmp/e1launcher/`，manifest 跟着更新。
- 不必照搬它的 9 KB 控制器；先实现“拖动时露出上一页 30% + 松手回弹/切换”，保持现有 48 px 阈值和 160 ms snap 动画。

**收益**：为后续加页留结构；滑返预览是原厂用户熟悉的交互。改动中等，建议在确实要加第三页时再做。

### 4.7 PWA 壳与“添加到主屏幕”（价值中低，改动很低）

**它怎么做**

- `web-management.html` 引入 `app.webmanifest`、`apple-touch-icon.png`、`app-icon-192/512.png`，`theme-color`、`apple-mobile-web-app-capable`，帮助页有“添加到手机主屏幕”的步骤。
- `app-login.html` 处理固定名称不可用时的登录兜底。

**我们怎么落**

- 只给我们自己的页面加，不动 ShuffleDrummer webroot：
  - `e1web/drum.html` 增加 `<link rel="manifest" href="/manifest.webmanifest">`、`theme-color`、`apple-touch-icon`；
  - 新增 `e1web/manifest.webmanifest` 和两个图标（可用现有素材生成，不必用它的 PNG）；
  - `api.sh` 对 `/manifest.webmanifest`、`/icon-*.png` 返回正确 MIME。
- 这样手机把 `http://E1:18080/` 加到桌面后像 App 一样打开，减少每次输地址。

**收益**：体验改善明显、风险极低；不涉及权限和系统行为。

---

## 5. 不适合我们 / 明确不搬的东西

1. **原厂 1.2.6 的完整二进制 fork（8.56 MB）**
   它必须绑定 `/usr/bin/SogouE1` 的 sha256 `802e70e6…`，并且依赖 `libsttsdk.so`、`libDeviceIo.so`、`libQt5WebKit` 等原厂库。我们没有这些库的源码/许可，也不需要为了入口页去维护一个 Qt 应用。**不搬。**

2. **私有 mount namespace + LD_PRELOAD 注入（`unified-start`/`runtime-scope.so`）**
   它是为了在原厂进程内替换 `/etc/sogou/front-config`、隔离 RTC/麦克风。我们的 qmlscene 不加载原厂配置，也不需要骗过原厂路径。**不搬。**

3. **Go 服务与大型运行时（`e1-bailian` 7.47 MB、`e1-local-name` 3.60 MB、电台 5.83+3.15 MB）**
   体积大、构建链未知、和原厂录音/转写数据格式耦合。**不搬**；如果以后要 AI 转写，应单独评估 API/存储，不要直接塞进 launcher。

4. **把新增页编进原厂 qrc / 修改原厂页面树**
   这需要二进制级补丁，和我们“轻量 qmlscene + 回原生”的路线冲突。**不搬。**

5. **蓝牙音频/麦克风的 `LD_PRELOAD` 方案（`bluetooth-player.so`、`btmic-dbus`）**
   它依赖原厂 BlueZ/bluealsa 版本和 D-Bus 策略，且 `.so` 无源码。我们目前的 `bt-up.sh` + `bluetoothctl` 扫描已满足鼓机/PicoLoop；音频/麦克风是另一个项目。**不搬。**

6. **它的 FTP 缺失**
   这个包没有 FTP，文件传输走 8081 HTTP 上传/下载。我们的 `e1ftpd` + `ftpctl.sh`（chroot、LAN-only、按需启动）对批量文件更合适。**不要用它的 HTTP 方案替换我们的 FTP**；可以另外加“浏览器上传”作为补充，但不是优先项。

7. **开机动画素材与一次播放逻辑**
   `boot-original.png`/`boot-doge.jpeg` 是它的品牌素材；`BootConfig.qml` + `boot_id` 只播一次的做法可以借鉴，但我们的 `QT_LINUXFB_DRM_LOGO` 已经能显示开机图，没必要为动画增加启动延迟。**素材不搬，逻辑可选。**

反过来，**热点空闲 180 s 自动关闭是适合我们的**（我们已有 AP 工具），已放在 §4.3；不要因为它叫“热点”就以为必须依赖原厂，hostapd/dnsmasq 我们也能跑。

---

## 6. FTP / 网络 / 蓝牙 / 二维码：谁更稳

### 6.1 网络

| 维度 | 改造版 2.5 | 我们 |
|---|---|---|
| 同网模式 | 手机与 E1 同一路由器；也支持 E1 连手机热点 | 同网，靠 `/data/cfg/wpa_supplicant.conf` 起 station |
| 热点模式 | `p2p0` + hostapd + dnsmasq，`172.31.240.20-29`，网关 `.1` | `e1web/tools/ap-start.sh` 同样的 hostapd/dnsmasq 配置 |
| 地址 | `e1-<16hex>.local` 或 `IP:8081` | `IP:18080` / `IP:18090`，无 mDNS |
| 切换保护 | `NetworkAdmission.qml`：30 s deadline，`transition_busy`/`recording_busy`/`transfer_busy` 语义错误 | QML 有 `netWaiting` 重试（10×），但没有服务端全局 transition 锁 |
| 热点空闲 | 180 s 自动关，恢复原 Wi‑Fi 和 p2p 地址 | 无自动关；`ap-stop.sh` 恢复 p2p 地址，但不恢复 wlan 网络启用状态 |
| 监听地址变化 | `remote-control.sh` 检测 IP 变化后重启 listener | 无；IP 变了要重新扫码/访问新地址 |
| 控制口暴露面 | 控制 18081 仅 localhost；数据 8081 局域网 | 18080 同时是控制和网页，0.0.0.0 |

**判断**：它的“热点状态机 + 恢复”更稳，值得借鉴（§4.3）；它的 mDNS 依赖一个 3.6 MB Go 二进制，我们暂时不引入。我们的 station 保活和 18080/18090 分离已经够用；如果要更安全，可把“只给 QML 用的控制路由”绑到 127.0.0.1 的第二个端口（类似它的 18081），但这会改动 QML 和 api.sh，属于中期项。

### 6.2 二维码

| 维度 | 改造版 2.5 | 我们 |
|---|---|---|
| 生成 | 原厂 qrc 的 `qrcode.js`，QML Canvas 200×200 | `e1qr` 生成 PBM，QML Canvas 288×288 |
| URL | `http://IP:8081/pair#<48hex>`；或 `http://e1-xxx.local:8081/pair#…` | `http://IP:18090/t/<长期token>/`；drum 用短命 `token.drum` |
| 凭证位置 | fragment，不进请求/日志 | path，会进访问日志/书签 |
| 票据 | 每次管理会话新生成，48 hex，单次校验；关闭即删 | 无“每次扫码票据”；长期 token 或 TTL token |
| 会话 | `E1Session` HttpOnly/SameSite=Strict/90 天；Basic 兜底 | `e1tok`/`e1dtok` cookie；query token 可换 cookie |
| 手动回退 | “网址与账号”页显示 IP/账号/密码 | 工具页显示 URL；无账号密码页（我们的 token 即凭证） |
| 防重放 | 票据与 `qr-ticket` 严格相等，单次 | drum token 有 TTL，但可重复使用至过期 |

**判断**：它的票据设计在“扫码入口”这一层更安全；我们的 `e1qr` + Canvas 渲染更简单、离线可用。建议保留 `e1qr`，只把 URL 换成一次性票据（§4.1）。

### 6.3 蓝牙

| 维度 | 改造版 2.5 | 我们 |
|---|---|---|
| 协议栈 | 原厂 BlueZ + bluealsa；不改系统蓝牙配置，运行时 `LD_PRELOAD` 扩展 MPRIS | `bt-up.sh` 起 `rtk_hciattach` + `bluetoothd`；读原生配置，不写 |
| 设备列表 | `e1-bt-list` 一次 D-Bus 查询，输出 JSON：`addr/name_hex/paired/connected/seen`；QML 1.5 s（扫描）/4 s（空闲）轮询 | `/api/bt/devices` 解析 `bluetoothctl devices/info`，输出 `mac/name/paired/trusted/connected/selected`；无 `seen`/`name_hex` |
| 连接 | 原厂 `btSourceManager.connectSource` + 20 s 超时 | `/api/bt` action=connect + `bluetoothctl connect` |
| 音频/麦克风 | 蓝牙耳机播放、HFP 麦克风、MPRIS 按键 | 无（只做 BLE MIDI/扫描） |
| 体积 | `e1-bt-list` 15 KB + 两个 `.so` 30 KB | 纯 shell，0 额外二进制 |

**判断**：我们的设备快照已经覆盖“配对/连接/选中”，但缺少“本次扫描实际看到（seen）”和 `name_hex` 的编码兜底。可以低成本补：在 `bt_devices_json()` 里加 `seen`（扫描开始时清空、按 `bluetoothctl` 扫描事件累积），并把 name 同时输出 hex；QML 不需要大改。它的音频/麦克风 `.so` 不建议搬（无源码、绑定原厂 BlueZ）。

### 6.4 FTP / 文件传输

| 维度 | 改造版 2.5 | 我们 |
|---|---|---|
| 协议 | 无 FTP；HTTP 上传/下载（8081） | 专用 `e1ftpd`（chroot、LAN-only、按需启动）+ 18090 静态站 |
| 上传 | `web-management.html` 的“媒体文件 → 上传文件”，带 16 hex ticket/会话校验 | FTP 客户端上传；无浏览器上传 |
| 下载 | `/download/latest` 固定符号链接、`Content-Disposition`；录音/媒体列表 | FTP 浏览；18090 直接静态文件 |
| 鉴权 | `E1Session` cookie + CSRF ticket | FTP 无账号（LAN-only，启动需 18080 token）；18090 可选 token |
| 适用 | 手机浏览器，小文件/录音下载 | 批量文件、电脑 FTP 客户端 |

**判断**：批量传输我们更稳；它的“浏览器上传 + 固定 latest 下载”对手机更友好。若以后要让手机往 E1 传音乐，可以在 `e1web/api.sh` 加一个带 token、大小上限、目标目录白名单的 `POST /api/upload`，但这不是当前优先级。

### 6.5 控制口

它的 18081 只绑 `127.0.0.1`，QML 用 header token + envelope + 70 s deadline；网页 8081 是另一条数据面。我们的 18080 同时承担网页和控制，token 走 `csrf` 查询参数，QML XHR 没有超时。

**判断**：借鉴它的“控制面/数据面分离 + deadline + 语义状态”（§4.2），比搬它的功能更重要。

---

## 7. 证据与复现命令

以下命令均在 144 上执行；只读，没有写设备。

### 7.1 包与体积

```sh
Z="/data/webdav/E1改造版2.5正式版（For 原厂1.2.6） 一键安装包（Mac）.zip"
ls -l "$Z"
sha256sum "$Z"

D="/tmp/e1-study-25/E1改造版2.5正式版（For 原厂1.2.6） 一键安装包（Mac）"
find "$D" -type f | wc -l
find "$D" -type f -printf '%s\n' | awk '{s+=$1} END {print s}'

P="$D/E1 一键安装器.app/Contents/Resources/payload"
find "$P" -type f | wc -l
du -sk "$P"
```

实际输出（节选）：

```text
14774079 ...zip
8eac9536f1092a45fc91276c213a9b6a13197b28925916d34c23563468430895  ...zip
134
34238450
124
32176   .../payload
```

### 7.2 没有固件镜像 / 文件类型

```sh
find "$D" -type f \( -name '*.img' -o -name '*.bin' -o -name '*.ubi' \
  -o -name '*.squashfs' -o -name '*.rcc' \) -printf '%p %s\n'
file "$P/SogouE1" "$P/unified-start" "$P/e1-bt-list" "$P/gb-runtime.tar.gz" \
     "$D/E1 一键安装器.app/Contents/MacOS/E1Installer"
```

实际输出：

```text
（无匹配）
SogouE1: ELF 64-bit LSB executable, ARM aarch64, ... not stripped
unified-start: ELF 64-bit LSB executable, ARM aarch64, ... with debug_info
e1-bt-list: ELF 64-bit LSB executable, ARM aarch64, ... with debug_info
gb-runtime.tar.gz: gzip compressed data, ... original size 3246080
E1Installer: Mach-O 64-bit arm64 executable ...
```

### 7.3 安装顺序/回滚

```sh
nl -ba "$D/E1 一键安装器.app/Contents/Resources/device-install.sh" | sed -n '1,160p'
nl -ba "$D/E1 一键安装器.app/Contents/Resources/device-restore.sh"
nl -ba "$P/install-storage.sh" | sed -n '1,160p'
cat "$P/override.sh"
```

### 7.4 运行态自检

```sh
nl -ba "$P/post-install-check.sh" | sed -n '1,80p'
```

### 7.5 启动链路与二进制

```sh
nl -ba "$P/launch.sh" | sed -n '1,140p'
readelf -d "$P/SogouE1" | grep NEEDED
strings -a "$P/unified-start" | grep -E 'unshare|mount|LD_PRELOAD|e1wireless|front-config'
```

### 7.6 二维码/网络/蓝牙

```sh
cat "$P/ConnectionQrCode.qml"
cat "$P/qr-login.html"
nl -ba "$P/remote-http.sh" | sed -n '50,115p'
nl -ba "$P/remote-control.sh" | sed -n '190,245p'
nl -ba "$P/ap-idle-hotspot.sh" | sed -n '235,270p'
grep -n 'idle_seconds\|initial_deadline' "$P/ap-idle-hotspot.sh"
grep -n 'qr-ticket\|pair/session\|E1Session' "$P/remote-http.sh" | head
```

### 7.7 我们这边的对照证据

```sh
cd /home/doro/E1-dev
grep -n 'ensure_adb\|ensure_net\|ensure_bt\|qmlscene' launcher/run.sh
grep -n 'Qt.exit(42)\|idleTimer\|homeRows\|contentWidth: 640' launcher/qml/main.qml
grep -n '18080\|18090\|csrf\|bt_devices_json' e1web/api.sh | head -30
grep -n 'E1RS_AUTH\|token' e1web/shufflectl.sh | head -20
```

---

## 8. 未验证/待实机确认

- 安装器的实际 `adb push` 参数：二进制里只看到 `perform(adb:)`、`devices`、`shell`、stage 路径；具体 push 子命令是 Swift 内联字符串，未在明文中出现。
- 改造版新增页在二进制 qrc 里的挂载方式：payload 里能看到 `file:///userdata/system/e1wireless/...` 的外部页加载，但 `strings SogouE1` 没有这些页面路径；入口页/部分原厂页应编译在改造二进制内，具体 loader 未反汇编确认。
- 运行态行为（18081/18083 是否真的起、QML 是否显示新页、热点 180 s 是否按预期关）没有在 E1 上安装验证；本报告只基于脚本/QML 静态研读。
- `system-resources.sha256` 覆盖了哪些原厂文件未逐条展开；只看校验机制。
- 它的“不改原厂”声明本身未在真机 diff；从脚本看只写 `/userdata/system`，但 `post-install-check.sh` 会读/挂载 `/etc/sogou/front-config`（bind 到 `/userdata/system/front-config`），属于运行时视图，不是分区写入。

## 9. 手机 ↔ E1 控制功能评估（对照包内实际代码）

本节只做评估，不改任何代码。证据均来自 2.5 包 `payload/` 下的脚本与 QML；行号以包内文件为准。

### 9.1 机制总览：两条独立通道，不是“把原生页面注入手机”

这套控制分成两段，中间用文件队列解耦：

```
手机浏览器 ──HTTP/8081──> remote-http.sh（inetd, nobody）
                              │  写 $runtime/remote/ctrl/command
                              ▼
                        remote-control.sh（常驻轮询 + 状态快照）
                              │  调用 record-operation.sh / radio-control.sh / e1-media-files ...
                              ▼
                        原厂 QML / 原生子系统（录音、媒体、屏幕、蓝牙…）
```

```
启动器 QML（LocalControl.qml）──HTTP/127.0.0.1:18081──> api.sh
                              │  直接 exec 各控制脚本
                              ▼
                        同一批原生子系统（蓝牙耳机、GB、电台、ASR、远程会话…）
```

- **本机控制通道**：`serve-local.sh` 只有一行，inetd 在 `127.0.0.1:18081` 上以 root 跑 `api.sh`；`LocalControl.qml` 向 `http://127.0.0.1:18081/e1/<route>` 发 POST，带 `X-E1-Token` 与 `X-E1-Envelope: 1`，QML 侧 70 s 超时并用响应头 `X-E1-Status` 覆盖 HTTP 状态码。它只服务本机，不对外。
- **远程控制通道**：`management-ap.sh` 用 hostapd 在 `p2p0` 起 WPA2 热点（SSID/密码取自 `profile/hotspot.profile`），DHCP 池 `172.31.240.20–29`、租约 5 分钟；`remote-control.sh` 把本机在热点网段的 IP 写成 `endpoint`，并生成 `endpoint:8081` 的 inetd 条目，以 `nobody` 跑 `remote-http.sh`。手机连热点后访问 `http://<ip>:8081/`。
- **“页面注入”的真实含义**：它不往原厂页面里注 JS，而是自带一套独立 PWA 页面（`remote.html` 73 行、`web-management.html`、`qr-login.html`、`recordings.html`），安装时由 `remote-control.sh` 第 219 行用 `sed` 把 `__CSRF__` 替换成当前令牌、`__MODE__` 替换成 `index`/`manage`，生成 `$ctrl/index.html`、`$ctrl/manage.html`；`remote-http.sh` 的 `GET:/`、`GET:/manage` 只是 `cat` 这两个文件。所以“注入”= 服务端模板替换 + 自有页面，与原厂 WebView 无关。
- **命令执行是异步队列**：页面 POST `/api/start` 等只把 `<ticket> <action> <deadline>` 写进 `$ctrl/command` 并立刻 202；`remote-control.sh` 轮询消费，执行结果写 `$ctrl/result`；页面再轮询 `/api/status` 拿 `phase/seconds/ticket/result`。远程 HTTP 进程从不直接碰 QML。

### 9.2 鉴权链（五层，逐层收紧）

1. **网络层**：WPA2-PSK 热点，密码来自 `hotspot.profile`；DHCP 只发 10 个地址，租约 5 分钟。
2. **一次性扫码票据**：`GET /pair` 只在 `enabled` + 会话存活时返回 `qr-login.html`；二维码内容是 `http://<ip>/pair#<48-hex>`，票据来自 `/dev/urandom` 24 字节（`remote-control.sh` 第 199 行），且写入 `seen-tickets` 防重放。`POST /pair/session` 要求 `Origin` 精确等于 `http://$host`、`Content-Length=48`、正文是 48 位小写十六进制且与 `$ctrl/qr-ticket` 相等；成功后下发 `E1Session` Cookie（HttpOnly、SameSite=Strict、Max-Age 7776000，即 90 天）。另有 Basic 认证回退（`access.profile`），供不支持扫码的客户端。
3. **CSRF 令牌**：`GET /api/session` 返回 `request_token`（来自 `$ctrl/csrf`）；所有写操作必须带匹配的 `X-E1-Request`，且 `Origin` 必须等于 `http://$host`。少数控制台命令允许空 Origin。
4. **控制权锁**：新客户端拿 `E1Client` Cookie；`$ctrl/controller` 记录当前 owner，心跳 15 s 过期自动释放；非 owner 的 POST 直接 423；`/api/control/takeover` 在无 pending 命令时可抢占，避免两人同时按“开始录音”。
5. **命令票据与幂等**：每个写请求携带 16-hex `X-E1-Command`；入队 deadline 为 `now+6` 秒；重复票据返回 202 不重复执行；`$ctrl/result` 只保留“最近一次 ack/result”，`/api/status` 对未知值统一降级为 `failed`。

此外还有资源白名单：录音只允许 `^[0-9]{4}\.[0-9]{2}/[0-9]{14}_[A-Za-z0-9_-]+\.(wav|mp3)$` 且必须 `readlink -f` 后仍在 `recording_root` 内；下载只开放固定的 `files/latest` 符号链接；媒体 id 限定十六进制；ASR key 限定 `^sk-[A-Za-z0-9_.-]{1,500}$`。

### 9.3 它能做什么（按路由清单）

`api.sh`（本机 18081）覆盖：

| 域 | 路由 | 能力 |
| --- | --- | --- |
| 蓝牙耳机 | `bt-headphones/snapshot` | 已配对设备列表 |
| 实验音频 | `experimental/*` | read/prepare/restored/commit，参数级调音 |
| 录音准入 | `operation/record-admit|release` | 与操作互斥 |
| 组织器代理 | `organizer/*` | 转发 `e1-bailian` |
| GB 模拟器 | `gb/*`、`gb/start/<hex>` | 启动/存档/诊断 |
| 电台 | `radio/start|stop|status|favorite|preferences|catalog` | 网络电台 |
| 蓝牙麦 | `btmic/status|stop|pairing|start/<power>` | BLE 麦克风 |
| 电子书 | `book/*` | 阅读器 |
| 媒体库 | `media/*` | 音乐/书/有声书 |
| 录音信息 | `record-info/*` | 时长/格式/场景 |
| 转写 | `transcription/*`、`web-transcribe/*` | 百炼 ASR、结果保存 |
| 日程 | `schedule/*` | 待机/定时录音 |
| 远程会话 | `remote-open|remote-manage|remote-manage-ap|remote-close`、`remote-sync/*` | 开关热点/同步 |
| ASR 配置 | `asr-setup/*` | 模型与 key |
| 删除 | `delete-next|check|done` | 两阶段删除 |
| 恢复 | `recover-ui`、`recover` | UI/会话恢复 |
| 状态 | `status`、`profile`、`access-profile`、`access-save`、`save`、`stop` | 会话、热点账号 |

`remote-http.sh`（远程 8081）在录音笔场景下另加：`/api/session`、`/api/control/release|takeover`、`/api/status`、`/api/start|stop|settings/*|schedule/*|delete/*|transcribe/*|display/*`、`/api/device`、`/api/catalog/*`、`/api/transcript`、`/api/files`、`/recordings/*`、`/download/latest`、`/api/display`（亮度 25/50/75/100、熄屏 30–300 s 或常亮、音量 0–100、关机/待机、电池百分比、降噪 natural/voice）、`/api/media*`（上传/删除/列出音乐与书）、`/api/network-settings`（热点/接入点改名改密）、`/api/asr-config`。

一句话：**它能远程完成“录音—改设置—看状态—下载/删除—转写—改屏幕/网络/媒体”的整条链路**，但所有业务能力都建立在原厂 QML/DBus/数据库（`/userdata/databases/E1-DATA.db`、`/mnt/sdcard/tempUser`、百炼 SDK）之上，脚本只是调度。

### 9.4 移植到 e1rs 的可行性

我们现有 e1rs 是 std-only Rust 单二进制（18090），已经有：

- `ticket.rs`：48-hex 一次性票据、300 s TTL、消费即删、原子写文件；
- `auth.rs`：共享口令，支持 `?k=`、`e1rs` Cookie、`X-E1RS-Token`、`/t/<ticket>/` 前缀，常量时间比较；
- `ws.rs` + `cmd fifo`（`/tmp/e1-cmd.fifo`）：命令通道雏形；
- `http.rs`：静态文件、Range、缓存头；页面用 `include_str!` 编进二进制。

缺的是 2.5 那套“**多客户端会话语义**”：CSRF 令牌、控制权锁/接管、命令票据 + deadline + 状态契约、固定白名单下载、以及热点 AP 生命周期。这些与业务无关，可独立移植。

**可移植（建议做）**

1. `GET /api/session` 返回 `can_control/has_controller/request_token`，写请求校验 `X-E1-Request` + `Origin`（同源检查在 AP 场景就是 `http://<ap-ip>:18090`）。
2. 控制权锁：用 `Mutex<(client_id, heartbeat)>` 替代文件；15 s 心跳、takeover 前检查无 pending 命令、非 owner 423。
3. 命令票据 + 状态：`/api/status` 固定字段（`phase/ticket/result/pending`），重复票据幂等；deadline 用 `Instant` 而非文件时间戳。
4. 下载/上传白名单：只开放 `/mnt/sdcard/e1-linux/drum/samples` 之类固定根，`realpath` 校验；拒绝符号链接逃逸。
5. 扫码页模板：沿用现有一次性票据，`/pair` 页把票据放 URL fragment，`POST /pair/session` 换 Cookie（e1rs 已有 cookie，只需把 48-hex 票据与 cookie 绑定）。

**不建议移植（业务重、绑定原厂）**

- 录音开始/停止、日程、转写、媒体库、GB、电台、蓝牙麦、电子书、实验音频：这些不是“控制通道”问题，而是要在 Rust 里重写 `record-operation.sh` 所依赖的原厂 QML/DBus/SQLite/阿里 SDK 交互；工作量以周计，且原厂升级即失效。
- 录音笔的热点自动开关与 180 s 空闲回收：用户已明确不做这条；且 `p2p0` 与原生 Wi-Fi 互斥，误配会把设备踢下线。
- 90 天长期 Cookie：对固定热点可以接受，但不如 e1rs 现在的短期票据 + 会话 Cookie 干净。

### 9.5 需要改哪些地方（若做“部分移植”）

| 位置 | 改动 | 规模 |
| --- | --- | --- |
| `experiments/e1rs/src/main.rs` | 增加 `/api/session`、`/api/control/*`、`/api/status`、`/pair`、`/pair/session` 路由 | 中 |
| `experiments/e1rs/src/auth.rs` | 增加 CSRF 令牌生成/校验、Origin 同源判断；Cookie 增加 HttpOnly/SameSite 属性 | 小 |
| 新增 `session.rs` | `Mutex<Controller>` + heartbeat + pending 计数 | 小 |
| `experiments/e1rs/src/http.rs` | 支持自定义响应头（`Set-Cookie`、`X-E1-Status`）与 423/409 语义 | 小 |
| `e1web/api.sh` 或新脚本 | 可选的 AP 启停包装（若要做手机直连） | 中 |
| 前端 `web/index.html` | 加“接管控制/只读”提示、状态轮询 | 小 |

**工作量**：只做“单客户端控制 + 一次性票据 + 状态契约 + 固定下载”，约 3–5 人日（含真机联调）；若加 AP 自启停与多客户端接管，约 1–1.5 周。做到 2.5 那种“录音全链路远程”，至少 3–4 周且需原厂接口逆向，不建议。

### 9.6 风险

- **网络互斥**：AP 模式会占用无线接口，和现有 LAN 部署冲突；误操作可能让 18080/18090 从局域网不可达。
- **明文 HTTP**：8081 是明文，安全性完全依赖 WPA2 与一次性票据；不要把长期口令放进 URL。
- **权限**：2.5 的远程 HTTP 以 `nobody` 运行，靠文件属主和 `flock` 隔离；我们若用 root 单进程，需要自己保证路径校验，不能信任客户端传来的绝对路径。
- **升级耦合**：2.5 的所有业务脚本都假设原厂 1.2.6 的目录与数据库结构；移植业务等于绑定该版本。
- **长期 Cookie**：90 天 `E1Session` 一旦泄露，在热点内可长期控制；e1rs 现有 300 s 票据模型更稳。
- **状态机复杂度**：`phase` 有 `idle/recording/paused/saving/memo/busy/error`，`result` 有二十余种取值；客户端必须容忍未知值（2.5 自己就把未知降级为 `failed`），否则一次原厂改动就会让页面卡死。

### 9.7 明确建议：**部分移植**

**值得移植的是“控制通道的骨架”，不是它的业务。**

- 已经具备：一次性扫码票据、Cookie 鉴权、WebSocket/命令 FIFO —— e1rs 已有雏形，继续补齐即可。
- 下一步最划算：CSRF + 控制权锁 + `/api/status` 契约 + 固定白名单下载。这四样能把 e1rs 从“只读页面”变成“可安全地被手机操作”，且不碰原厂任何代码。
- 不建议做：录音/转写/媒体/GB/电台全套业务迁移，以及热点 180 s 自动回收（用户已明确不做）。这些投入大、与原厂版本强耦合，收益远低于维护成本。

**结论**：2.5 的手机控制是一套设计成熟的“远程控制网关”，其价值在协议与边界（票据、Origin、CSRF、控制权、deadline、白名单），不在功能列表。把这些协议移植到 e1rs，用 3–5 天换一个可审计、可撤销的远程控制面；业务功能保持“原生页面 + launcher 回原生”的现有路线。

## 10. 一句话总结

**它是一个“原厂应用的深度改造 fork + 可逆安装器”，我们是一个“轻量入口 + 回原生”的 launcher。** 功能上它更全，但绑定原厂 1.2.6 和 8.5 MB 二进制；工程上最值得学的是它的**扫码票据、控制口 deadline/语义状态、热点空闲回收、安装后运行态自检、备份保留策略**——这些都能以很小的改动落到我们现有的 `e1web/`、`launcher/` 里。
