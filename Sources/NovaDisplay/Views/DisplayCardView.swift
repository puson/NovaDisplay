import SwiftUI
import NovaDisplayShared

private final class DisplayCardLocalState: ObservableObject {
    @Published var isCollapsed: Bool = false
    @Published var scrubbedResolutionIndex: Int? = nil
    @Published var showRefreshRates: Bool = false
    @Published var showColorModes: Bool = false
    @Published var showInputSources: Bool = false
    @Published var showAllResolutions: Bool = false
    @Published var showImageTuning: Bool = false
    @Published var includeLoDPIModes: Bool = false
}

struct DisplayCardView: View {
    let display: ManagedDisplayState
    let isMultiDisplay: Bool
    @ObservedObject var manager: DisplayManager

    @StateObject private var local = DisplayCardLocalState()
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerRow

            if !local.isCollapsed {
                if let revertSec = display.pendingRevertSeconds {
                    pendingRevertBanner(seconds: revertSec)
                }

                if !display.isBuiltin && !display.isVirtual && display.usesSoftwareVolume && !display.usesVirtualAudioDriver {
                    virtualAudioDriverNotice
                }

                // 1. Primary Control Center Capsule Sliders
                VStack(spacing: 9) {
                    brightnessCapsuleSlider

                    if scaledResolutionSteps.count >= 2 {
                        resolutionScalingSlider
                    }

                    if !display.isBuiltin && !display.isVirtual && display.supportsVolumeControl {
                        volumeCapsuleSlider
                    }
                }

                // 2. Control Center Quick Toggle Tiles (HDR / XDR / PiP / Forced HiDPI)
                quickActionTilesSection

                // 3. XDR Peak Boost Slider (Appears seamlessly when XDR is ON)
                if display.supportsXDRBoost && display.xdrBoostEnabled {
                    xdrBoostSliderRow
                }

                // 4. BetterDisplay Collapsible Submenu Rows
                collapsibleMenuGroup
            }
        }
        .padding(.horizontal, 13)
        .padding(.top, 12)
        .padding(.bottom, 11)
    }

    // MARK: - Computed Mode Lists

    /// Ordered from larger text (smaller logical width) on the left to more space (larger logical width) on the right
    private var scaledResolutionSteps: [DisplayModeDTO] {
        let hiDPI = display.availableModes.filter(\.isHiDPI)
        let pool = hiDPI.isEmpty ? display.availableModes : hiDPI

        var bestPerSize: [String: DisplayModeDTO] = [:]
        for m in pool {
            let key = "\(m.width)x\(m.height)"
            if let existing = bestPerSize[key] {
                let mIsCur = (m.width == display.width && m.height == display.height && abs(m.refreshRate - display.refreshRate) < 1.5)
                let curDiff = abs(m.refreshRate - display.refreshRate)
                let exDiff = abs(existing.refreshRate - display.refreshRate)
                if m.isCurrent || mIsCur || (curDiff < exDiff && m.refreshRate >= 59) {
                    bestPerSize[key] = m
                }
            } else {
                bestPerSize[key] = m
            }
        }

        // Keep standard practical range (width >= 1280) sorted ascending for intuitive left-to-right scaling
        let filtered = bestPerSize.values.filter { $0.width >= 1280 }
        let list = filtered.count >= 2 ? filtered : Array(bestPerSize.values)
        return list.sorted { a, b in
            if a.width != b.width { return a.width < b.width }
            return a.height < b.height
        }
    }

    private var currentSizeRefreshRates: [DisplayModeDTO] {
        display.availableModes
            .filter { $0.width == display.width && $0.height == display.height && $0.isHiDPI == display.isHiDPI }
            .sorted { $0.refreshRate > $1.refreshRate }
    }

    // MARK: - Header

    private var headerRow: some View {
        let isDark = (colorScheme == .dark)
        return HStack(spacing: 9) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.06))
                    .frame(width: 28, height: 28)

                Image(systemName: display.isBuiltin ? "laptopcomputer" : (display.isVirtual ? "sparkles.tv" : "display"))
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(display.isVirtual ? Color.purple : Color.primary)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4.5) {
                    Text(display.name)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.primary)
                        .lineLimit(1)

                    if display.isMain && isMultiDisplay {
                        CCMicroBadge(text: "主屏", tint: .blue)
                    }
                    if display.isHiDPI {
                        CCMicroBadge(text: "HiDPI", tint: .green)
                    }
                    if display.isHDREnabled {
                        CCMicroBadge(text: display.isForcedHDR ? "强制HDR" : "HDR", tint: .pink)
                    }
                }

                Text(verbatim: "\(display.width)×\(display.height) · \(Int(display.refreshRate.rounded()))Hz · \(display.activeColorModeSummary)")
                    .font(.system(size: 10))
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if isMultiDisplay {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        local.isCollapsed.toggle()
                    }
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color.secondary)
                        .rotationEffect(.degrees(local.isCollapsed ? -90 : 0))
                        .frame(width: 24, height: 24)
                        .background(Color.primary.opacity(0.06), in: Circle())
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    Task {
                        _ = await PiPStreamManager.shared.startDisplayPiP(displayID: display.displayID, displayName: display.name)
                    }
                } label: {
                    Image(systemName: "pip.enter")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.secondary)
                        .frame(width: 24, height: 24)
                        .background(Color.primary.opacity(0.06), in: Circle())
                }
                .buttonStyle(.plain)
                .help("开启此屏幕的实时悬浮画中画 (PiP)")
            }
        }
    }

    // MARK: - Primary Capsule Sliders

    private var brightnessCapsuleSlider: some View {
        let tag: String = display.supportsNativeBrightness ? "原生" : (display.supportsDDC ? "DDC" : "软件")
        let pctText: String = {
            let b = Int((display.brightness * 100).rounded())
            if display.softDimming > 0.01 {
                return "\(b)% · 极暗 -\(Int((display.softDimming * 100).rounded()))%"
            }
            return "\(b)%"
        }()

        return CCCapsuleSlider(
            title: "亮度",
            subtitleTag: tag,
            valueText: pctText,
            icon: display.brightness < 0.35 ? "sun.min.fill" : "sun.max.fill",
            value: display.brightness,
            onIconTap: {
                if display.softDimming > 0.01 {
                    manager.setSoftDimming(0.0, for: display.displayID)
                }
            },
            onChanged: { val in
                if val > 0.05 && display.softDimming > 0.01 {
                    manager.setSoftDimming(0.0, for: display.displayID)
                }
                manager.setBrightness(val, for: display.displayID)
            }
        )
    }

    private var resolutionScalingSlider: some View {
        let steps = scaledResolutionSteps
        let curIdx: Int = {
            if let exact = steps.firstIndex(where: { $0.width == display.width && $0.height == display.height }) {
                return exact
            }
            // Closest by width
            var bestI = 0
            var bestDist = Int.max
            for (i, m) in steps.enumerated() {
                let d = abs(m.width - display.width)
                if d < bestDist { bestDist = d; bestI = i }
            }
            return bestI
        }()

        let activeIdx = local.scrubbedResolutionIndex ?? curIdx
        let safeIdx = min(max(activeIdx, 0), max(0, steps.count - 1))
        let shownMode = steps[safeIdx]
        let normVal = steps.count > 1 ? Double(curIdx) / Double(steps.count - 1) : 0.5

        let tag: String? = {
            if !display.isBuiltin && display.supportsAnyHDR && shownMode.supportsHDR {
                return shownMode.isHiDPI ? "HiDPI · HDR" : "HDR"
            }
            return shownMode.isHiDPI ? "HiDPI" : "LoDPI"
        }()

        let valueLabel = "\(shownMode.width)×\(shownMode.height)"

        return CCCapsuleSlider(
            title: "分辨率缩放",
            subtitleTag: tag,
            valueText: valueLabel,
            icon: "aspectratio.fill",
            value: normVal,
            tickCount: steps.count,
            onChanged: { norm in
                let idx = Int((norm * Double(steps.count - 1)).rounded())
                local.scrubbedResolutionIndex = min(max(idx, 0), steps.count - 1)
            },
            onCommit: { norm in
                let idx = min(max(Int((norm * Double(steps.count - 1)).rounded()), 0), steps.count - 1)
                let chosen = steps[idx]
                local.scrubbedResolutionIndex = nil
                if chosen.width != display.width || chosen.height != display.height || chosen.isHiDPI != display.isHiDPI {
                    _ = manager.applyDisplayMode(chosen, for: display.displayID)
                }
            }
        )
    }

    private var volumeCapsuleSlider: some View {
        let tag: String = display.supportsDDCVolume ? "DDC" : (display.usesVirtualAudioDriver ? "原生虚拟声卡" : "软件调音")
        let iconName: String = {
            if display.isMuted || display.volume <= 0.005 { return "speaker.slash.fill" }
            if display.volume < 0.35 { return "speaker.wave.1.fill" }
            if display.volume < 0.70 { return "speaker.wave.2.fill" }
            return "speaker.wave.3.fill"
        }()
        let valText = display.isMuted ? "静音" : "\(Int((display.volume * 100).rounded()))%"

        return CCCapsuleSlider(
            title: "音量",
            subtitleTag: tag,
            valueText: valText,
            icon: iconName,
            iconTintWhenMuted: display.isMuted,
            value: display.isMuted ? 0.0 : display.volume,
            onIconTap: {
                manager.toggleMute(for: display.displayID)
            },
            onChanged: { val in
                manager.setVolume(val, for: display.displayID)
            }
        )
    }

    // MARK: - Quick Toggle Tiles (BetterDisplay Control Center Grid)

    private var quickActionTilesSection: some View {
        let needsForcedBypass = !display.supportsSystemHDR && display.supportsForcedHDR
        let sameRateHDR = display.bestSameRateHDRMode
        let sameResHDR = display.bestSameResolutionHDRMode

        let hdrSubtitle: String = {
            if let orig = display.autoAdaptedFromModeSummary, display.isHDREnabled {
                return "\(Int(display.refreshRate.rounded()))Hz · 关即回 \(orig.components(separatedBy: " ").first ?? "")"
            }
            if display.isHDREnabled {
                return "已开启 · \(String(format: "%.1fx", max(1.0, display.maxPotentialEDR))) EDR"
            }
            if needsForcedBypass {
                if let sr = sameRateHDR {
                    return "切 \(sr.width)×\(sr.height) \(Int(sr.refreshRate.rounded()))Hz"
                }
                return "突破高刷限制"
            }
            return "关闭"
        }()

        let showHDR = !display.isBuiltin && display.supportsAnyHDR
        let showXDR = display.supportsXDRBoost
        let showForcedHiDPI = !display.isBuiltin && !display.isVirtual && (display.recommendsForcedHiDPI || display.forcedHiDPIVirtualID != nil)

        return VStack(alignment: .leading, spacing: 6) {
            if showHDR || showXDR || showForcedHiDPI {
                HStack(spacing: 7) {
                    if showHDR {
                        CCToggleTile(
                            icon: display.isHDREnabled ? "sun.max.trianglebadge.exclamationmark.fill" : "tv.and.mediabox",
                            title: needsForcedBypass && !display.isHDREnabled ? "强制 HDR" : "高动态范围 HDR",
                            subtitle: hdrSubtitle,
                            isOn: display.isHDREnabled,
                            activeColor: .pink
                        ) {
                            _ = manager.setHDR(
                                enabled: !display.isHDREnabled,
                                forceSignal: needsForcedBypass,
                                for: display.displayID
                            )
                        }
                    }

                    if showXDR {
                        CCToggleTile(
                            icon: "sparkles",
                            title: "XDR 亮度激发",
                            subtitle: display.xdrBoostEnabled
                                ? String(format: "%.2fx 峰值", display.xdrBoostFactor)
                                : "上限 \(String(format: "%.1fx", display.maxPotentialEDR))",
                            isOn: display.xdrBoostEnabled,
                            activeColor: .orange
                        ) {
                            manager.setXDRBoost(
                                enabled: !display.xdrBoostEnabled,
                                factor: max(1.35, display.xdrBoostFactor),
                                for: display.displayID
                            )
                        }
                    } else if showForcedHiDPI {
                        let active = (display.forcedHiDPIVirtualID != nil)
                        CCToggleTile(
                            icon: active ? "checkmark.seal.fill" : "wand.and.stars",
                            title: "强制 HiDPI",
                            subtitle: active ? "2x Retina 已开启" : "2K 屏高清缩放",
                            isOn: active,
                            activeColor: .purple
                        ) {
                            manager.toggleForcedHiDPI(for: display.displayID)
                        }
                    } else {
                        CCToggleTile(
                            icon: "pip.enter",
                            title: "悬浮画中画",
                            subtitle: "实时串流置顶",
                            isOn: false,
                            activeColor: .blue
                        ) {
                            Task {
                                _ = await PiPStreamManager.shared.startDisplayPiP(displayID: display.displayID, displayName: display.name)
                            }
                        }
                    }
                }
            }

            // Secondary Adaptive HDR Quick Action Pill (e.g. 2560×1440 @ 120Hz Native HDR toggle)
            if showHDR && needsForcedBypass && !display.isHDREnabled && display.refreshRate > 125, let res = sameResHDR {
                Button {
                    _ = manager.switchToNativeHDRMode(for: display.displayID)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 10, weight: .semibold))
                        Text(verbatim: "保持 \(display.width)×\(display.height) 切 \(Int(res.refreshRate.rounded()))Hz 原生满血 HDR")
                            .font(.system(size: 10.5, weight: .medium))
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .opacity(0.7)
                    }
                    .foregroundStyle(Color.pink)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5.5)
                    .background(Color.pink.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
            } else if showHDR && display.isHDREnabled && display.autoAdaptedFromModeSummary != nil, let alt = display.alternateAdaptedHDRMode {
                Button {
                    _ = manager.switchToAlternateAdaptedHDRMode(for: display.displayID)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.left.arrow.right")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(verbatim: "改用 \(alt.width)×\(alt.height) @ \(Int(alt.refreshRate.rounded()))Hz HDR")
                            .font(.system(size: 10.5, weight: .medium))
                        Spacer()
                        Text("关闭均自动恢复原模式")
                            .font(.system(size: 9.5))
                            .foregroundStyle(Color.secondary)
                    }
                    .foregroundStyle(Color.pink)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5.5)
                    .background(Color.pink.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var xdrBoostSliderRow: some View {
        let maxF = max(1.6, display.maxPotentialEDR)
        let norm = min(max((display.xdrBoostFactor - 1.0) / max(0.1, maxF - 1.0), 0.0), 1.0)
        let estNits = Int((500.0 * display.xdrBoostFactor).rounded())

        return CCCapsuleSlider(
            title: "XDR 峰值增益",
            subtitleTag: String(format: "%.2fx", display.xdrBoostFactor),
            valueText: "~\(estNits) nits",
            icon: "sparkles",
            value: norm,
            onChanged: { n in
                let f = 1.0 + n * (maxF - 1.0)
                manager.setXDRBoost(enabled: true, factor: max(1.05, f), for: display.displayID)
            }
        )
    }

    // MARK: - Collapsible BetterDisplay Submenu Group

    private var collapsibleMenuGroup: some View {
        let isDark = (colorScheme == .dark)
        let activeInputText: String = {
            if let cur = display.availableInputs.first(where: \.isActive) { return cur.label }
            if !display.availableInputs.isEmpty { return "\(display.availableInputs.count) 个接口" }
            return display.supportsDDC ? "检测中..." : "不支持"
        }()

        let tuningSummary: String = {
            var parts: [String] = []
            if display.softDimming > 0.01 { parts.append("极暗 -\(Int((display.softDimming * 100).rounded()))%") }
            if abs(display.warmth) >= 0.05 { parts.append(warmthLabel(display.warmth)) }
            if parts.isEmpty { return "标准 · 对比度 \(Int((display.contrast * 100).rounded()))%" }
            return parts.joined(separator: " · ")
        }()

        return VStack(spacing: 0) {
            // 1. Refresh Rate Row
            if !currentSizeRefreshRates.isEmpty {
                CCDisclosureRow(
                    icon: "gauge.with.dots.needle.67percent",
                    title: "屏幕刷新率",
                    summary: "\(Int(display.refreshRate.rounded()))Hz",
                    isExpanded: $local.showRefreshRates
                ) {
                    let cols = [GridItem(.adaptive(minimum: 72), spacing: 5)]
                    LazyVGrid(columns: cols, alignment: .leading, spacing: 5) {
                        ForEach(currentSizeRefreshRates) { rateMode in
                            let hzInt = Int(rateMode.refreshRate.rounded())
                            let isCur = abs(rateMode.refreshRate - display.refreshRate) < 1.0
                            Button {
                                _ = manager.applyDisplayMode(rateMode, for: display.displayID)
                            } label: {
                                HStack(spacing: 3) {
                                    if isCur {
                                        Image(systemName: "checkmark.circle.fill")
                                            .font(.system(size: 9.5))
                                    }
                                    Text(verbatim: "\(hzInt)Hz")
                                        .font(.system(size: 10.5, weight: isCur ? .semibold : .regular, design: .monospaced))
                                    if !display.isBuiltin && display.supportsAnyHDR && rateMode.supportsHDR && !display.supportsSystemHDR {
                                        Text("HDR")
                                            .font(.system(size: 7.5, weight: .bold))
                                            .foregroundStyle(Color.pink)
                                    }
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 5)
                                .frame(maxWidth: .infinity)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(isCur ? Color.accentColor.opacity(0.20) : Color.primary.opacity(0.055))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .strokeBorder(isCur ? Color.accentColor : Color.clear, lineWidth: 1)
                                )
                                .foregroundStyle(isCur ? Color.accentColor : Color.primary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                rowDivider
            }

            // 2. Connection Color Mode Row
            if !display.availableColorModes.isEmpty {
                CCDisclosureRow(
                    icon: "paintpalette",
                    title: "连接色彩模式",
                    summary: display.activeColorModeSummary,
                    isExpanded: $local.showColorModes
                ) {
                    VStack(spacing: 3) {
                        ForEach(display.availableColorModes) { cm in
                            Button {
                                _ = manager.applyHardwareColorMode(cm, for: display.displayID)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: cm.isCurrent ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(cm.isCurrent ? Color.accentColor : Color.secondary.opacity(0.5))
                                    Text(cm.summary)
                                        .font(.system(size: 10.5, weight: cm.isCurrent ? .semibold : .regular, design: .monospaced))
                                        .foregroundStyle(cm.isCurrent ? Color.primary : Color.secondary)
                                        .lineLimit(1)
                                    Spacer()
                                    if cm.isHDR {
                                        CCMicroBadge(text: "HDR", tint: .pink)
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(cm.isCurrent ? Color.accentColor.opacity(0.14) : Color.clear)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                rowDivider
            }

            // 3. Video Input Source Row (External Monitors)
            if !display.isBuiltin && !display.isVirtual && display.supportsDDC {
                CCDisclosureRow(
                    icon: "cable.connector.horizontal",
                    title: "视频输入源",
                    summary: activeInputText,
                    isExpanded: $local.showInputSources
                ) {
                    if display.availableInputs.isEmpty {
                        Text("正在探测显示器可用物理接口...")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Color.secondary)
                            .padding(.vertical, 2)
                    } else {
                        let cols = [GridItem(.adaptive(minimum: 84), spacing: 5)]
                        LazyVGrid(columns: cols, alignment: .leading, spacing: 5) {
                            ForEach(display.availableInputs) { src in
                                Button {
                                    manager.switchInputSource(code: src.code, label: src.label, for: display.displayID)
                                } label: {
                                    HStack(spacing: 3.5) {
                                        if src.isActive {
                                            Image(systemName: "checkmark.circle.fill")
                                                .font(.system(size: 9.5))
                                        }
                                        Text(src.label)
                                            .font(.system(size: 10.5, weight: src.isActive ? .semibold : .regular))
                                            .lineLimit(1)
                                    }
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 5)
                                    .frame(maxWidth: .infinity)
                                    .background(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .fill(src.isActive ? Color.accentColor.opacity(0.20) : Color.primary.opacity(0.055))
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .strokeBorder(src.isActive ? Color.accentColor : Color.clear, lineWidth: 1)
                                    )
                                    .foregroundStyle(src.isActive ? Color.accentColor : Color.primary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                rowDivider
            }

            // 4. Full Resolution Picker Row (HiDPI + LoDPI)
            if !display.availableModes.isEmpty {
                CCDisclosureRow(
                    icon: "rectangle.grid.2x2",
                    title: "全部分辨率档位",
                    summary: "\(display.width)×\(display.height) \(display.isHiDPI ? "HiDPI" : "LoDPI")",
                    isExpanded: $local.showAllResolutions
                ) {
                    fullResolutionGrid
                }

                rowDivider
            }

            // 5. Image Fine-Tuning Row (Soft Dimming, Warmth, Contrast)
            CCDisclosureRow(
                icon: "slider.horizontal.3",
                title: "极暗调光 · 色温 · 对比度",
                summary: tuningSummary,
                isExpanded: $local.showImageTuning
            ) {
                VStack(spacing: 9) {
                    CCCapsuleSlider(
                        title: "极暗软件调光",
                        valueText: display.softDimming > 0.005 ? "-\(Int((display.softDimming * 100).rounded()))%" : "关闭",
                        icon: "moon.stars.fill",
                        value: display.softDimming / 0.90,
                        onIconTap: { manager.setSoftDimming(0.0, for: display.displayID) },
                        onChanged: { manager.setSoftDimming($0 * 0.90, for: display.displayID) }
                    )

                    CCCapsuleSlider(
                        title: "色温与护眼",
                        valueText: warmthLabel(display.warmth),
                        icon: "thermometer.sun.fill",
                        value: (display.warmth + 1.0) / 2.0,
                        onIconTap: { manager.setWarmth(0.0, for: display.displayID) },
                        onChanged: { manager.setWarmth($0 * 2.0 - 1.0, for: display.displayID) }
                    )

                    CCCapsuleSlider(
                        title: display.supportsDDC ? "硬件对比度" : "软件对比度",
                        subtitleTag: display.supportsDDC ? "DDC" : nil,
                        valueText: "\(Int((display.contrast * 100).rounded()))%",
                        icon: "circle.lefthalf.filled",
                        value: display.contrast,
                        onChanged: { manager.setContrast($0, for: display.displayID) }
                    )
                }
                .padding(.top, 2)
            }
        }
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(isDark ? Color.black.opacity(0.18) : Color.black.opacity(0.035))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.6)
        )
    }

    private var rowDivider: some View {
        Divider()
            .opacity(0.28)
            .padding(.horizontal, 8)
    }

    private var fullResolutionGrid: some View {
        let hiDPI = display.availableModes.filter(\.isHiDPI)
        let loDPI = display.availableModes.filter { !$0.isHiDPI }
        let pool = local.includeLoDPIModes ? (hiDPI + loDPI) : (hiDPI.isEmpty ? loDPI : hiDPI)

        var bestPerSize: [String: DisplayModeDTO] = [:]
        var orderedKeys: [String] = []
        for m in pool {
            let key = "\(m.width)x\(m.height)-\(m.isHiDPI)"
            if let existing = bestPerSize[key] {
                let curDiff = abs(m.refreshRate - display.refreshRate)
                let exDiff = abs(existing.refreshRate - display.refreshRate)
                if m.isCurrent || (curDiff < exDiff && m.refreshRate >= 59) {
                    bestPerSize[key] = m
                }
            } else {
                bestPerSize[key] = m
                orderedKeys.append(key)
            }
        }
        let items = orderedKeys.compactMap { bestPerSize[$0] }.prefix(14)

        return VStack(alignment: .leading, spacing: 6) {
            if !loDPI.isEmpty && !hiDPI.isEmpty {
                HStack {
                    Spacer()
                    Toggle("包含 LoDPI 原生", isOn: $local.includeLoDPIModes)
                        .toggleStyle(.checkbox)
                        .controlSize(.mini)
                        .font(.system(size: 10))
                }
            }

            let cols = [GridItem(.flexible(), spacing: 5), GridItem(.flexible(), spacing: 5)]
            LazyVGrid(columns: cols, spacing: 5) {
                ForEach(Array(items)) { mode in
                    let active = (mode.width == display.width && mode.height == display.height && mode.isHiDPI == display.isHiDPI)
                    Button {
                        _ = manager.applyDisplayMode(mode, for: display.displayID)
                    } label: {
                        HStack(spacing: 3) {
                            Text(verbatim: "\(mode.width)×\(mode.height)")
                                .font(.system(size: 10.5, weight: active ? .semibold : .regular, design: .monospaced))
                                .lineLimit(1)
                            if mode.isHiDPI {
                                CCMicroBadge(text: "Hi", tint: .green)
                            }
                            if !display.isBuiltin && display.supportsAnyHDR && mode.supportsHDR {
                                CCMicroBadge(text: "HDR", tint: .pink)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 5)
                        .frame(maxWidth: .infinity)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(active ? Color.accentColor.opacity(0.20) : Color.primary.opacity(0.055))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(active ? Color.accentColor : Color.clear, lineWidth: 1)
                        )
                        .foregroundStyle(active ? Color.accentColor : Color.primary)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - Actionable Banners

    private func pendingRevertBanner(seconds: Int) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Color.orange)
                .font(.system(size: 12))
            VStack(alignment: .leading, spacing: 1) {
                Text("确认新的 HDR / 色彩信号？")
                    .font(.system(size: 11, weight: .semibold))
                Text("\(seconds) 秒后若未确认将自动还原")
                    .font(.system(size: 9.5))
                    .foregroundStyle(Color.secondary)
            }
            Spacer()
            Button("还原") { manager.revertColorModeChange(for: display.displayID) }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            Button("保留") { manager.confirmColorModeChange(for: display.displayID) }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .controlSize(.mini)
        }
        .padding(8)
        .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var virtualAudioDriverNotice: some View {
        HStack(spacing: 7) {
            Image(systemName: "waveform.badge.checkmark")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.purple)
            VStack(alignment: .leading, spacing: 1) {
                Text("安装虚拟声卡驱动（免控制中心紫标）")
                    .font(.system(size: 10.5, weight: .semibold))
                Text("一次授权解锁系统原生音量滑块")
                    .font(.system(size: 9.5))
                    .foregroundStyle(Color.secondary)
            }
            Spacer(minLength: 4)
            Button("安装") { manager.installVirtualAudioDriver() }
                .buttonStyle(.borderedProminent)
                .tint(.purple)
                .controlSize(.mini)
        }
        .padding(8)
        .background(Color.purple.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func warmthLabel(_ w: Double) -> String {
        if abs(w) < 0.04 { return "标准" }
        if w > 0 { return "暖 +\(Int((w * 100).rounded()))%" }
        return "冷 \(Int((w * 100).rounded()))%"
    }
}
