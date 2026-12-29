import SwiftUI
import AppKit
import UniformTypeIdentifiers

@MainActor
private final class MouseScrollViewState: ObservableObject {
    @Published var showModifiers: Bool = false
    @Published var showAppRules: Bool = !SmoothScrollManager.shared.appRules.isEmpty
}

struct MouseScrollTabView: View {
    @ObservedObject var scrollManager = SmoothScrollManager.shared
    @ObservedObject var hotkeyManager = HotkeyAndOSDManager.shared

    @StateObject private var local = MouseScrollViewState()
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = (colorScheme == .dark)

        VStack(alignment: .leading, spacing: 9) {
            if !hotkeyManager.isAccessibilityTrusted {
                HStack(spacing: 7) {
                    Image(systemName: "hand.raised.circle.fill")
                        .foregroundStyle(Color.orange)
                        .font(.system(size: 13))
                    VStack(alignment: .leading, spacing: 1) {
                        Text("需要「辅助功能」权限以接管鼠标滚轮")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text("授权后即可激活 \(scrollManager.activeTargetHz)Hz 平滑滚动与滚轮反转")
                            .font(.system(size: 9.5))
                            .foregroundStyle(Color.secondary)
                    }
                    Spacer()
                    Button("授权") {
                        hotkeyManager.refreshAccessibilityStatus(prompt: true)
                        scrollManager.notifyAccessibilityChanged()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .controlSize(.mini)
                }
                .padding(8)
                .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            // 1. Primary 2-Column Control Center Tiles (Global Smooth Scroll + Independent Reverse Direction)
            HStack(spacing: 7) {
                CCToggleTile(
                    icon: "computermouse.fill",
                    title: "平滑滚动",
                    subtitle: scrollManager.smoothScrollEnabled
                        ? "已同步 \(scrollManager.activeTargetHz)Hz VSync"
                        : "已关闭（原厂顿挫步进）",
                    isOn: scrollManager.smoothScrollEnabled,
                    activeColor: .blue
                ) {
                    scrollManager.smoothScrollEnabled.toggle()
                }

                CCToggleTile(
                    icon: "arrow.up.arrow.down.circle.fill",
                    title: "反转滚轮方向",
                    subtitle: scrollManager.reverseMouseScroll
                        ? "已反转 · 不影响触控板"
                        : "跟随系统默认方向",
                    isOn: scrollManager.reverseMouseScroll,
                    activeColor: .indigo
                ) {
                    scrollManager.reverseMouseScroll.toggle()
                }
            }

            // 2. Mos Core Physics Capsule Sliders + Quick Presets
            CCModuleCard(padding: 11) {
                VStack(alignment: .leading, spacing: 10) {
                    CCCapsuleSlider(
                        title: "滚动步长",
                        subtitleTag: "单格距离",
                        valueText: "\(Int(scrollManager.stepPixels.rounded())) px",
                        icon: "arrow.up.and.down",
                        value: (scrollManager.stepPixels - 15.0) / 80.0,
                        isEnabled: scrollManager.smoothScrollEnabled,
                        onIconTap: { scrollManager.stepPixels = 40.0 },
                        onChanged: { norm in
                            scrollManager.stepPixels = (15.0 + norm * 80.0).rounded()
                        }
                    )

                    CCCapsuleSlider(
                        title: "顺滑阻尼",
                        subtitleTag: "\(Int((scrollManager.smoothTauSeconds * 1000).rounded()))ms",
                        valueText: smoothnessLabel(scrollManager.smoothnessNormalized),
                        icon: "waveform.path.ecg",
                        value: scrollManager.smoothnessNormalized,
                        isEnabled: scrollManager.smoothScrollEnabled,
                        onIconTap: { scrollManager.smoothnessNormalized = 0.42 },
                        onChanged: { norm in
                            scrollManager.smoothnessNormalized = norm
                        }
                    )

                    CCCapsuleSlider(
                        title: "疾速惯性",
                        subtitleTag: "连滚加速",
                        valueText: String(format: "%.1fx", scrollManager.accelerationMultiplier),
                        icon: "hare.fill",
                        value: scrollManager.accelerationNormalized,
                        isEnabled: scrollManager.smoothScrollEnabled,
                        onIconTap: { scrollManager.accelerationNormalized = 0.48 },
                        onChanged: { norm in
                            scrollManager.accelerationNormalized = norm
                        }
                    )

                    Divider().opacity(0.28)

                    // One-Tap Hand-Feel Presets
                    HStack(spacing: 5) {
                        presetButton(
                            title: "电竞跟手",
                            step: 36,
                            smooth: 0.26,
                            accel: 0.36
                        )
                        presetButton(
                            title: "Mos 均衡",
                            step: 40,
                            smooth: 0.42,
                            accel: 0.48
                        )
                        presetButton(
                            title: "网页长滑",
                            step: 54,
                            smooth: 0.66,
                            accel: 0.72
                        )
                    }
                }
            }

            // 3. Per-App Independent Rules & Modifier Shortcuts
            VStack(spacing: 0) {
                CCDisclosureRow(
                    icon: "app.badge.checkmark",
                    title: "特定应用独立设置",
                    summary: scrollManager.appRules.isEmpty ? "全部跟随全局" : "已定制 \(scrollManager.appRules.count) 个应用",
                    isExpanded: $local.showAppRules
                ) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("可针对远程桌面（如 Windows App）、游戏等单独开关「平滑」与「反转」：")
                            .font(.system(size: 9.5))
                            .foregroundStyle(Color.secondary)

                        if !scrollManager.appRules.isEmpty {
                            ForEach(scrollManager.appRules) { rule in
                                appRuleRow(rule)
                            }
                        }

                        HStack(spacing: 8) {
                            let running = scrollManager.candidateRunningApps()
                            if !running.isEmpty {
                                Menu {
                                    ForEach(running) { app in
                                        Button(app.name) {
                                            scrollManager.addAppRule(bundleID: app.bundleID, name: app.name)
                                            local.showAppRules = true
                                        }
                                    }
                                } label: {
                                    Label("添加运行中的应用...", systemImage: "plus.circle.fill")
                                        .font(.system(size: 10.5, weight: .medium))
                                }
                                .menuStyle(.borderlessButton)
                            }

                            Spacer(minLength: 2)

                            Button {
                                pickApplicationFromFinder()
                            } label: {
                                Label("选择应用...", systemImage: "folder")
                                    .font(.system(size: 10))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                        .padding(.top, 2)
                    }
                }

                Divider()
                    .opacity(0.28)
                    .padding(.horizontal, 8)

                CCDisclosureRow(
                    icon: "command",
                    title: "滚轮修饰键增强",
                    summary: modifierSummary,
                    isExpanded: $local.showModifiers
                ) {
                    VStack(alignment: .leading, spacing: 8) {
                        modifierToggleRow(
                            title: "按住 Shift 转为横向滚动",
                            subtitle: "表格、时间轴、代码编辑器横向丝滑平移",
                            isOn: $scrollManager.shiftHorizontalScroll
                        )
                        modifierToggleRow(
                            title: "按住 Option (⌥) 临时疾速翻页",
                            subtitle: "长文档与超长网页瞬间 2.8x 加速",
                            isOn: $scrollManager.optionTurboScroll
                        )
                        modifierToggleRow(
                            title: "按住 ⌘ / ⌃ 智能缩放直通",
                            subtitle: "浏览器与设计软件滚轮缩放不产生惯性漂移",
                            isOn: $scrollManager.bypassZoomModifiers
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
    }

    private func appRuleRow(_ rule: AppScrollRule) -> some View {
        HStack(spacing: 6) {
            if let icon = scrollManager.appIcon(for: rule.bundleID) {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 17, height: 17)
            } else {
                Image(systemName: "app.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.secondary)
                    .frame(width: 17, height: 17)
            }

            Text(rule.name)
                .font(.system(size: 10.5, weight: .medium))
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 4)

            // Independent Per-App Smooth Toggle Pill
            miniRulePill(
                icon: "computermouse.fill",
                label: "平滑",
                isOn: rule.smoothEnabled,
                activeColor: .blue
            ) {
                scrollManager.setAppRuleSmooth(!rule.smoothEnabled, for: rule.bundleID)
            }

            // Independent Per-App Reverse Toggle Pill
            miniRulePill(
                icon: "arrow.up.arrow.down",
                label: "反转",
                isOn: rule.reverseDirection,
                activeColor: .indigo
            ) {
                scrollManager.setAppRuleReverse(!rule.reverseDirection, for: rule.bundleID)
            }

            Button {
                scrollManager.removeAppRule(bundleID: rule.bundleID)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color.secondary.opacity(0.75))
            }
            .buttonStyle(.plain)
            .help("删除此应用独立规则（恢复跟随全局设置）")
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func miniRulePill(
        icon: String,
        label: String,
        isOn: Bool,
        activeColor: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 2.5) {
                Image(systemName: icon)
                    .font(.system(size: 8.5, weight: .semibold))
                Text(label)
                    .font(.system(size: 9.5, weight: isOn ? .semibold : .regular))
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(isOn ? Color.white : Color.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
                Capsule()
                    .fill(isOn ? activeColor : Color.primary.opacity(0.08))
            )
            .overlay(
                Capsule()
                    .strokeBorder(isOn ? activeColor.opacity(0.5) : Color.primary.opacity(0.10), lineWidth: 0.5)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func pickApplicationFromFinder() {
        let panel = NSOpenPanel()
        panel.title = "选择需要独立配置滚轮的应用"
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true

        if panel.runModal() == .OK, let url = panel.url, let bundle = Bundle(url: url), let bid = bundle.bundleIdentifier {
            let displayName = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
                ?? url.deletingPathExtension().lastPathComponent
            scrollManager.addAppRule(bundleID: bid, name: displayName)
            local.showAppRules = true
        }
    }

    private var modifierSummary: String {
        var items: [String] = []
        if scrollManager.shiftHorizontalScroll { items.append("⇧横向") }
        if scrollManager.optionTurboScroll { items.append("⌥加速") }
        if scrollManager.bypassZoomModifiers { items.append("⌘缩放直通") }
        return items.isEmpty ? "已全部关闭" : items.joined(separator: " · ")
    }

    private func smoothnessLabel(_ norm: Double) -> String {
        if norm < 0.32 { return "清脆跟手" }
        if norm < 0.58 { return "均衡丝滑" }
        return "长距惯性"
    }

    private func presetButton(title: String, step: Double, smooth: Double, accel: Double) -> some View {
        let isMatch = abs(scrollManager.stepPixels - step) <= 2.0
            && abs(scrollManager.smoothnessNormalized - smooth) <= 0.06
            && abs(scrollManager.accelerationNormalized - accel) <= 0.06

        return Button {
            scrollManager.smoothScrollEnabled = true
            scrollManager.stepPixels = step
            scrollManager.smoothnessNormalized = smooth
            scrollManager.accelerationNormalized = accel
        } label: {
            Text(title)
                .font(.system(size: 10, weight: isMatch ? .semibold : .medium))
                .foregroundStyle(isMatch ? Color.accentColor : Color.secondary)
                .padding(.vertical, 4.5)
                .frame(maxWidth: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(isMatch ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.055))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(isMatch ? Color.accentColor : Color.clear, lineWidth: 0.9)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func modifierToggleRow(title: String, subtitle: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                Text(subtitle)
                    .font(.system(size: 9.5))
                    .foregroundStyle(Color.secondary)
            }
            Spacer()
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
        }
    }
}
