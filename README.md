# dji-n3-pc-stream

将 Windows 电脑画面以 **1080p60 低延迟** 有线投屏到 **DJI Goggles N3** 飞行眼镜的一键启动工具集：
- 支持 **NVIDIA / Intel / AMD 全系显卡及通用 CPU 软编**
- 内置 **三级延迟优化档位**（`ultra` / `balanced` / `quality`），可进一步压低显示队列与网络发送延迟
- 提供 **防窥虚拟副屏模式**（主屏黑底防窥遮罩，副屏 1:1 点对点投给眼镜）
- 新增 **N3 陀螺仪 & 空间锚定小组件中心**（人工地平仪、空间屏幕定位 / 3 屏环绕、OpenTrack UDP `4242` 头追桥接、飞行手柄/游戏手柄联动）

全程仅在眼镜临时目录 `/data/local/tmp/odji/` 运行接收端，**零 `/system`、`/vendor` 分区写入**；退出或拔线后自动恢复大疆原厂界面。

---

## 核心依赖软件介绍

本方案由两个开源软件配合完成：

### 1. OpenN3Display
- **仓库**：https://github.com/nitinbngowda/OpenN3Display
- **协议**：GPL-3.0-or-later
- **作用**：提供核心的 PC 端发送器、眼镜端接收器与头部姿态协议（`n3_head_rx`）。
  - **PC 端**：自带原生 C++ Zero-Copy 发送器（`bin/n3_dxgi_nvenc.exe`）与 `bin/ffmpeg.exe`（内置 `h264_nvenc`、`h264_qsv`、`h264_amf`、`libx264` 与 `ddagrab` 桌面捕获），通过 USB-C RNDIS 网络实时推送 H.264 视频流至眼镜。
  - **眼镜端**（`_internal/device/prebuilt/n3_video0_rx`）：通过 DUSS HAL 直接驱动 `/dev/ion` 与 `/dev/dji_display`（VOP0 Plane 4 / VIDEO0）完成零拷贝硬解上屏，端到端延迟约 **25–30 ms**。
  - **头部姿态**（上游 PR #82 `n3_head_rx`）：通过 `/duss/mb/0x1e03` 读取眼镜内置 9-DOF IMU 姿态，经 TCP `5573` 输出 100 Hz `N3HT` v1 四元数流。

### 2. Virtual Display Driver
- **仓库**：https://github.com/VirtualDrivers/Virtual-Display-Driver
- **协议**：MIT（驱动二进制包含 SignPath Foundation 有效数字签名）
- **作用**：在 Windows 10 / 11 中创建一个虚拟显示器（支持 `1920×1080@60Hz` 及自定义分辨率/刷新率）。
  - 与 DJI Goggles N3 原生 `1920×1080` 分辨率实现 **1:1 点对点匹配**，避免笔记本 16:10 / 2.5K 屏幕缩放变形。
  - 让电脑实体主屏与投屏画面完全分离，配合防窥脚本可在主屏显示黑底遮罩，眼镜中只显示扩展副屏内容。

---

## 传输速率与延迟优化（`-LatencyMode`）

本版本针对端到端延迟和帧派发效率做了以下实测优化：

1. **压缩眼镜端显示队列（`--max-queued 2`）**：由原来的 `3` 帧降至 `n3_video0_rx` 支持的最小值 `2` 帧，直接减少最多 **1 帧（~16.7 ms @ 60 fps）** 队列等待延迟。
2. **收紧解码缓冲池（`--nframes 6`）**：在满足 VC8000D 4 参考帧的前提下收紧池大小。
3. **收紧 VBV 码率突发缓冲（`bufsize`）**：FFmpeg 管线由原先 `bitrate / 2`（约 500 ms）收紧至 `bitrate / 8`（`ultra`，~125 ms）或 `bitrate / 6`（`balanced`，~167 ms），避免突发大帧阻塞 USB RNDIS。
4. **单次合包 TCP 直发 + 限流内核缓冲**：C# `N3FfmpegStreamer` 将长度头 `[4B]` 与 AU 数据合并为单次 `ns.Write()` 系统调用，并将读取块从 `64 KB` 降至 `16 KB`、`SendBufferSize` 上限设为 `64 KB`、`NoDelay = true`（回环实测 `lastSendMs = 0.21 ms`）。
5. **关闭无意义的周期性 IDR 尖峰**：在 `backchannel=1` 接收端下传 `--idr-refresh-sec 0`，避免每 30 秒产生一次超大关键帧抖动。
6. **`cpu-x264` 零前瞻优化**：追加 `rc-lookahead=0:sync-lookahead=0:sliced-threads=1` 并修正为 H.264 `Level 4.2`（匹配 1080p60）。
7. **防窥黑屏实时遥测**：FFmpeg 路径在黑屏界面每秒刷新实时 `fps` / `Mbps` / `发送耗时 ms` / 队列上限。

| `-LatencyMode` 档位 | `max-queued` | `nframes` | VBV `bufsize` | 周期 IDR | 叠加 HUD | 适用场景 |
| --- | :---: | :---: | :---: | :---: | :---: | --- |
| **`ultra`**（防窥模式默认） | `2` | `6` | `bitrate / 8` | 关闭（靠回传通道） | 关闭（免抢 `plane 6`） | **FPV 模拟器 / 游戏最低延迟** |
| **`balanced`**（镜像模式默认） | `2` | `6` | `bitrate / 6` | 关闭 | 保留 | 日常桌面与综合使用 |
| **`quality`** | `3` | `8` | `bitrate / 4` | `30s` | 保留 | 观影 / 20 Mbps 高清画质 |

---

## 全显卡 / 编码器适配矩阵

默认 `-Encoder auto` 会按**延迟从低到高**自动探测并选择本机第一个可用编码器：

| 优先级 | `-Encoder` | 适用硬件 | 采集与编码管线 | 验证状态 |
| :---: | --- | --- | --- | --- |
| 1 | `dxgi-nvenc` | **NVIDIA** GTX 900/10/16 & RTX 20/30/40/50 | 原生 `n3_dxgi_nvenc.exe`（DXGI → D3D11 NVENC Zero-Copy） | 已 N3 实机验证（1080p60 零错误） |
| 2 | `d3d11-nvenc` | **NVIDIA**（FFmpeg 备选路径） | `ddagrab` → `hwupload_cuda/scale_cuda` → `h264_nvenc` | 本地回环验证通过（`lastSendMs=0.21ms`） |
| 3 | `qsv-zc` | **Intel** UHD / Iris Xe / Arc | Intel 屏零拷贝 `hwmap=qsv/vpp_qsv`；跨卡自动回退 `scale` → `h264_qsv` | 本地回环验证通过（AUD/IDR 正常） |
| 4 | `amf-d3d11` | **AMD** Radeon RX / Ryzen 核显 | `ddagrab` → `scale` → `h264_amf`（`ultralowlatency` CBR） | 已实现自动探测与参数构建（待 AMD 实机反馈） |
| 5 | `cpu-x264` | **任意电脑**（通用兜底） | `ddagrab` → `scale` → `libx264`（`ultrafast`/`zerolatency`/Level 4.2） | 本地回环验证通过（AUD/IDR 正常） |

---

## N3 陀螺仪 & 空间锚定小组件中心

新增 [`scripts/N3-HeadTrack-Hub.ps1`](scripts/N3-HeadTrack-Hub.ps1)（纯 PowerShell + C# WinForms/GDI+，零额外依赖），包含 4 个实用小组件：

1. **实时人工地平仪 & 航向罗盘**
   - 抗锯齿 GDI+ 自绘地平仪（实时反映 Yaw / Pitch / Roll）、航向条、接收频率（Hz）。
   - 无眼镜时自动支持**模拟预览模式**：直接在表盘上**按住鼠标拖拽**或点击 **「自动转头演示」** 即可体验。
2. **空间画面锚定 & 3 屏环绕工作台**
   - 支持 **空间锚定**（画面定在空中某方向，转头不跑）、**3 屏环绕**（左 `-35°` 姿态仪表 · 中 `0°` 主屏 · 右 `+35°` 手柄与时间）、**自由随动** 三种模式。
   - **定格到当前视线（`Ctrl + Alt + P`）**、**一键回中（`Ctrl + Alt + Home`）**。
   - 支持**绑定任意真实 Windows 窗口**（播放器/浏览器/工具窗口），通过透视投影平滑移动其屏幕坐标，真正把窗口“钉”在空间里！
3. **OpenTrack 游戏头追转发（UDP `4242`）**
   - 输出标准 48 字节 `<6d`（`x, y, z, yaw, pitch, roll`）UDP 包至 `127.0.0.1:4242`，一键对接 MSFS、DCS、欧卡 2、Assetto Corsa 等支持 TrackIR / OpenTrack 的游戏。
   - 内置反转 **Yaw / Pitch / Roll** 开关与实时发包计数。
4. **飞行手柄 / 游戏手柄联动（WinMM / ViGEm）**
   - 即插即用支持 Xbox / 标准 USB 手柄：
     - **按键 1（A / 扳机）**：一键回中
     - **按键 2（B / 刹车）**：将画面定格到当前视线方向
     - **按键 3（X）**：循环切换空间模式（锚定 → 3 屏环绕 → 随动）
     - **按键 4（Y）**：开启 / 关闭空间画布窗口
     - **摇杆 X / Y**：微调画面在空间中的偏航/俯仰停放位置
   - **搭配大疆飞行手柄（RC-N3 / RC Motion 3）说明**：大疆遥控器/穿越摇杆默认不向 Windows 暴露标准 HID 游戏手柄接口，需先通过 [ViGEmBus](https://github.com/nefarius/ViGEmBus) + [DJI-RC-Emulator](https://github.com/deviverr/DJI-RC-Emulator) 映射为虚拟 Xbox 手柄后，本小组件即可自动识别并联动！

> **关于固件与 `n3_head_rx` 实机说明**：
> - 本仓库不打包第三方二进制。如需启用 N3 实时陀螺仪（TCP `5573`），可运行 [`scripts/Get-N3-HeadRx.ps1`](scripts/Get-N3-HeadRx.ps1) 从 OpenN3Display 上游下载并自动 SHA-256 校验 `n3_head_rx` 至 `$OpenN3Dir\bin\n3_head_rx`；此后启动 `N3-HeadTrack-Hub.ps1` 会自动推送、配置 SELinux 标签并安全启停。
> - **已实机验证**：在 DJI Goggles N3 **`01.00.13.00`** 上实测 `n3_head_rx` 返回 `start: exit 0, answer 00`，稳定输出 **~94–100 Hz** 真实四元数姿态（4.5 秒收包 425 帧 / 内部 450 条消息、`0 ignored`、`0 dropped`），退出后 `head_stop` 干净停流（`NO_HEAD_ON`）。
> - **`ultra` 低延迟实机验证**：在 N3 **`01.00.13.00`** 上实测 `dxgi-nvenc` + `nframes=6` + `max-queued=2` + `noHud` + `idrRefresh=0s`，`send_ms` 降至 **`0.09–0.18 ms`**，`err=0 / drop=0 / skip=0`。

---

## 仓库文件结构

| 文件 | 说明 |
| --- | --- |
| [`scripts/N3StreamCommon.ps1`](scripts/N3StreamCommon.ps1) | 公共引擎：DXGI 枚举、全显卡探测、低延迟档位配置、单次合包 C# FFmpeg TCP 推流器、ADB 管理 |
| [`scripts/Start-N3-Privacy-Stream.ps1`](scripts/Start-N3-Privacy-Stream.ps1) | **防窥副屏模式**（默认 `ultra` 低延迟，主屏黑底遮罩 + 实时码率/帧率显示） |
| [`scripts/Start-N3-PC-Stream.ps1`](scripts/Start-N3-PC-Stream.ps1) | **全屏镜像模式**（默认 `balanced` 档位，支持 `-LatencyMode ultra`） |
| [`scripts/Test-N3-Encoders.ps1`](scripts/Test-N3-Encoders.ps1) | 一键检测本机显卡、DXGI 输出、5 种编码器与 N3 连通性 |
| [`scripts/N3-HeadTrack-Hub.ps1`](scripts/N3-HeadTrack-Hub.ps1) | **N3 陀螺仪 & 空间锚定小组件中心**（支持 `-Simulate` 与 `-SelfTest`） |
| [`scripts/Get-N3-HeadRx.ps1`](scripts/Get-N3-HeadRx.ps1) | 从 OpenN3Display 上游下载并校验 `n3_head_rx`（SHA-256 固定校验） |
| [`LICENSE`](LICENSE) | MIT 开源协议（仅针对本仓库脚本） |

---

## 快速开始

### 1. 一键检测本机硬件与编码器
```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\scripts\Test-N3-Encoders.ps1"
```

### 2. 低延迟投屏
```powershell
# 防窥副屏 + 最低延迟档位（推荐）
powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ".\scripts\Start-N3-Privacy-Stream.ps1" -LatencyMode ultra

# 全屏镜像 + 最低延迟 + 指定 Intel 核显 QSV
powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\scripts\Start-N3-PC-Stream.ps1" -LatencyMode ultra -Encoder qsv-zc
```

### 3. 启动陀螺仪 & 空间小组件中心
```powershell
# 直接打开（有 N3 自动尝试连接 TCP 5573，也可点「模拟预览」体验）
powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ".\scripts\N3-HeadTrack-Hub.ps1"

# 无眼镜演示模式
powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\scripts\N3-HeadTrack-Hub.ps1" -Simulate

# 运行协议与数学自测
powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\scripts\N3-HeadTrack-Hub.ps1" -SelfTest

# 下载并校验上游 n3_head_rx（仅 01.00.0900 实时头追使用）
powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\scripts\Get-N3-HeadRx.ps1"
```

### 4. 配置 RNDIS 网卡静态 IP（推荐，最低延迟）
```powershell
Get-NetAdapter | Where-Object { $_.PnPDeviceID -match 'VID_2CA3' } | Select-Object Name, InterfaceDescription, Status
netsh interface ip set address name="<网卡名>" static 192.168.60.1 255.255.255.0
ping -n 2 192.168.60.2
```

---

## 安全提醒与致谢

- 投屏必须全程连接 **USB-C 数据线**；仅在 `/data/local/tmp/odji/` 运行接收端，不写入 `/system` 或 `/vendor`。
- 在非 `01.00.0900` 固件上**切勿**使用 OpenN3Display 安装 **Analog（模拟图传）**。
- 本仓库脚本按 MIT 协议开源（见 [LICENSE](LICENSE)）；上游核心组件来自 [OpenN3Display](https://github.com/nitinbngowda/OpenN3Display)（GPL-3.0-or-later）与 [Virtual Display Driver](https://github.com/VirtualDrivers/Virtual-Display-Driver)（MIT）。本项目与大疆创新（DJI）无任何关联。
