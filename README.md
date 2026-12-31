# dji-n3-pc-stream

将 Windows 电脑画面以 **1080p60 低延迟** 有线投屏到 **DJI Goggles N3** 飞行眼镜的一键启动脚本合集，已适配 **NVIDIA / Intel / AMD 全系显卡及通用 CPU 软编**，并提供 **防窥虚拟副屏模式**（主屏显示黑底“正在投屏中”遮罩，副屏 1:1 投给眼镜）与 **全屏镜像模式**。

全程仅在眼镜临时目录 `/data/local/tmp/odji/` 运行接收端，**零 `/system`、`/vendor` 分区写入**；退出或拔线后自动恢复大疆原厂界面。

---

## 核心依赖软件介绍

本方案由两个开源软件配合完成：

### 1. OpenN3Display
- **仓库**：https://github.com/nitinbngowda/OpenN3Display
- **协议**：GPL-3.0-or-later
- **作用**：提供核心的 PC 端发送器与眼镜端接收器。
  - **PC 端**：自带原生 C++ Zero-Copy 发送器（`bin/n3_dxgi_nvenc.exe`）与 `bin/ffmpeg.exe`（内置 `h264_nvenc`、`h264_qsv`、`h264_amf`、`libx264` 与 `ddagrab` 桌面捕获），通过 USB-C RNDIS 网络实时推送 H.264 视频流至眼镜。
  - **眼镜端**（`_internal/device/prebuilt/n3_video0_rx`）：通过 DUSS HAL 直接驱动 `/dev/ion` 与 `/dev/dji_display`（VOP0 Plane 4 / VIDEO0）完成零拷贝硬解上屏，端到端延迟约 **25–30 ms**。
  - **安全特性**：官方 GUI 主程序还包含 5.8 GHz 模拟图传（Analog）功能；本仓库脚本**仅调用其中的纯 PC 投屏组件**，不触碰任何系统或无线电分区。

### 2. Virtual Display Driver
- **仓库**：https://github.com/VirtualDrivers/Virtual-Display-Driver
- **协议**：MIT（驱动二进制包含 SignPath Foundation 有效数字签名）
- **作用**：在 Windows 10 / 11 中创建一个虚拟显示器（支持 `1920×1080@60Hz` 及自定义分辨率/刷新率）。
  - 与 DJI Goggles N3 原生 `1920×1080` 分辨率实现 **1:1 点对点匹配**，避免笔记本 16:10 / 2.5K 屏幕缩放变形。
  - 让电脑实体主屏与投屏画面完全分离，配合本仓库的防窥脚本，可以在主屏上显示黑底遮罩或继续做其他操作，而眼镜中只显示扩展副屏里的视频/模拟器窗口。

---

## 全显卡 / 编码器适配矩阵

默认 `-Encoder auto` 会按**延迟从低到高**自动探测并选择本机第一个可用的编码器：

| 优先级 | `-Encoder` 参数 | 适用硬件 | 采集与编码管线 | 预期延迟 | 验证状态 |
| :---: | --- | --- | --- | --- | --- |
| 1 | `dxgi-nvenc` | **NVIDIA** GTX 900/10/16 及 RTX 20/30/40/50 | 原生 `n3_dxgi_nvenc.exe`（DXGI → D3D11 NVENC Zero-Copy） | **~25–30 ms** | 已实机验证（N3 1080p60 零错误） |
| 2 | `d3d11-nvenc` | **NVIDIA** 显卡（FFmpeg 备选路径） | `ddagrab` → `hwupload_cuda/scale_cuda` → `h264_nvenc` | ~35–45 ms | 已通过本地回环端到端验证（AUD/IDR 正常） |
| 3 | `qsv-zc` | **Intel** UHD / Iris Xe / Arc 核显与独显 | Intel 目标屏：`ddagrab` → `hwmap=qsv/vpp_qsv` → `h264_qsv`（零拷贝）；双显跨卡自动切换至 `scale` → `h264_qsv` | ~35–50 ms | 已通过本地回环端到端验证（AUD/IDR 正常） |
| 4 | `amf-d3d11` | **AMD** Radeon RX 独显 / Ryzen 核显 | `ddagrab` → `scale` → `h264_amf`（`ultralowlatency` CBR） | ~35–55 ms | 已实现自动探测与参数构建（待 AMD 实机反馈） |
| 5 | `cpu-x264` | **任意电脑**（无硬编 / 虚拟机通用兜底） | `ddagrab` → `scale` → `libx264`（`ultrafast` / `zerolatency` / Level 4.2） | ~50–80 ms（视 CPU 而定） | 已通过本地回环端到端验证（AUD/IDR 正常） |

> 💡 双显卡笔记本（如 Intel + NVIDIA Optimus）：若在 `防窥副屏` 模式下把虚拟副屏挂在 Intel 核显上，`qsv-zc` 会自动启用零拷贝；若虚拟副屏挂在 NVIDIA 独显上，`dxgi-nvenc` 会直接走同卡零拷贝，若手动指定 `-Encoder qsv-zc` 也会自动切换到跨卡兼容路径，避免 D3D11 设备不匹配报错。

---

## 仓库文件结构

| 文件 | 说明 |
| --- | --- |
| [`scripts/N3StreamCommon.ps1`](scripts/N3StreamCommon.ps1) | 公共引擎：DXGI 屏幕枚举、全显卡自动探测、FFmpeg AUD Annex-B 分帧 TCP 推流器（C#）、ADB 生命周期管理 |
| [`scripts/Test-N3-Encoders.ps1`](scripts/Test-N3-Encoders.ps1) | **一键硬件检测工具**：列出本机显卡、DXGI 输出、全部 5 种编码器可用状态及 N3 ADB/RNDIS 连通性 |
| [`scripts/Start-N3-Privacy-Stream.ps1`](scripts/Start-N3-Privacy-Stream.ps1) | **防窥副屏模式**：自动开启扩展虚拟屏、主屏显示黑底“正在投屏至 DJI Goggles N3”遮罩、支持 `ESC` 临时隐藏黑屏操作桌面 |
| [`scripts/Start-N3-PC-Stream.ps1`](scripts/Start-N3-PC-Stream.ps1) | **全屏镜像模式**：直接将指定显示器镜像到眼镜，优先 RNDIS，不可达时自动回退至 USB ADB 端口转发 |
| [`LICENSE`](LICENSE) | MIT 开源协议（仅针对本仓库脚本） |

---

## 环境要求

- **操作系统**：Windows 10 / 11 x64
- **显卡**：NVIDIA / Intel / AMD 任意显卡均可（无硬编时自动回退至 `cpu-x264`）
- **连接方式**：支持数据传输的 USB-C 数据线（**投屏期间需全程连接**）
- **眼镜端**：DJI Goggles N3（`e3t_zv300`）已连接并具备 Root ADB 访问权限
  - 官方 OpenN3Display GUI 仅支持固件 `01.00.0900`（需关闭 `设置 > 关于 > OTG 有线连接`）。
  - 若设备在更高版本固件（例如 `01.00.13.00`）上**已处于 Root ADB 开启状态**，可直接用本仓库脚本运行纯 VIDEO0 电脑投屏。

---

## 快速开始

### 1. 安装依赖软件
1. 下载 **OpenN3Display** Windows x64 便携版（`OpenN3Display-Portable-Windows-x64.zip`），解压到例如 `D:\OpenN3Display`。
2. 如需使用**防窥副屏模式**，下载并安装 **Virtual Display Driver**（`VirtualDriverControl` 或 `VirtualDisplayDriver-x64.Driver.Only.zip`），确保设备管理器中 `Virtual Display Driver` 状态正常。

### 2. 一键检测本机显卡与推荐编码器
```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\scripts\Test-N3-Encoders.ps1"
```

### 3. 配置 RNDIS 网卡静态 IP（推荐，最低延迟）
将 N3 眼镜通过 USB-C 连接电脑后，以**管理员权限**打开 PowerShell：
```powershell
# 查看 DJI RNDIS 网卡名称（例如 "以太网 4"）
Get-NetAdapter | Where-Object { $_.PnPDeviceID -match 'VID_2CA3' } | Select-Object Name, InterfaceDescription, Status

# 将 <网卡名> 替换为上一步查到的名称
netsh interface ip set address name="<网卡名>" static 192.168.60.1 255.255.255.0

# 测试连通性
ping -n 2 192.168.60.2
```

### 4. 开始投屏

**防窥副屏模式（推荐，自动选最佳编码器）：**
```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ".\scripts\Start-N3-Privacy-Stream.ps1"
```

**全屏镜像模式：**
```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -NoExit -File ".\scripts\Start-N3-PC-Stream.ps1"
```

**手动指定编码器或路径示例：**
```powershell
# 强制使用 Intel 核显 QSV 编码
powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\scripts\Start-N3-PC-Stream.ps1" -Encoder qsv-zc

# 强制使用 AMD AMF 编码
powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\scripts\Start-N3-PC-Stream.ps1" -Encoder amf-d3d11

# 强制使用通用 CPU 软编（兜底方案）
powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\scripts\Start-N3-PC-Stream.ps1" -Encoder cpu-x264

# 指定自定义 OpenN3Display 目录与码率
powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\scripts\Start-N3-Privacy-Stream.ps1" -OpenN3Dir "E:\Tools\OpenN3Display" -BitrateMbps 20
```

### 5. 防窥副屏使用小技巧
- **把窗口移进眼镜**：按 **`ESC`** 或点击黑屏上的 **「临时隐藏黑屏（操作桌面）」**（顶部保留迷你悬浮条），将视频播放器或模拟器窗口**拖到屏幕右侧**，或选中窗口按 **`Win + Shift + →`** 直接送入眼镜，再点击 **「恢复黑屏遮罩」**。
- **停止投屏**：点击黑屏窗口或顶部悬浮条的 **「停止投屏」**（镜像模式按 `Ctrl + C`），脚本会自动停止发送与接收端、恢复大疆原厂 UI，并切回单屏模式。

---

## 脚本参数说明

| 参数 | 默认值 | 适用脚本 | 说明 |
| --- | --- | --- | --- |
| `-Encoder` | `auto` | 两个投屏脚本 | `auto` / `dxgi-nvenc` / `d3d11-nvenc` / `qsv-zc` / `amf-d3d11` / `cpu-x264` |
| `-OpenN3Dir` | `D:\OpenN3Display` | 全部脚本 | OpenN3Display 便携版解压目录 |
| `-Width` / `-Height` | `1920` / `1080` | 两个投屏脚本 | 输出分辨率（默认匹配 N3 原生 1080p） |
| `-Fps` | `60` | 两个投屏脚本 | 目标帧率（画面完全静止时会自动降频省资源，有变化立即拉满） |
| `-BitrateMbps` | `12` | 两个投屏脚本 | H.264 编码码率（Mbps） |
| `-OutputIdx` | `0` | 镜像模式 | 指定要采集的显示器 DXGI 输出编号 |
| `-DurationSec` | `0` | 两个投屏脚本 | 定时运行秒数（`0` 表示持续运行直到手动停止） |
| `-NoHud` | 关闭 | 两个投屏脚本 | 不启用眼镜端右下角叠加 HUD |
| `-UsbAdbOnly` | 关闭 | 两个投屏脚本 | 强制使用 USB ADB 端口转发，不走 RNDIS |

---

## 常见问题与安全提醒

1. **投屏时必须一直插着数据线吗？**
   是的。画面通过 USB-C 上的有线 RNDIS 网络实时传输，拔掉数据线后约 3 秒眼镜会自动回到原厂界面。
2. **高版本固件（如 `01.00.13.00`）需要注意什么？**
   - 本仓库脚本仅向 `/data/local/tmp/odji/` 推送运行 `n3_video0_rx`，不修改系统分区。
   - **切勿**在非 `01.00.0900` 固件上使用 OpenN3Display 安装 **Analog（5.8 GHz 模拟图传）**，因为模拟图传依赖特定固件的内存偏移地址。
   - 如遇到 `Permission denied`，脚本已内置 OpenN3Display 所需的 SELinux 标签修复（`chcon -h u:object_r:system_data_file:s0`）。
3. **本机快捷方式说明**
   桌面上的 `*.lnk` 快捷方式包含本机绝对路径，已加入 `.gitignore`，不会上传至 GitHub。

---

## 致谢与许可

- 本仓库脚本按 MIT 协议开源（见 [LICENSE](LICENSE)）。
- 核心投屏与虚拟显示组件分别来自 [OpenN3Display](https://github.com/nitinbngowda/OpenN3Display)（GPL-3.0-or-later）与 [Virtual Display Driver](https://github.com/VirtualDrivers/Virtual-Display-Driver)（MIT），请遵循各上游项目许可证使用。
- 本项目与 SZ DJI Technology Co., Ltd.（大疆创新）无任何关联，使用第三方投屏工具风险自负，请在地面环境下使用。
