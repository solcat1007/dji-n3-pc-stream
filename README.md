# dji-n3-pc-stream

将 Windows 电脑画面以 **1080p60 低延迟** 有线投屏到 **DJI Goggles N3** 飞行眼镜的一键启动工具集：
- 支持 **NVIDIA / Intel / AMD 全系显卡及通用 CPU 软编**
- 内置 **三级延迟优化档位**（`ultra` / `balanced` / `quality`），可进一步压低显示队列与网络发送延迟
- 提供 **全投影模式适配（`Win + P` 全支持）**：`扩展 + 防窥黑屏`、`扩展普通`、`复制同屏`、`仅第二屏（电脑实体屏彻底熄灭，含崩溃/断线自动恢复看门狗）`、`仅电脑屏直投`，支持启动选择与投屏中热切换
- 新增 **N3 陀螺仪 & DJI RC Motion 3 手柄控制中心**：原生 `WinUSB` + `DUML v1` 直连 `RC Motion 3`（63 Hz 实时读取摇杆/扳机/电量），支持 **头追瞄准 + 扳机抓拖任意窗口**、**空中鼠标**、**影音控制**、**OpenTrack UDP `4242`** 与 **XInput/WinMM 通用手柄**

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

## Windows 全投影模式适配（`Win + P`）

`Start-N3-Privacy-Stream.ps1` 与 `Start-N3-PC-Stream.ps1` 现已全面适配 Windows 全部投影模式，并支持**投屏中实时热切换**（经 `n3_video0_rx` 的 12 秒重连宽限期无缝切换）与 **本地 UDP IPC（`127.0.0.1:5575`）**：

| `-ProjectionMode` | 效果 | 快捷键 | 实机验证（N3 `01.00.13.00`） |
| --- | --- | :---: | --- |
| `extend-privacy` | 扩展虚拟 1080p 副屏 + 主屏暗色防窥遮罩（`ESC` 临时隐藏） | `Ctrl + Alt + 1` | 已验证（RTX 3050 `output=1`，`send_ms=0.14–0.39 ms`） |
| `extend` | 扩展虚拟 1080p 副屏，笔记本主屏正常使用 | `Ctrl + Alt + 2` | 已验证（同 `extend` 管线） |
| `clone` | 复制同屏，电脑与眼镜显示一致画面 | `Ctrl + Alt + 3` | 已验证（`60.9 fps`，`send_ms=0.09–0.16 ms`） |
| `external` | **仅第二屏**（电脑实体屏彻底熄灭，独享虚拟 1080p 屏） | `Ctrl + Alt + 4` | 已验证（RTX 3050 `output=0`，`61.1 fps`，`send_ms=0.09–0.15 ms`） |
| `internal` | 仅电脑屏直投（不切换多屏） | `Ctrl + Alt + 0` | 已验证（`59.2–61.0 fps`） |
| `ask` | 弹窗自选投影模式、延迟档位与是否同步启动手柄控制中心 | — | 快捷方式直达 |

- **防黑屏三重保险（`external` 模式）**：
  1. 切换前强制校验 `Virtual Display Driver` 状态正常，否则拒绝熄灭主屏。
  2. 启动独立隐藏看门狗进程（`Start-N3ExternalWatchdog`），即使主脚本意外崩溃，看门狗也会立刻执行 `DisplaySwitch /internal` 恢复电脑屏幕。
  3. 投屏断线、退出或按下 **`Ctrl + Alt + Backspace`** 紧急停止热键时，立即自动恢复单屏模式。
- **其他热键**：`Ctrl + Alt + B` 开关防窥遮罩。

---

## N3 陀螺仪 & DJI RC Motion 3 手柄控制中心

升级后的 [`scripts/N3-HeadTrack-Hub.ps1`](scripts/N3-HeadTrack-Hub.ps1) + [`scripts/N3ControllerCommon.ps1`](scripts/N3ControllerCommon.ps1)（纯 PowerShell + C# WinForms/GDI+，按 `Per-Monitor DPI V2` 像素对齐）支持：

### 1. 手柄输入引擎（按优先级自动识别）
1. **DJI RC Motion 3 (`rc221`, USB `2CA3:1021` `MI_00`)**：
   - 运行 [`scripts/Install-Motion3-WinUsb.ps1`](scripts/Install-Motion3-WinUsb.ps1)（一次性管理员 UAC）可将微软系统自带签名的 `WinUSB` 驱动绑定到手柄 `BULK Interface`（无需第三方驱动或自签证书，**不修改手柄与眼镜任何固件**）。
   - 通过内置 `libusb-1.0.dll` + 精准实现的 `DUML v1` 编解码器（`sender=0x0A -> 0x06`, `06/F5` 轮询）以 **~63 Hz** 实时读取摇杆/扳机遥测与电池电量（`06/1E`，实机已验证读到 `98%`）。
   - 面板内置 **「摇杆回中校准」**、**「自动识别扳机轴」**（点击后 4 秒内扣动一次扳机即自动锁定轴）与实时 `A0/A1/A2(Δ)` 偏离量显示，方便一键完成匹配。
2. **XInput 手柄**（Xbox / ViGEm 映射手柄；`LB` = 瞬时抓窗，`RB` = 把窗口丢进眼镜）
3. **WinMM 通用 USB 手柄**（DirectInput / 飞行模拟器摇杆）

### 2. 5 种眼镜内控屏与交互模式（实体鼠标优先保护）
- **默认安全启动**：打开控制中心时**默认不接管鼠标**，需手动勾选或按 `Ctrl + Alt + S` 开启；开启后只要**动一下实体鼠标/触控板**，脚本会**自动让位 2.5 秒**，绝不抢鼠标！
- **头追瞄准 + 手柄抓拖（推荐）**：转头移动准星对准任意窗口，**按住扳机超过 `0.18s` 即可免瞄标题栏直接抓取并拖动整窗**，松手放置；短按扳机 = 左键单击。
- **免手柄键盘辅助抓窗**：随时按住 **`Alt + Space`** 移动鼠标即可拖动光标下的任意窗口（无需瞄准标题栏）。
- **手柄空中鼠标**：摇杆平滑移动光标，扳机短按/长按 = 单击/抓窗，副键 = 右键，滚轮键 = 滚动。
- **混合精调**：头追粗瞄 + 摇杆微调停放位置。
- **影音看剧模式**：扳机 = 播放/暂停，副键 = 全屏（`F`），左右 = 快退/快进，上下 = 音量加减。
- **仅空间锚定（不接管鼠标）**：安全关闭鼠标接管，随时把鼠标还给实体设备。

### 3. 快捷热键 & 准星 OSD
- **`Ctrl + Alt + S`**：一键暂停 / 恢复手柄控鼠（安全逃生开关）
- **`Ctrl + Alt + Home`**：一键回中
- **`Ctrl + Alt + P`**：定格到当前视线
- **`Ctrl + Alt + G`**：把当前激活窗口一键丢进眼镜屏幕
- 支持 **透明穿透瞄准准星**（`WS_EX_TRANSPARENT | WS_EX_NOACTIVATE`，绝不拦截点击）与 **自动淡出角标 OSD**。

### 4. 空间小组件（原有能力全部保留）
- **实时人工地平仪 & 航向罗盘**（无眼镜时可拖拽表盘或开启「自动转头演示」）
- **空间画面锚定 & 3 屏环绕工作台**（并支持绑定真实 Windows 窗口）
- **OpenTrack 游戏头追转发（UDP `4242`）**（48 字节 `<6d`，支持 Yaw/Pitch/Roll 反转）

> **关于固件与 `n3_head_rx` 实机说明**：
> - 本仓库不打包第三方二进制。如需启用 N3 实时陀螺仪（TCP `5573`），可运行 [`scripts/Get-N3-HeadRx.ps1`](scripts/Get-N3-HeadRx.ps1) 从 OpenN3Display 上游下载并自动 SHA-256 校验 `n3_head_rx` 至 `$OpenN3Dir\bin\n3_head_rx`；此后启动 `N3-HeadTrack-Hub.ps1` 会自动推送、配置 SELinux 标签并安全启停。
> - **已实机验证**：在 DJI Goggles N3 **`01.00.13.00`** 上实测 `n3_head_rx` 返回 `start: exit 0, answer 00`，稳定输出 **~94–100 Hz** 真实四元数姿态（4.5 秒收包 425 帧 / 内部 450 条消息、`0 ignored`、`0 dropped`），退出后 `head_stop` 干净停流（`NO_HEAD_ON`）。
> - **`ultra` 低延迟实机验证**：在 N3 **`01.00.13.00`** 上实测 `dxgi-nvenc` + `nframes=6` + `max-queued=2` + `noHud` + `idrRefresh=0s`，`send_ms` 降至 **`0.09–0.18 ms`**，`err=0 / drop=0 / skip=0`。

---

## 仓库文件结构

| 文件 | 说明 |
| --- | --- |
| [`scripts/N3StreamCommon.ps1`](scripts/N3StreamCommon.ps1) | 公共引擎：DXGI 枚举、投影模式管理（`/internal` `/clone` `/extend` `/external` + 断电看门狗）、全显卡探测、低延迟档位、单次合包 C# FFmpeg 推流器、ADB 管理 |
| [`scripts/N3ControllerCommon.ps1`](scripts/N3ControllerCommon.ps1) | 手柄与桌面交互引擎：DUML v1 编解码器、RC Motion 3（`libusb-1.0.dll`）、XInput/WinMM 统一抽象、DPI V2 鼠标/媒体按键/任意窗口免标题栏抓拖 |
| [`scripts/Install-Motion3-WinUsb.ps1`](scripts/Install-Motion3-WinUsb.ps1) | 一键为 RC Motion 3 (`2CA3:1021 MI_00`) 绑定微软内置签名 `WinUSB` 驱动（PC 端单次 UAC，不改固件） |
| [`scripts/Start-N3-Privacy-Stream.ps1`](scripts/Start-N3-Privacy-Stream.ps1) | **全投影模式投屏与防窥控制中心**（支持 `ask` 模式选择、`extend-privacy`/`extend`/`clone`/`external`/`internal` 热切换与 IPC UDP `5575`） |
| [`scripts/Start-N3-PC-Stream.ps1`](scripts/Start-N3-PC-Stream.ps1) | **命令行直投模式**（支持 `-ProjectionMode` 与 `-LatencyMode ultra`） |
| [`scripts/Test-N3-Encoders.ps1`](scripts/Test-N3-Encoders.ps1) | 一键检测本机显卡、DXGI 输出、5 种编码器与 N3 连通性 |
| [`scripts/N3-HeadTrack-Hub.ps1`](scripts/N3-HeadTrack-Hub.ps1) | **N3 陀螺仪 & RC Motion 3 手柄控制中心**（支持 `-Simulate` 与 `-SelfTest`） |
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
# 弹窗自选投影模式并同步启动陀螺仪 & 手柄控制中心
powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ".\scripts\Start-N3-Privacy-Stream.ps1" -ProjectionMode ask -LaunchHub

# 防窥副屏 + 最低延迟档位（推荐）
powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ".\scripts\Start-N3-Privacy-Stream.ps1" -ProjectionMode extend-privacy -LatencyMode ultra

# 仅第二屏（电脑实体屏彻底熄灭，含崩溃/断线自动恢复）
powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ".\scripts\Start-N3-Privacy-Stream.ps1" -ProjectionMode external -LatencyMode ultra

# 复制同屏
powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ".\scripts\Start-N3-Privacy-Stream.ps1" -ProjectionMode clone -LatencyMode ultra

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
