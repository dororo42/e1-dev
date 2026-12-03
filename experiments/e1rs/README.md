# e1rs — 面向 E1 的零依赖 Rust 静态/中继服务器 PoC

状态：**可在 144 上交叉编译，已在 144 本机（native）与 qemu-aarch64 下通过功能自测**。
真机（E1）运行、BLE 主机链路、与音频引擎并发均**未验证**（设备本轮不在线）。

## 为什么是 std-only

设计主机只能通过 `http://127.0.0.1:10800` 代理出网，crates.io 常被挡。
PoC 因此不引入任何 crate：HTTP、WebSocket、SHA-1、base64、HTTP date 全部自己实现，
`cargo build` 在 `CARGO_NET_OFFLINE=true` 下可完成。

## 构建（在 144 上实测）

工具链：官方 dist **rustc/cargo 1.93.1 (x86_64)**，配 dist `rust-std 1.93.1 aarch64`，
链接时用 Xenial arm64 **glibc 2.23** sysroot 做静态链接（E1 设备是 glibc 2.26，兼容；服务不用
`getaddrinfo`/NSS，静态 glibc 的已知坑不涉及）。

```sh
export PATH=/tmp/e1rust/official/bin:$PATH
export CARGO_HOME=/tmp/e1rust/cargo-home CARGO_NET_OFFLINE=true
export CARGO_BUILD_TARGET=aarch64-unknown-linux-gnu
export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_LINKER=aarch64-linux-gnu-gcc
export CARGO_TARGET_DIR=/tmp/e1rust/poc-target
export RUSTFLAGS="-C link-arg=--sysroot=/tmp/e1rust/xenial -C target-feature=+crt-static"
cargo build --release          # 源码目录：144:/tmp/e1rust/poc/e1rs
```

产物（实测）：

```
e1rs: ELF 64-bit LSB executable, ARM aarch64, statically linked, stripped
size 1,124,696 B   （无 .dynamic，qemu-aarch64 直接可跑）
```

原生 x86_64 同一份代码：391,536 B；单 WS 客户端时 `VmRSS 2,580 kB`、`Threads 2`
（`VmSize 206 MB` 主要是默认 2 MiB 线程栈的虚拟占用，常驻很小）。

## 已验证（144，命令 + 结果）

全部通过 `qemu-aarch64 ./e1rs`（aarch64 静态产物）与 native 产物实测：

| 项 | 命令要点 | 结果 |
|---|---|---|
| 访问码 | 无凭据 GET `/api/ping` | `401` |
| 访问码 | `?k=<token>` / `X-E1RS-Token` / Cookie | `200` |
| 二维码入口 | `GET /t/<token>/` | `302` → `/`，`Set-Cookie: e1rs=<token>`；错码 `401` |
| 首页 | `GET /`（带 cookie） | `200`：有 `<root>/index.html` 时优先，否则回退内嵌页 |
| 静态文件 | `GET /assets/sample.wav` (100000 B) | `200` `audio/wav` len=100000 |
| Range | `Range: bytes=0-9` | `206`，`Content-Range: bytes 0-9/100000`，body 10 B |
| 后缀 Range | `Range: bytes=-4` | `206` |
| 416 | `Range: bytes=999999-` | `416`，`Content-Range: bytes */100000` |
| 缓存 | 带 `If-None-Match: "<len>-<mtime>"` | `304` |
| 缓存头 | wav | `Cache-Control: public, max-age=3600`，`Accept-Ranges: bytes`，`ETag`，`Last-Modified` |
| 目录穿越 | `/../etc/passwd`、`/%2e%2e/etc/passwd` | 均 `404` |
| HEAD | `HEAD /assets/page.html` | `200`，头齐全、无 body |
| WebSocket | 手写握手（Sec-WebSocket-Key） | `101 Switching Protocols` |
| WS 数据 | demo 节拍源 | 连续收到 `{"type":"midi","seq":n,"status":144,...}` 文本帧 |
| 真实 FIFO | 写入 `90 3C 64 3E 50 80 3C 00`（含 running status） | 依次解析出 noteOn 60、noteOn 62(vel 80)、noteOff 60，seq 1/2/3 |
| 命令口 | `POST /api/cmd` 写入 `play 1` + `bpm 140` | `200 ok`，命令 FIFO 读端收到两行 |
| 引擎未跑 | cmd FIFO 无读端 | `503 engine_not_running`（O_NONBLOCK 打开失败，不阻塞） |

## 模块

| 文件 | 职责 |
|---|---|
| `src/main.rs` | 配置（env，token 可由 `E1RS_TOKEN_FILE` 读取）、`/t/<code>/` 302 种 cookie、监听循环、路由、每连接线程（上限 64） |
| `src/net.rs` | 原始 socket + `SO_REUSEADDR`（std 的 TcpListener 不设它，control.sh 重启会撞 TIME_WAIT） |
| `src/http.rs` | 请求解析（16 KiB 头 / 1 MiB body 上限）、路径百分号解码、安全 join、MIME、ETag/Last-Modified/304、单段 Range/206/416、64 KiB 分块发送 |
| `src/ws.rs` | RFC6455 握手（SHA-1+base64）、服务端文本帧/心跳、专用读线程做断线检测 |
| `src/auth.rs` | 恒定时间比较；`?k=`、Cookie、Header、`/t/<code>/` 前缀四种入口 |
| `src/midi.rs` | FIFO 读取线程、running-status 状态机、sysex/系统消息丢弃、事件 JSON 广播、命令 FIFO 非阻塞写 |
| `src/util.rs` | SHA-1、base64、百分号解码、IMF-fixdate |
| `src/log.rs` | 单行日志到 stderr（由启动脚本重定向） |
| `web/index.html` | 独立编写的前端：16 pad、BPM/走带、WS 事件、401 时提示输入访问码 |

## HTTP 语义与限制

实现：单请求/连接（`Connection: close`）、GET/HEAD、单段 Range、ETag/304、MIME、静态根目录、
内嵌首页、`/api/state`、`/api/cmd`、`/ws`。

未实现（按需再加）：keep-alive、chunked、gzip/br、多段 Range、TLS、目录列表、
WebSocket 客户端消息处理（客户端只收不发；Ping/Pong 由服务端发）。

## 访问码与二维码（评估结论）

- 现状：api.sh 是**单一静态 token**（URL query + cookie），QML 走回环；设备上已有 `e1qr`
  二进制可把 URL 渲染成二维码。launcher 的 ShuffleDrummer 按钮经 `shufflectl.sh` 以
  `E1RS_TOKEN_FILE` 传入同一 token，网页根目录可整体替换。
- PoC 已实现 token 的四种入口 + `/t/<code>/` 路径前缀（二维码最省事的编码形式）。
- **不建议现在做"每会话一次性码"**：需要服务端保存签发/过期/单次消费/绑定来源状态，
  收益只在"超出家庭局域网、多人可访问"的场景；在隔离 LAN 内静态长 token + 二维码足够。
  若以后要做，落在 `auth.rs`（签发/校验）与 `sessions` 小表即可，不影响路由。

## BLE MIDI：现状机制（源码确认）

E1 上没有 ALSA seq、没有 bluealsa，也没有用 BlueZ D-Bus API。实际链路是：

1. 启动链（`launcher/run.sh` / `e1web/bt-up.sh`）：rfkill unblock →
   `rtk_hciattach -n -s 115200 /dev/ttyS4 rtk_h5` → 等 hci0 → `hciconfig up` →
   `bluetoothd -C -n -d -E` → `bluetoothctl power on`。
2. 桥 `picoloop-e1/tools/e1-ble-midi-bridge.sh`：MAC 取自 `e1web/bt-device.conf`（Web UI 选设备），
   `bluetoothctl` 交互式 GATT：`menu gatt` → `list-attributes` 按标准 BLE-MIDI UUID
   `7772e5db-3868-4112-a1a9-f2669d106bf3` 找特征 → `select-attribute` → `notify on`；
   保持 stdin 打开并每 3 s 比对 `bt-device.conf`，MAC 变了就退出重连；外层 2 s 监督循环重启。
3. 过滤 `e1-ble-midi-filter.awk`：BLE 包 = `[header 0x80..0xBF][timestamp...][message]`，
   按 bit6 续时戳；展开 running status；只保留 8n/9n/Bn（丢弃 C0/D0），sysex 跳过；
   每条约化成 `8080<status><d1><d2>` 十六进制行。
4. Shell 把十六进制逐字节转八进制追加进 `/tmp/e1-picoloop-midi.fifo`。
5. 引擎（`patch_e1_midi.py` 注入 `seq()` 的 `e1_midi_poll()`）以 `O_RDONLY|O_NONBLOCK`
   轮询该 FIFO，字节状态机解析（支持 running status），另有 8 s 常按 watchdog、
   `/tmp/e1-cmd.fifo` 命令通道、`/tmp/e1-state.json` 状态导出。

## Rust 侧复用设计（本 PoC 采用的路径）

**桥保持不变**，e1rs 作为 FIFO 的第二个读者：`midi.rs` 打开同一个 FIFO，独立实现同一套
字节语义（running status、C0/D0 丢弃、sysex 跳过），把完整通道消息以 JSON 推给浏览器。
理由：桥在真机上已被验证；替换它（native D-Bus GATT）需要 dbus crate 或手写 D-Bus，
离线构建困难且要重新验证配对/重连，收益只是“少一个 bluetoothctl 进程”。

后续可选（未做）：用 Rust + `zbus`（vendored）实现 `GattCharacteristic1.StartNotify`，
彻底去掉 bluetoothctl + awk；或仅把 awk 的 demux 搬进 Rust（保留 bluetoothctl 文本流，风险最小）。

连接/配对/重连/多设备：
- 配对：仍由 `api.sh`/`bluetoothctl` 完成并 `trust`，MAC 落 `bt-device.conf`；桥自动重连。
- 重连：桥 2 s 监督 + MAC 变更退出；e1rs FIFO 读线程 EOF 后 200 ms 重开，互不依赖。
- 多设备（设计，未实现）：每 MAC 一条 FIFO（如 `/tmp/e1-midi-<mac>.fifo`），e1rs 同时读多路，
  JSON 里加 `src` 字段，前端按来源分轨；当前单 FIFO 只支持一台活动设备。

## 真机待验证清单（本轮均未做）

1. 静态 aarch64 二进制在 E1（内核 4.4.143）上启动、绑定端口、Cookie/WS 行为。
2. `SO_REUSEADDR` FFI 在设备上重启不撞 TIME_WAIT。
3. 与 api.sh(18080) 并存时端口/内存/线程表现（建议 e1rs 用 18090 一类独立端口）。
4. 与 picoloop 引擎同时读 FIFO 的字节分流是否正确（FIFO 多读者是广播语义）。
5. 真实 BLE 键盘/打击垫经桥 → FIFO → WS 的端到端延迟与丢包。
6. `bt-up` 的 ttyS4 与 linuxfb 共用 UART 的实际风险（服务本身不碰串口）。
7. 音频引擎播放时 WiFi/浏览器并发的 CPU/内存水位（512 MB 设备）。
8. 无 TLS 的局域网暴露面与 token 长度/轮换策略。

## 前端独立性

`web/index.html` 为独立实现：未引用、未复制 shuffledrummer-offline 的任何源码或素材；
仅按“16 pad + 走带 + BPM + 事件显示”的功能行为重写。仓库不包含其 437 个 wav 素材。
