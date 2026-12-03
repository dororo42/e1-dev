# E1 启动器 / 网络链路 HANDOFF（2026-12-03）

## 设备与项目路径

- 设备：搜狗 E1（RK3308，kernel 4.4.143），USB adb 序列号 `9bf85236432e9459`；LAN 地址 `192.168.2.194/24`，网关 `192.168.2.1`，AP `@PHICOMM_2`。
- 调试宿主：`doro@192.168.2.144`（Ubuntu，adb server、python3、curl、zbar-tools）。
- 项目仓库（144）：`/home/doro/E1-dev`，branch `main`，remote `https://github.com/dororo42/e1-dev.git`。
- 设备路径：
  - 启动器：`/userdata/system/launcher/`（`run.sh`、`qml/main.qml`、`run.sh.bak-*`、`qml/main.qml.bak-*`）
  - 开机钩子：`/userdata/system/SogouE1`（由 `/usr/bin/SogouLunch.sh` 读取；存在则执行它，否则执行 `/usr/bin/SogouE1` 原生）
  - Web/API：`/mnt/sdcard/e1-linux/e1web/`（`api.sh`、`ftpctl.sh`、`e1ftpd`、`start.sh`、`token*`）
  - 鼓机：`/mnt/sdcard/e1-linux/drum/`（`e1qr`、`net-diag.sh`、`samples/`、`net-events.log`）

## 现状（2026-12-03 上午）

- 开机默认进启动器（钩子默认），启动器退出后 hook `exec /usr/bin/SogouE1` 回原生。
- **WiFi 由原生 SogouE1 拉起**：wpa_supplicant / dhcpcd 只在其启动后约 10 s 出现（实测 boot+99 s / +103 s，原生 exec 在 boot+89 s）。启动器在屏时原生不运行，因此此前 wlan0 没有链路，FTP/QR 报 `no_lan_ip` 是稳态而非短暂窗口。
- 路由器侧无异常：原生在屏期间 ping 20/20、18080 连续 200；启动器接管后整机从 LAN 消失。
- 09:05 起设备不可达（USB adb 无设备、LAN 无 18080），本轮所有设备侧部署与真机验证因此挂起；已在 144 上启动自动部署看守（见下）。

## 方案一改动点（启动器自起 WiFi）

`launcher/run.sh`（设备 `/userdata/system/launcher/run.sh`）：

- 顶部补 `PATH=/usr/sbin:/sbin:/usr/bin:/bin`（init 环境缺 sbin）。
- 新增 `net_addr4` / `net_ready` / `ensure_net`：
  - 仅在 wlan0 无可用地址时动作；只读 `/data/cfg/wpa_supplicant.conf`，不写任何配置。
  - 无 `wpa_supplicant` 进程时按原生同款命令启动：`wpa_supplicant -B -i wlan0 -c /data/cfg/wpa_supplicant.conf`。
  - 无 `dhcpcd` 进程时启动：`dhcpcd wlan0 -AL -t 0`；上一份 dhcpcd 还在等租约时不重复拉起（`kill -0` 守护子进程）。
  - 最多 12 轮 × 5 s，后台执行，UI 不阻塞；退出启动器时不停止任何 daemon，原生回来直接复用。
- `ensure_net` 在 `qmlscene` 启动之后以 `&` 方式运行。

`e1web/api.sh`：

- 503 `no_lan_ip` 响应增加 `detail`：`no_iface` / `iface_down` / `no_link` / `no_lease`。
- 新增 `net_detail()`；`net_note()` 写 `/mnt/sdcard/e1-linux/drum/net-events.log`，每行带 `reason= wpa= dhcpcd=`。

`launcher/qml/main.qml`：

- 503 时显示具体原因（“系统没有 wlan0 / wlan0 未就绪 / 已开网卡但未关联 AP / 已关联，等待分配地址”），保留 `n/10` 重试计数；每轮间隔 4 s，服务端每轮最多等 8 s。
- 等待期间不触发 idle 息屏；最终提示带原因。

## 验证状态

已做（本机/离线）：

- `sh -n` 通过：`run.sh`、`api.sh`、`ondevice-deploy-d.sh`、`watch-deploy-d.sh`。
- 部署脚本包含：备份 → 安装 → 旧/新 md5 → 语法检查 → `ensure_net`/`net_detail` grep → qmlscene offscreen 6 s 冒烟 → FTP 状态。

待真机验证（设备在线后执行，需按顺序）：

1. 部署后启动器模式：`ip -4 addr show wlan0` 有地址；`ping 192.168.2.1`、`ping 223.5.5.5`。
2. 宿主机 `curl http://192.168.2.194:18080/` 返回 200；手机扫码可打开。
3. `ftpctl.sh start` 后匿名 FTP 能列目录（2121）。
4. 切回原生：原生联网正常、声音正常；`ps` 中 wpa/dhcpcd 不重复（各 1 份）；观察原生是否杀/重启 daemon。

## 日志位置

- `/tmp/e1launcher.log`：启动器总日志（hook 退出码、adb、e1web、qmlscene stderr、`[net]` 行）。
- `/mnt/sdcard/e1-linux/drum/net-events.log`：取地址失败事件（时间/action/ip/ssid/reason/wpa/dhcpcd）。
- `/tmp/e1-ftp/ftpd.log`：FTP 绑定与运行日志。
- `/mnt/sdcard/e1-linux/e1web/launch.err`：引擎启动 stderr。
- 内核：`dmesg | grep -i wlan0`（link ready 时间）。

## 自动部署看守（144）

- 脚本：`/tmp/drum-d/watch-deploy-d.sh`，日志 `/tmp/drum-deploy-d.log`，完成标记 `/tmp/drum-deploy-d.done`。
- 行为：等 adb 设备出现后推送 `run.sh / api.sh / main.qml` 并执行 `ondevice-deploy-d.sh`（备份+md5+语法+冒烟），不重启、不起引擎。
- 停掉：`pkill -f watch-deploy-d.sh`。

## 回滚

```sh
# 设备上（时间戳按实际备份名替换）
cp -f /mnt/sdcard/e1-linux/e1web/api.sh.bak-20261203-084621 /mnt/sdcard/e1-linux/e1web/api.sh
cp -f /userdata/system/launcher/qml/main.qml.bak-20261203-085216 /userdata/system/launcher/qml/main.qml
cp -f /userdata/system/launcher/run.sh.bak-20261203-074107 /userdata/system/launcher/run.sh

# 应急：彻底回到原生直启（网络必通），下次开机生效
mv /userdata/system/SogouE1 /userdata/system/SogouE1.disabled
```

## 下一步待办

1. 设备重新在线后确认看守已部署并回传 md5；必要时手动补跑 `/tmp/drum-d/ondevice-deploy-d.sh`。
2. **重启需用户确认**：为验证“启动器模式下 WiFi 可用”，需重启进入启动器（默认路径）。重启由用户执行或经用户明确同意；本仓库不自动重启。
3. 原生复用验证：切回原生后看 `ps | grep -E '[w]pa|[d]hcpcd'` 是否各一份、原生 WiFi 图标是否正常、声音是否正常。
4. 若原生启动时杀掉并自起 wpa/dhcpcd：记录前后 pid，确认无反复重启；必要时改为“仅当无 IP 时启动”之外再加一次性锁。
5. 可选：FTP 页无网络时也让 idle 计时生效，避免停在 FTP 页无法自动回原生。
