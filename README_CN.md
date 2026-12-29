<div align="center">

# NovaDisplay

**免费开源、纯原生构建的 macOS 外接显示器与外设控制中心**

*Apple Silicon DDC/CI · 非 4K 强制 2x HiDPI · 突破 240Hz 强制 HDR · 免紫标虚拟声卡 · 240Hz 平滑滚轮 · HDMI 锁屏防循环唤醒 · 零拷贝画中画*

[![License: GPL v3](https://img.shields.io/badge/License-GPLv3-blue.svg)](LICENSE)
[![macOS 14+](https://img.shields.io/badge/macOS-14.0%2B%20(Apple%20Silicon)-000000?logo=apple&logoColor=white)](https://github.com/puson/NovaDisplay/releases)
[![Swift](https://img.shields.io/badge/Swift-Native%20AppKit%20%2F%20SwiftUI-F05138?logo=swift&logoColor=white)](Package.swift)
[![GitHub Release](https://img.shields.io/github/v/release/puson/NovaDisplay?include_prereleases&label=Release)](https://github.com/puson/NovaDisplay/releases)
[![GitHub Stars](https://img.shields.io/github/stars/puson/NovaDisplay?style=social)](https://github.com/puson/NovaDisplay/stargazers)
[![LINUX DO](https://img.shields.io/badge/社区交流-LINUX%20DO-1E88E5?logo=discourse&logoColor=white)](https://linux.do/)

[English](README.md) | **简体中文**

<br />

<img src="docs/preview.jpg" alt="NovaDisplay 控制中心界面预览" width="380" />

</div>

---

## 为什么做 NovaDisplay？

在 Apple Silicon Mac 上连接外接显示器，通常得装好几个工具才能解决所有痛点：调亮度/切信号源（MonitorControl / BetterDisplay）、2K 强制 HiDPI 与高刷 HDR（BetterDisplay Pro 收费）、外接鼠标平滑滚动（Mos），以及至今困扰无数人的 **HDMI 锁屏后显示器反复亮屏显示“无信号”循环唤醒** 和 **软件调音量导致菜单栏常驻紫色录音圆点**。

**NovaDisplay** 用**一个极轻量的纯原生 Swift / Objective-C / C 应用**一次性解决以上全部问题——无 Electron、零遥测，基于 **GPL-3.0** 完全开源。

### 功能对比一览

| 核心能力 | **NovaDisplay** | BetterDisplay（免费 / Pro \$22） | MonitorControl | Mos |
| :--- | :---: | :---: | :---: | :---: |
| **协议与价格** | **免费开源 (GPL-3.0)** | 免费基础版 / Pro 收费 | 免费 (MIT) | 免费 (MIT) |
| **Apple Silicon DDC/CI**（亮度 / 对比度 / 音量 / 切换输入源） | ✅ | ✅ | ✅ | ❌ |
| **点开悬浮框自动无感同步当前物理输入源** | ✅ | ✅ | ❌ | ❌ |
| **免紫标 CoreAudio HAL 虚拟声卡**（原生音量键与系统滑块） | ✅ | ✅ | ❌ | ❌ |
| **2K / 带鱼屏强制 2x HiDPI + 虚拟副屏（Dummy Screen）** | ✅ | 仅 Pro | ❌ | ❌ |
| **突破高刷限制强制 HDR（如 240Hz）+ 底层色彩链路自选** | ✅ | 仅 Pro | ❌ | ❌ |
| **XDR / HDR 峰值亮度激发** | ✅ | 仅 Pro | ❌ | ❌ |
| **HDMI 锁屏防循环唤醒保护 & 保持信号纯黑待机** | ✅ | ❌ | ❌ | ❌ |
| **240Hz 硬件 VSync 平滑滚轮 + 按应用独立规则** | ✅ | ❌ | ❌ | ✅ |
| **零拷贝 `ScreenCaptureKit` 悬浮画中画**（镜像/旋转/裁剪/穿透） | ✅ | 仅 Pro | ❌ | ❌ |
| **多屏防休眠错位布局锁定与多方案存档** | ✅ | 仅 Pro | ❌ | ❌ |
| **完整命令行 CLI (`novadisplay`) 与 JSON 输出** | ✅ | 仅 Pro | ❌ | ❌ |

---

## 核心特性

### 1. 外接屏 DDC/CI 硬件控制 + 极暗护眼调光
- **直连 Apple Silicon I²C (`IOAVService`)**：通过标准 VESA MCCS 指令直控外接屏**硬件亮度 (`0x10`)、对比度 (`0x12`)、音量 (`0x62`)、静音 (`0x8D`) 及信号输入源 (`0x60`：HDMI 1/2、DP 1/2、USB-C、Thunderbolt)**。
- **开窗即同步**：每次点击菜单栏打开悬浮面板或切线重连时，自动优先读取最新 VCP `0x60` 当前输入源与硬件状态，无需手动刷新。
- **混合极暗调光与护眼色温**：内置屏 / Studio Display 调用原生 `DisplayServices` 平滑调光；亮度降至 0% 以下无缝衔接 `CGSetDisplayTransferByTable` Gamma 曲线与高阶穿透暗色遮罩，支持冷暖色温无级微调。

### 2. 免紫标虚拟声卡驱动 (`CoreAudio HAL`)
- 针对不支持 DDC 调音量的外接显示器，传统软件调音方案会调用系统音频捕获，导致右上角常驻**紫色麦克风/录音提示圆点**。
- NovaDisplay 内置纯 C 编写的 **`NovaDisplayAudio.driver`** 原生 CoreAudio HAL 驱动，彻底消除紫色圆点并恢复键盘原生音量键控制；同时内置 **2.2 秒无声自动挂起** 机制，静音空闲时不占用 `coreaudiod` 休眠锁。

### 3. 突破高刷限制强制 HDR + 底层色彩编码切换 + XDR 激发
- **240Hz 外接屏强制 HDR**：当高刷显示器在 240Hz 下仅暴露 Limited Range PQ 导致 macOS 隐藏系统 HDR 开关时，直接通过 `SkyLight` (`SLSSetDisplayOutputMode`) 与 `IOMobileFramebuffer` 开启 **10-bit RGB BT.2020 HDR10 PQ**，并提供一键切换 **120Hz 原生满血 EDR** 快捷入口。
- **底层连接色彩模式（Connection Color Mode）自选**：列出当前时序下的全部硬件链路格式（`8-bit`/`10-bit`、`RGB`/`YCbCr 4:4:4`/`4:2:2`、`Full`/`Limited`、`SDR`/`HDR10 PQ`），切换时内置 **15 秒无确认自动安全回退**。
- **XDR 峰值亮度激发**：通过 `1×1` HDR `CAMetalLayer` 唤醒 MacBook Pro Liquid Retina XDR 及原生 HDR 显示器的峰值背光余量。

### 4. 非 4K 强制 2x HiDPI + 虚拟显示器（Dummy Screen）
- 封装 `CGVirtualDisplay` 创建任意比例与刷新率（60Hz / 120Hz，可选 HDR10）的虚拟副屏，适配无头 Mac mini 远程桌面、iPad 随航扩展或定比录屏。
- **2K / 带鱼屏一键强制 2x Retina HiDPI**：自动创建 2x 虚拟屏并建立硬件镜像下采样，彻底解决 `2560×1440` / `3440×1440` 字体发虚问题。

### 5. HDMI 锁屏防循环唤醒 & 纯黑待机
- 针对 Apple Silicon 通过 HDMI 连接外接显示器时锁屏后反复亮屏显示“无信号”并熄灭的死循环痛点，提供**锁屏休眠保护**（锁屏自动挂起 DDC 与音频唤醒源）及**保持信号纯黑 LUT 待机**模式。

### 6. 240Hz 硬件 VSync 平滑鼠标滚轮（内置 Mos 替代）
- 独立 `.userInteractive` 线程运行 `CGEventTap` + 最高 **240Hz `CADisplayLink`** 硬件垂直同步，带亚像素余数累积，丝滑不掉帧。
- 原生触控板惯性直通、`Shift` 横向滚动、`Option` 2.8 倍加速、`⌘`/`⌃` 缩放直通，并支持 **按应用独立规则**（如针对 *Windows App* / 远程桌面 / 游戏单独关闭平滑或反转滚轮方向）。

### 7. 零拷贝悬浮画中画（PiP）
- 基于 `ScreenCaptureKit` + `IOSurface` → `CALayer` 硬件零拷贝串流，任意屏幕、虚拟屏或指定应用窗口一键悬浮置顶。
- 支持**水平镜像翻转（提词器模式）**、垂直翻转、90° 旋转、局部裁剪、透明度滑块与**鼠标点击穿透**。

### 8. 多屏布局锁定、全局快捷键与 CLI
- **防休眠错位布局锁定**：记住各屏幕 UUID、精确 `(x, y)` 坐标与主副屏关系，唤醒或重连扩展坞后自动复原；支持多套命名方案一键切换。
- **开箱即用全局快捷键**：
  - `⌃⌥⌘ ↑` / `⌃⌥⌘ ↓`：调节光标所在屏幕亮度（0% 以下自动衔接极暗护眼调光）+ 原生毛玻璃 OSD
  - `⌃⌥⌘ H`：一键开关当前屏幕 HDR / 强制 HDR10
  - `⌃⌥⌘ X`：一键开关 XDR 峰值亮度激发
  - `⌃⌥⌘ R`：**紧急安全重置**（一键复原 SDR 信号、Gamma 曲线、暗色遮罩、XDR、虚拟屏镜像与画中画穿透）

---

## 安装与使用

### 方式一：直接下载预编译安装包（推荐）
1. 前往 [**GitHub Releases**](https://github.com/puson/NovaDisplay/releases) 下载 `NovaDisplay-macOS-arm64.dmg`。
2. 将 **NovaDisplay.app** 拖入 `/Applications`（应用程序）文件夹。
3. 由于开源版本目前采用 ad-hoc 签名（未做 Apple 付费公证），首次运行前在终端执行一行命令解除系统隔离提示：
   ```bash
   xattr -cr /Applications/NovaDisplay.app
   ```
4. 双击启动 **NovaDisplay** 即可。

### 方式二：从源码本地编译
环境要求：**macOS 14.0+（Apple Silicon）** 与 **Xcode Command Line Tools**（`xcode-select --install`）：

```bash
git clone https://github.com/puson/NovaDisplay.git
cd NovaDisplay
./build_app.sh
```

编译产物输出至 `dist/` 目录：
- `dist/NovaDisplay.app` — 菜单栏主程序（已内置 `NovaDisplayAudio.driver`）
- `dist/novadisplay` — 独立 CLI 命令行工具（可软链至 `/usr/local/bin/novadisplay`）

```bash
open dist/NovaDisplay.app
```

---

## CLI 命令行示例

```bash
# 查看所有显示器、分辨率、色彩链路与 DDC 输入源状态（支持 --json）
novadisplay status
novadisplay status --json

# 列出 1 号显示器的全部 HiDPI / LoDPI 分辨率模式
novadisplay modes --display 1

# 调节亮度、极暗调光、色温、对比度、音量与切换物理输入源
novadisplay set --display 1 --brightness 80
novadisplay set --display 1 --dim 35 --warmth 40
novadisplay set --display 1 --input usbc

# 切换分辨率与刷新率
novadisplay mode --display 1 --width 2560 --height 1440 --hidpi --hz 120

# 查看/切换底层连接色彩模式与 HDR
novadisplay colormodes --display 1
novadisplay hdr force --display 1
novadisplay hdr native --display 1
novadisplay hdr off --display 1

# 开关 XDR 峰值亮度激发
novadisplay xdr on --boost 1.6 --display 1
novadisplay xdr off --display 1

# 创建与移除虚拟显示器（--hdr 开启 HDR10 虚拟屏）
novadisplay dummy create --name "2K虚拟副屏" --width 2560 --height 1440 --hz 60 --hdr
novadisplay dummy remove

# 锁定多屏布局 / 保存与切换布局方案
novadisplay layout lock
novadisplay layout save "办公双屏"
novadisplay layout apply "办公双屏"

# 开启 / 关闭零拷贝画中画（支持水平镜像提词器）
novadisplay pip start --display 1 --flip-h
novadisplay pip stop

# 一键全局安全复原
novadisplay reset
```

---

## 已实测兼容显示器

欢迎通过 [**显示器兼容性反馈模板**](https://github.com/puson/NovaDisplay/issues/new?template=monitor_compatibility.yml) 提交你的显示器型号与测试结果，共同完善兼容列表！

| 显示器型号 | 连接方式 | DDC 亮度 | DDC 音量 / 虚拟声卡 | 输入源切换 | HiDPI / HDR |
| :--- | :--- | :---: | :---: | :---: | :---: |
| **32X3A** (4K 240Hz) | DP / Type-C / HDMI | ✅ | ✅ (免紫标虚拟声卡) | ✅ | ✅ (240Hz 强制 HDR) |
| **27D1U** (4K 60Hz) | DP 2 / Type-C | ✅ | ✅ (原生 DDC) | ✅ | ✅ (原生 HDR) |

---

## 社区交流与致谢

- 感谢 [**LINUX DO**](https://linux.do/) 社区（真诚、友善、团结、专业）对开源分享的支持与鼓励，欢迎各位佬友前往 [LINUX DO](https://linux.do/) 交流使用体验与反馈建议！

## 参与贡献与支持

- 如果某款显示器出现 VCP 码异常或功能兼容问题，欢迎提交 [**Monitor Compatibility Report**](https://github.com/puson/NovaDisplay/issues/new?template=monitor_compatibility.yml) 或 [**Bug Report**](https://github.com/puson/NovaDisplay/issues/new?template=bug_report.yml)。
- 欢迎提交 PR 协助适配更多品牌显示器固件或优化体验。
- 如果 **NovaDisplay** 帮你解决了外接屏的种种困扰，欢迎点一颗 **Star** 支持！

## 开源协议

本项目基于 **GNU General Public License v3.0 (GPL-3.0)** 协议开源，详见 [LICENSE](LICENSE)。
