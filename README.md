# dji-n3-pc-stream

将 Windows 电脑画面以 **1080p60 低延迟** 有线投屏到 **DJI Goggles N3** 飞行眼镜的一键启动脚本合集，支持 **防窥虚拟副屏模式**（主屏显示黑底“正在投屏中”遮罩，副屏 1:1 投给眼镜）与 **全屏镜像免降级模式**。

全程仅在眼镜临时目录 `/data/local/tmp/odji/` 运行接收端，**零 `/system`、`/vendor` 分区写入**；退出或拔线后自动恢复大疆原厂界面。

---

## 核心依赖软件介绍

本方案由两个开源软件配合完成：

### 1. OpenN3Display
- **仓库**：https://github.com/nitinbngowda/OpenN3Display
- **协议**：GPL-3.0-or-later
- **作用**：提供核心的 PC 端发送器与眼镜端接收器。
  - **PC 端**（`bin/n3_dxgi_nvenc.exe`）：基于 DXGI Desktop Duplication + NVIDIA NVENC 硬件编码（支持 Zero-Copy），通过 USB-C RNDIS 网络将 1920×1080@60fps H.264 视频流实时推送至眼镜。
  - **眼镜端**（`_internal/device/prebuilt/n3_video0_rx`）：通过 DUSS HAL 直接驱动 `/dev/ion` 与 `/dev/dji_display`（VOP0 Plane 4 / VIDEO0）完成零拷贝硬解上屏，端到端延迟约 **25–30 ms**。
  - **安全特性**：官方 GUI 主程序还包含 5.8 GHz 模拟图传（Analog）功能；本仓库脚本**仅调用其中的纯 PC 投屏组件**，不触碰任何系统或无线电分区。

### 2. Virtual Display Driver
- **仓库**：https://github.com/VirtualDrivers/Virtual-Display-Driver
- **协议**：MIT（驱动二进制包含 SignPath Foundation 有效数字签名）
- **作用**：在 Windows 10 / 11 中创建一个虚拟显示器（支持 `1920×1080@60Hz` 及自定义分辨率/刷新率）。
  - 与 DJI Goggles N3 原生 `1920×1080` 分辨率实现 **1:1 点对点匹配**，避免笔记本 16:10 / 2.5K 屏幕缩放变形。
  - 让电脑实体主屏与投屏画面完全分离，配合本仓库的防窥脚本，可以在主屏上显示黑底遮罩或继续做其他操作，而眼镜中只显示扩展副屏里的视频/模拟器窗口。

---

## 仓库内容与两种投屏模式

| 脚本 | 模式 | 适用场景 |
| --- | --- | --- |
| [`scripts/Start-N3-Privacy-Stream.ps1`](scripts/Start-N3-Privacy-Stream.ps1) | **防窥副屏模式** | 自动切换到扩展显示并识别虚拟副屏（优先 1920×1080@60Hz）；主屏弹出黑底“正在投屏至 DJI Goggles N3”防窥遮罩，按 `ESC` 可临时隐藏黑屏操作桌面，退出时自动恢复原厂界面并切回单屏。 |
| [`scripts/Start-N3-PC-Stream.ps1`](scripts/Start-N3-PC-Stream.ps1) | **全屏镜像免降级模式** | 直接将当前主屏画面镜像到 N3 眼镜；优先走 RNDIS（`192.168.60.2:5572`），不可达时自动回退至 USB ADB 端口转发；按 `Ctrl + C` 停止并自动恢复原厂界面。 |

---

## 环境要求

- **操作系统**：Windows 10 / 11 x64
- **显卡**：NVIDIA GPU（支持 NVENC 硬件编码）
- **连接方式**：支持数据传输的 USB-C 数据线（**投屏期间需全程连接**）
- **眼镜端**：DJI Goggles N3（`e3t_zv300`）已连接并具备 Root ADB 访问权限
  - 官方 OpenN3Display GUI 仅支持固件 `01.00.0900`（需关闭 `设置 > 关于 > OTG 有线连接`）。
  - 若设备在更高版本固件（例如 `01.00.13.00`）上**已处于 Root ADB 开启状态**，可直接用本仓库脚本运行纯 VIDEO0 电脑投屏（跳过 GUI 的版本白名单拦截）。

---

## 快速开始

### 1. 安装依赖软件
1. 下载 **OpenN3Display** Windows x64 便携版（Releases 中的 `OpenN3Display-Portable-Windows-x64.zip`），解压到例如 `D:\OpenN3Display`。
2. 如需使用**防窥副屏模式**，下载并安装 **Virtual Display Driver**（Releases 中的 `VirtualDriverControl` 或 `VirtualDisplayDriver-x64.Driver.Only.zip`），确保设备管理器中 `Virtual Display Driver` 状态正常，默认分辨率包含 `1920×1080@60Hz`。

### 2. 配置 RNDIS 网卡静态 IP（推荐，最低延迟）
将 N3 眼镜通过 USB-C 连接电脑后，以**管理员权限**打开 PowerShell，查看大疆 RNDIS 网卡名称并设置静态 IP `192.168.60.1/24`（眼镜端默认 `192.168.60.2`）：

```powershell
# 查看 DJI RNDIS 网卡名称（例如 "以太网 4"）
Get-NetAdapter | Where-Object { $_.PnPDeviceID -match 'VID_2CA3' } | Select-Object Name, InterfaceDescription, Status

# 将 <网卡名> 替换为上一步查到的名称
netsh interface ip set address name="<网卡名>" static 192.168.60.1 255.255.255.0

# 测试连通性
ping -n 2 192.168.60.2
```

### 3. 运行脚本

**防窥副屏模式（推荐）：**
```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ".\scripts\Start-N3-Privacy-Stream.ps1"
```

**全屏镜像模式：**
```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -NoExit -File ".\scripts\Start-N3-PC-Stream.ps1"
```

如果 OpenN3Display 不在默认的 `D:\OpenN3Display`，可通过 `-OpenN3Dir` 指定路径：
```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\scripts\Start-N3-Privacy-Stream.ps1" -OpenN3Dir "E:\Tools\OpenN3Display"
```

### 4. 防窥副屏使用小技巧
- **把窗口移进眼镜**：按 **`ESC`** 或点击黑屏上的 **「临时隐藏黑屏（操作桌面）」**（顶部会保留迷你悬浮条），将视频播放器/模拟器窗口**拖到屏幕右侧**，或选中窗口按 **`Win + Shift + →`** 直接送入眼镜，再点击 **「恢复黑屏遮罩」**。
- **停止投屏**：点击黑屏窗口或顶部悬浮条的 **「停止投屏」**（镜像模式按 `Ctrl + C`），脚本会自动停止发送与接收端、恢复大疆原厂 UI，并切回单屏模式。

---

## 脚本参数说明

| 参数 | 默认值 | 适用脚本 | 说明 |
| --- | --- | --- | --- |
| `-OpenN3Dir` | `D:\OpenN3Display` | 两个脚本 | OpenN3Display 便携版解压目录 |
| `-Fps` | `60` | 两个脚本 | 目标帧率（副屏空闲静止时会自动降至约 10 fps 心跳，画面变化立即恢复 60 fps） |
| `-BitrateMbps` | `12` | 两个脚本 | H.264 编码码率（Mbps） |
| `-OutputIdx` | `0` | 镜像模式 | 指定要采集的显示器 DXGI 输出编号 |
| `-DurationSec` | `0` | 两个脚本 | 定时运行秒数（`0` 表示持续运行直到手动停止） |
| `-NoHud` | 关闭 | 两个脚本 | 不启用眼镜端右下角叠加 HUD |
| `-UsbAdbOnly` | 关闭 | 两个脚本 | 强制使用 USB ADB 端口转发，不走 RNDIS |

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

- 本仓库脚本按 MIT 协议开源。
- 核心投屏与虚拟显示组件分别来自 [OpenN3Display](https://github.com/nitinbngowda/OpenN3Display)（GPL-3.0-or-later）与 [Virtual Display Driver](https://github.com/VirtualDrivers/Virtual-Display-Driver)（MIT），请遵循各上游项目许可证使用。
- 本项目与 SZ DJI Technology Co., Ltd.（大疆创新）无任何关联，使用第三方投屏工具风险自负，请在地面环境下使用。
