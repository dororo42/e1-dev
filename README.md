# E1-dev

搜狗 E1（RK3308）改造项目：全场景录音采集 + 手机链路 + SMC PAD + picoloop 移植。

本项目只保存项目文档与后续代码；所有调查产物、备份、固件包仍引用本机既有路径（见下），**不复制大文件入库**。

## 当前方向（以 `docs/handoff.md` 末尾为准）

当前形态是“可信局域网内的多引擎音频节点 + 板载 Qt/QML 启动器”，不是纯无界面节点：

- 本地引擎：drumd、picoloop、VMPC，互斥占用 ALSA；
- 控制面：e1web `:18080`、ShuffleDrummer `:18090`、Padwolf `:18091`、Reader `:18095`、WebDAV `:18096`、VMPC Web `:18097`、FTP `:2121`；
- SMC-PAD 主要经 BLE MIDI 接入；
- 启动器 300 s 无操作回原生，QR/ticket 与一次性票据见 `docs/control-contract.md`；
- 原厂系统分区不改写；启动链变更需用户明确批准并保留回滚路径。

`docs/handoff.md` 是阶段总账，`docs/control-contract.md` 是 HTTP/票据/超时契约；本文只保留项目背景与本地资源索引。

`e1-lite/` 是一次已放弃的 QML 精简 UI 原型，保留作实验记录，不代表当前 UI 路线。

## 历史目标（2026-11-28 用户确认）

1. E1 保留**全场景录音**（会议/采访/音乐/备忘…），人声与指向麦都要；
2. 转写/小智/云端 ASR 全部裁剪或不启用；
3. E1 只负责采集，识别交给手机（BirdNET / 懂鸟）；
4. SMC PAD **优先 USB-MIDI** 接入；
5. 移植 picoloop 作为屏上音乐站；
6. 偏好真正精简的固件；成本过高时退化为"功能不启用"。

## 主线方案与回退

- **主线（方案1）**：社区 Ubuntu 22.04 固件裁剪 + 移植 E1 录音/场景模块 + 手机链路 + SMC PAD + picoloop。
- **回退（方案2）**：原厂 1.2.6 裁剪到只剩录音/场景；USB-MIDI 退化为网络 MIDI；精简退化为"不启用"。
- 决策依据与实测数据：`~/reports/搜狗E1_原厂系统vs社区固件_鸟鸣录音_SMC-PAD_picoloop路线评估_2026-11-28.md`

## 本机资源索引（仅在本地，不入库）

| 资源 | 路径 |
|---|---|
| 主评估报告 | `/home/doro/reports/搜狗E1_原厂系统vs社区固件_鸟鸣录音_SMC-PAD_picoloop路线评估_2026-11-28.md` |
| 原厂备份（12 文件校验通过） | `/home/doro/sogou-e1-backup/partitions/` |
| 社区固件解包/刷机包 | `/home/doro/sogou-e1-flash/parts/`、`/home/doro/sogou-e1-verify/` |
| 安全刷写包解包 | `/data/tmp/e1pkg/E1-1.2.6固件安全刷写包/` |
| 改造版 2.2 bundle（已拆出） | `/data/tmp/e1bundle/` |
| 录音库取证 | `/data/tmp/e1libs/libma_recorder.so`、`SogouE1` |
| 配置/DB 取证 | `/data/tmp/e1cfg/` |
| udev 规则（已修） | `/etc/udev/rules.d/51-android.rules` |

## 交接

使用 orbital_handoff 生成本地交接套件；`handoffs/` 不入库、不上传。接手方从 `AGENTS.md` 的 Current Handoff 指针或 `handoffs/` 最新目录读起。
