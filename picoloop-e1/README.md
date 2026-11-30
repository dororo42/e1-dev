# picoloop E1 headless port

第一阶段目标：在 GitHub Actions 中用 aarch64 工具链编译一个 **无 SDL 显示/输入依赖** 的 picoloop 可执行文件，产物仅用于 E1 上的音频引擎 smoke test。

- 不修改 upstream 源码仓库；workflow 在构建目录中覆盖：
  - `SDL_GUI.cpp` → `E1_SDL_GUI_stub.cpp`
  - `InputManager.cpp` → `E1_InputManager_stub.cpp`
  - `SDL/*.h` → 最小兼容 shim
- 使用 `Makefile.e1_headless`。
- 只保留 `RtAudio + ALSA`，不启用 PulseAudio / JACK / RtMidi / SDL 音频。
- 目标设备：搜狗 E1，kernel 4.4.143，glibc 2.26，aarch64，libasound.so.2。
- 构建环境：GitHub Actions 中 `ubuntu:16.04` arm64 容器（glibc 2.23），保证产物可在 glibc 2.26 上运行。
- 本地不做任何编译。

## BLE MIDI 输入（实验）

- `patch_e1_midi.py` 会给 `PatternPlayer.cpp` 加一个非阻塞 FIFO 读取点。
- 设备端 `tools/e1-ble-midi-bridge.sh` 通过 `gdbus monitor` 监听 BlueZ GATT `Value` 通知，把 BLE MIDI 包写入 `/tmp/e1-picoloop-midi.fifo`。
- picoloop 在 `seq()` 主循环 drain FIFO，解析 Note On/Off，并映射到 track 0 的 machine 参数协议：
  - SMC-PAD notes 52–67 → 内部 notes 25–40；
  - velocity 透传；
  - 使用 `TRIG_TIME_DURATION` 自动 release。
- 解析与触发放在主线程，实际 `setI()` 调用在 `lock_audiocallback` 下执行，避免与音频回调竞争。

当前限制：

- 还没有 Web 控制接口；
- MIDI 固定映射到 track 0，不能切换 track；
- 只验证标准 BLE MIDI 包中的显式 Note On/Off，running status / sysex 尚未完整支持；
- 仍需真机验证“敲 SMC-PAD → picoloop 出声”。
