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

当前限制：

- 还没有 BLE MIDI → picoloop 事件桥接；
- 还没有 Web 控制接口；
- `PatternPlayer` 的交互启动流程仍可能被 stub 的返回值影响，首次只验证“能编译 + 能启动 + 有 ALSA 输出线程”。
