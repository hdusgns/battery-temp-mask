# 温度伪装

iQOO 15 Ultra（V2546A）KernelSU 模块：温度伪装、风扇控制与 WebUI。

## 功能

- **温度伪装**：CPU、GPU、电池、机壳、深度等分类可分别伪装为目标温度（默认 28°C），并能在 WebUI 中实时切换。
- **真实温度**：显示 CPU、GPU、充电、电池、机壳、主板的真实温度。
- **风扇控制**：根据真实温度用 `/dev/fanpwm` 驱动风扇；滑块分为静音、智能、极速三档。
  - 智能档：同时参考 CPU、GPU 的主曲线、主板余热和电池兜底温度，据此控制风扇。
  - 滑块拉到 0%：停转并显示「已关闭」；在系统或游戏空间打开风扇开关时，滑块自动跳到智能档。
- **模块控制风扇**：开启后模块接管风扇并暂停系统 `thermal-engine-v2`，关闭后把风扇交还系统。

## 原理

- **温度伪装**：把假的温度文件 bind mount 到 sysfs 热区节点，并写入 `emul_temp`，让系统和 App 读到目标温度；守护进程在挂载前保留原始节点的 fd，用来读取真实温度。
- **风扇控制**：`fanctl.sh` 直接向 `/dev/fanpwm` 写占空比，按真实温度曲线控制风扇。接管风扇时，向原厂 `thermal-engine-v2` 发送 `SIGSTOP`，防止它按伪装后的 28°C 把风扇拉停；关闭风扇控制或退出时再恢复该进程。
- **系统联动**：读写 `vivo_cooling_fan_*` 相关的 secure 设置，让滑块与系统、游戏空间中的风扇开关和档位保持一致。

## 安装

KernelSU / Magisk 刷入 zip → 重启 → 打开模块 WebUI。

## 下载

[Releases](https://github.com/hdusgns/battery-temp-mask/releases)

## 说明

- 适配机型：iQOO 15 Ultra（V2546A）。
- 数据目录：`/data/adb/battemp_spoof/`
- 命令行：`battempd.sh start|stop|state|fanstate`、`battempd.sh fan on|off`
- 仅供学习与个人设备使用。
