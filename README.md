<div align="center">

# NovaDisplay

**A free, open-source, native macOS Control Center for external displays & peripherals.**

*Apple Silicon DDC/CI · Forced 2x HiDPI · 240Hz HDR Unlock · Zero-Purple-Dot HAL Audio · 240Hz Smooth Scrolling · HDMI Lock-Screen Anti-Wake · Zero-Copy PiP*

[![License: GPL v3](https://img.shields.io/badge/License-GPLv3-blue.svg)](LICENSE)
[![macOS 14+](https://img.shields.io/badge/macOS-14.0%2B%20(Apple%20Silicon)-000000?logo=apple&logoColor=white)](https://github.com/puson/NovaDisplay/releases)
[![Swift](https://img.shields.io/badge/Swift-Native%20AppKit%20%2F%20SwiftUI-F05138?logo=swift&logoColor=white)](Package.swift)
[![GitHub Release](https://img.shields.io/github/v/release/puson/NovaDisplay?include_prereleases&label=Release)](https://github.com/puson/NovaDisplay/releases)
[![GitHub Stars](https://img.shields.io/github/stars/puson/NovaDisplay?style=social)](https://github.com/puson/NovaDisplay/stargazers)
[![LINUX DO](https://img.shields.io/badge/Community-LINUX%20DO-1E88E5?logo=discourse&logoColor=white)](https://linux.do/)

**English** | [简体中文](README_CN.md)

<br />

<img src="docs/preview.jpg" alt="NovaDisplay Control Center Preview" width="380" />

</div>

---

## Why NovaDisplay?

If you use an external monitor with an Apple Silicon Mac, you usually end up installing 3–4 separate apps (some paid) just to get basic ergonomics right: hardware brightness/volume/input switching, sharp 2K HiDPI scaling, HDR on high-refresh monitors, smooth mouse wheel scrolling, and fixing macOS's notorious HDMI sleep/wake loops.

**NovaDisplay** replaces them with **one ultra-lightweight, 100% native Swift / Objective-C / C app** — zero Electron, zero telemetry, completely open source under **GPL-3.0**.

### Feature Comparison

| Feature | **NovaDisplay** | BetterDisplay (Free / Pro \$22) | MonitorControl | Mos |
| :--- | :---: | :---: | :---: | :---: |
| **License & Price** | **Free & Open Source (GPL-3.0)** | Free / Paid Pro | Free (MIT) | Free (MIT) |
| **Apple Silicon DDC/CI** (Brightness, Contrast, Volume, Input Switch) | ✅ | ✅ | ✅ | ❌ |
| **Auto-Sync Input Source on Popover Open** | ✅ | ✅ | ❌ | ❌ |
| **Zero-Purple-Dot CoreAudio HAL Virtual Audio** (System volume keys & HUD) | ✅ | ✅ | ❌ | ❌ |
| **Forced 2x HiDPI on 2K / Ultrawide + Virtual Dummy Screens** | ✅ | Pro Only | ❌ | ❌ |
| **Force HDR on High-Refresh Monitors (e.g. 240Hz) + Raw Color Mode Picker** | ✅ | Pro Only | ❌ | ❌ |
| **XDR / HDR Peak Brightness Upscaling** | ✅ | Pro Only | ❌ | ❌ |
| **HDMI Lock-Screen Anti-Wake Sleep Guard & Pure-Black OLED Standby** | ✅ | ❌ | ❌ | ❌ |
| **240Hz Hardware-VSync Smooth Mouse Scrolling + Per-App Rules** | ✅ | ❌ | ❌ | ✅ |
| **Zero-Copy `ScreenCaptureKit` PiP** (Mirror / Rotate / Crop / Click-Through) | ✅ | Pro Only | ❌ | ❌ |
| **Multi-Display Layout Lock & Presets** | ✅ | Pro Only | ❌ | ❌ |
| **Full CLI (`novadisplay`) & JSON Output** | ✅ | Pro Only | ❌ | ❌ |

---

## Key Features

### 1. Hardware DDC/CI Control & Hybrid Night Dimming
- **Direct Apple Silicon I²C (`IOAVService`)**: Controls external monitor **hardware brightness (`0x10`)**, **contrast (`0x12`)**, **hardware volume (`0x62`)**, **mute (`0x8D`)**, and **input source (`0x60`: HDMI 1/2, DP 1/2, USB-C, Thunderbolt)**.
- **Live Input Sync**: Automatically queries VCP `0x60` whenever you open the control center or switch cables/ports—no manual refresh required.
- **Native Backlight + Hybrid Sub-Zero Dimming**: Uses native `DisplayServices` on built-in Retina / Apple Studio Display, and seamlessly blends `CGSetDisplayTransferByTable` gamma curves with click-through overlays + stepless color warmth for ultra-dim late-night work.

### 2. Zero-Purple-Dot Virtual Audio Driver (`CoreAudio HAL`)
- Many external monitors over HDMI/DP ignore DDC volume commands, forcing other apps to use macOS screen/audio capture APIs that trigger a persistent **purple recording indicator** in the menu bar.
- NovaDisplay ships a native C **CoreAudio HAL Plug-In (`NovaDisplayAudio.driver`)** that bridges external display audio cleanly—restoring native keyboard volume keys & macOS volume slider with **zero purple dot** and **2.2s silence auto-suspend** so `coreaudiod` never blocks Mac sleep.

### 3. Forced High-Refresh HDR, Raw Connection Color Modes & XDR Boost
- **Unlock HDR on 240Hz Monitors**: When a 4K/2K 240Hz display exposes only Limited-Range PQ and macOS hides the native HDR toggle, NovaDisplay talks directly to `SkyLight` (`SLSSetDisplayOutputMode`) & `IOMobileFramebuffer` to enable **10-bit RGB BT.2020 HDR10 PQ**, plus a one-click toggle for **native full-bandwidth EDR** at 120Hz.
- **Connection Color Mode Picker**: Inspect and switch every hardware link encoding (`8-bit` / `10-bit`, `RGB` / `YCbCr 4:4:4` / `4:2:2`, `Full` / `Limited`, `SDR` / `HDR10 PQ`) with a **15-second auto-revert safety countdown**.
- **XDR Peak Brightness Upscaling**: Uses a `1×1` HDR `CAMetalLayer` (`wantsExtendedDynamicRangeContent`) to unlock full EDR backlight headroom on MacBook Pro XDR & native HDR displays.

### 4. Forced 2x HiDPI & Virtual Dummy Displays
- Create custom-aspect-ratio **Virtual Displays (`CGVirtualDisplay`)** at 60Hz/120Hz (with optional HDR10 BT.2020) for headless Mac minis, iPad Sidecar, or clean screen recording.
- **One-Click 2x Retina HiDPI** for 2K (`2560×1440`) and ultrawide (`3440×1440`) external screens via hardware-mirrored downsampling—eliminating blurry macOS fonts.

### 5. HDMI Lock-Screen Anti-Wake Guard & Pure-Black OLED Standby
- Fixes the infamous Apple Silicon HDMI bug where locking your Mac causes an external monitor to wake up repeatedly showing *"No Signal"* in an endless loop.
- Suspends DDC/audio wake assertions on screen lock and offers **Keep-Signal Pure-Black LUT Standby** (zero-LUT hardware blackout that keeps the HDMI link alive without triggering panel wake loops).

### 6. 240Hz VSync Smooth Mouse Scrolling (Built-in Mos Alternative)
- Dedicated `.userInteractive` RunLoop running a `CGEventTap` + hardware-VSync `CADisplayLink` up to **240Hz** with sub-pixel remainder accumulation.
- Native Trackpad gesture/momentum pass-through, `Shift` horizontal scroll, `Option` 2.8x turbo scroll, `⌘`/`⌃` zoom pass-through, and **Per-App Independent Rules** (e.g., disable smoothing or invert direction only for Remote Desktop / *Windows App* / games).

### 7. Zero-Copy Floating Picture-in-Picture (PiP)
- Powered by `ScreenCaptureKit` + zero-copy `IOSurface` → `CALayer` rendering for any physical screen, virtual screen, or app window.
- Hover toolbar with **horizontal mirror (teleprompter mode)**, vertical flip, 90° rotation, region cropping, opacity slider, and **mouse click-through**.

### 8. Multi-Display Layout Protection, Global Hotkeys & CLI
- **Layout Lock**: Saves display UUIDs, exact `(x, y)` arrangement, and primary display assignments; automatically restores positions after sleep/wake or dock reconnects.
- **Global Hotkeys** (Carbon APIs, works out of the box):
  - `⌃⌥⌘ ↑` / `⌃⌥⌘ ↓`: Adjust brightness on the cursor's display (seamlessly transitions into sub-zero dimming below 0%) with native frosted-glass OSD
  - `⌃⌥⌘ H`: Toggle HDR / Forced HDR10 on active display
  - `⌃⌥⌘ X`: Toggle XDR brightness upscaling
  - `⌃⌥⌘ R`: **Emergency Panic Reset** (instantly restores SDR, gamma LUTs, overlays, XDR, virtual mirrors, and PiP click-through)
- **Full CLI (`novadisplay`)**: Communicates over Unix Domain Socket (`/tmp/novadisplay-<uid>.sock`) for automation with Raycast, Apple Shortcuts, or shell scripts.

---

## Installation

### Option 1: Download Prebuilt Release (Recommended)
1. Download `NovaDisplay-macOS-arm64.dmg` from [**GitHub Releases**](https://github.com/puson/NovaDisplay/releases).
2. Drag **NovaDisplay.app** into `/Applications`.
3. Because this open-source build is currently ad-hoc signed (not Apple notarized), clear the quarantine attribute once before first launch:
   ```bash
   xattr -cr /Applications/NovaDisplay.app
   ```
4. Launch **NovaDisplay** from Applications.

### Option 2: Build from Source
Requires **macOS 14.0+ (Apple Silicon)** and **Xcode Command Line Tools** (`xcode-select --install`):

```bash
git clone https://github.com/puson/NovaDisplay.git
cd NovaDisplay
./build_app.sh
```

Build outputs are placed in `dist/`:
- `dist/NovaDisplay.app` — Menu bar app (bundles `NovaDisplayAudio.driver` inside `Contents/Resources/`)
- `dist/novadisplay` — Standalone CLI binary (optionally symlink to `/usr/local/bin/novadisplay`)

```bash
open dist/NovaDisplay.app
```

---

## CLI Usage (`novadisplay`)

```bash
# Show all displays, resolutions, HDR/color link state, and DDC inputs (supports --json)
novadisplay status
novadisplay status --json

# List all available HiDPI / LoDPI modes for display #1
novadisplay modes --display 1

# Set brightness, sub-zero dimming, warmth, contrast, volume, or switch physical input
novadisplay set --display 1 --brightness 80
novadisplay set --display 1 --dim 35 --warmth 40
novadisplay set --display 1 --input usbc

# Switch resolution and refresh rate
novadisplay mode --display 1 --width 2560 --height 1440 --hidpi --hz 120

# Inspect and switch hardware connection color modes (RGB / YCbCr / 10-bit / HDR10 PQ)
novadisplay colormodes --display 1
novadisplay hdr force --display 1
novadisplay hdr native --display 1
novadisplay hdr off --display 1

# Toggle XDR peak brightness boost
novadisplay xdr on --boost 1.6 --display 1
novadisplay xdr off --display 1

# Create / remove virtual displays (optional --hdr for BT.2020 HDR10)
novadisplay dummy create --name "Virtual 2K" --width 2560 --height 1440 --hz 60 --hdr
novadisplay dummy remove

# Lock or save/apply multi-display layout presets
novadisplay layout lock
novadisplay layout save "Desk Setup"
novadisplay layout apply "Desk Setup"

# Start / stop zero-copy PiP (with teleprompter horizontal mirror)
novadisplay pip start --display 1 --flip-h
novadisplay pip stop

# Global emergency safety reset
novadisplay reset
```

---

## Verified Monitors

Tested personally and by the community — feel free to submit your monitor via the [**Monitor Compatibility Report**](https://github.com/puson/NovaDisplay/issues/new?template=monitor_compatibility.yml) template!

| Monitor | Connection | DDC Brightness | DDC Volume / Virtual Audio | Input Switch | HiDPI / HDR |
| :--- | :--- | :---: | :---: | :---: | :---: |
| **32X3A** (4K 240Hz) | DP / Type-C / HDMI | ✅ | ✅ (Virtual HAL) | ✅ | ✅ (240Hz Forced HDR) |
| **27D1U** (4K 60Hz) | DP 2 / Type-C | ✅ | ✅ (DDC) | ✅ | ✅ (Native HDR) |

---

## Community & Acknowledgments

- Special thanks to the [**LINUX DO**](https://linux.do/) community for the open-source spirit, feedback, and discussions. Welcome to join the conversation on [LINUX DO](https://linux.do/)!

## Contributing & Support

- Found a monitor with quirky VCP codes or a macOS regression? Open a [**Compatibility Report**](https://github.com/puson/NovaDisplay/issues/new?template=monitor_compatibility.yml) or [**Bug Report**](https://github.com/puson/NovaDisplay/issues/new?template=bug_report.yml).
- Pull requests for new monitor quirks, UI polish, and localization are warmly welcomed.
- If **NovaDisplay** saved you from buying multiple utilities or fixed your external monitor workflow, consider giving this repo a **Star**!

## License

NovaDisplay is licensed under the **GNU General Public License v3.0 (GPL-3.0)** — see [LICENSE](LICENSE) for details.
