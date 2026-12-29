import SwiftUI

enum NovaTab: String, CaseIterable, Identifiable {
    case displays = "显示器"
    case mouse    = "鼠标"
    case virtual  = "虚拟屏"
    case pip      = "画中画"
    case settings = "设置"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .displays: return "display"
        case .mouse:    return "computermouse"
        case .virtual:  return "sparkles.tv"
        case .pip:      return "pip"
        case .settings: return "gearshape"
        }
    }

    static var primaryTabs: [NovaTab] {
        [.displays, .mouse, .virtual, .pip]
    }
}

final class MenuBarPanelMetrics: ObservableObject {
    @Published var maxScrollHeight: CGFloat = 580
    @Published var measuredContentHeight: CGFloat = 0
}

private final class MenuBarTabState: ObservableObject {
    @Published var selectedTab: NovaTab = .displays
}

private struct InnerContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let n = nextValue()
        if n > 0 { value = n }
    }
}

private struct CardBodyHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let n = nextValue()
        if n > 0 { value = n }
    }
}

struct MenuBarRootView: View {
    @ObservedObject var displayManager = DisplayManager.shared
    @ObservedObject var virtualManager = VirtualScreenManager.shared
    @ObservedObject var pipManager = PiPStreamManager.shared
    @ObservedObject var layoutManager = LayoutProtectionManager.shared
    @ObservedObject var hotkeyManager = HotkeyAndOSDManager.shared
    @ObservedObject var metrics: MenuBarPanelMetrics

    @StateObject private var tabState = MenuBarTabState()
    @Environment(\.colorScheme) private var colorScheme

    let onTotalPanelHeightChange: ((CGFloat) -> Void)?

    init(
        metrics: MenuBarPanelMetrics,
        onTotalPanelHeightChange: ((CGFloat) -> Void)? = nil
    ) {
        self.metrics = metrics
        self.onTotalPanelHeightChange = onTotalPanelHeightChange
    }

    var body: some View {
        let isDark = (colorScheme == .dark)
        let r = CCStyle.popoverCornerRadius
        let shape = RoundedRectangle(cornerRadius: r, style: .continuous)

        VStack(spacing: 0) {
            // Sub-tab back header (only shown when viewing Virtual / PiP / Settings)
            if tabState.selectedTab != .displays {
                HStack(spacing: 8) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.14)) {
                            tabState.selectedTab = .displays
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 10.5, weight: .semibold))
                            Text("返回")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3.5)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Text(tabState.selectedTab.rawValue)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Color.primary)

                    Spacer()
                }
                .padding(.horizontal, 13)
                .padding(.top, 11)
                .padding(.bottom, 5)
            }

            // Accessibility Quick-Auth Notice (only if AX not granted)
            if hotkeyManager.interceptMediaKeysOnExternal && !hotkeyManager.isAccessibilityTrusted {
                HStack(spacing: 6) {
                    Image(systemName: "hand.raised.circle.fill")
                        .foregroundStyle(Color.orange)
                        .font(.system(size: 11.5))
                    Text("开启「辅助功能」以完全屏蔽系统灰色禁音框")
                        .font(.system(size: 10, weight: .medium))
                        .lineLimit(1)
                    Spacer()
                    Button("授权") {
                        hotkeyManager.refreshAccessibilityStatus(prompt: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.13))
            }

            // Transient Status Toast (dismissible)
            if let banner = displayManager.statusBanner {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(Color.accentColor)
                        .font(.system(size: 11))
                    Text(banner)
                        .font(.system(size: 10))
                        .foregroundStyle(Color.primary)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    Button {
                        displayManager.statusBanner = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(Color.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 6)
                .background(Color.accentColor.opacity(0.12))
            }

            // Direct unclipped layout when content fits screen; seamless ScrollView only when taller than maxScrollHeight
            if metrics.measuredContentHeight > metrics.maxScrollHeight {
                ScrollView(.vertical, showsIndicators: false) {
                    mainContentStack
                }
                .frame(height: metrics.maxScrollHeight)
            } else {
                mainContentStack
            }

            Divider()
                .opacity(isDark ? 0.25 : 0.32)
                .padding(.horizontal, 13)

            // BetterDisplay Minimal Single-Line Bottom Utility Bar
            bottomToolbar
        }
        .frame(width: CCStyle.popoverWidth)
        .fixedSize(horizontal: true, vertical: true)
        .background(
            GeometryReader { geo in
                Color.clear.preference(key: CardBodyHeightKey.self, value: geo.size.height)
            }
        )
        .background(
            ZStack {
                shape.fill(.ultraThinMaterial)
                shape.fill(isDark ? Color.black.opacity(0.18) : Color.white.opacity(0.28))
            }
        )
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(
                LinearGradient(
                    colors: isDark
                        ? [Color.white.opacity(0.26), Color.white.opacity(0.10)]
                        : [Color.white.opacity(0.82), Color.white.opacity(0.45)],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: 0.85
            )
        )
        .overlay(
            shape.strokeBorder(
                Color.black.opacity(isDark ? 0.35 : 0.08),
                lineWidth: 0.45
            )
        )
        .background {
            // Pure outer-only continuous-squircle drop shadow (strictly masked to zero inside the card, zero rectangular edges)
            shape
                .fill(Color.black)
                .shadow(color: Color.black.opacity(isDark ? 0.42 : 0.20), radius: 11, x: 0, y: 5)
                .shadow(color: Color.black.opacity(isDark ? 0.22 : 0.08), radius: 2.5, x: 0, y: 1)
                .mask {
                    Rectangle()
                        .padding(.top, -CCStyle.shadowPadTop)
                        .padding(.horizontal, -CCStyle.shadowPadHorizontal)
                        .padding(.bottom, -CCStyle.shadowPadBottom)
                        .overlay {
                            shape.blendMode(.destinationOut)
                        }
                        .compositingGroup()
                }
        }
        .padding(.top, CCStyle.shadowPadTop)
        .padding(.horizontal, CCStyle.shadowPadHorizontal)
        .padding(.bottom, CCStyle.shadowPadBottom)
        .onPreferenceChange(InnerContentHeightKey.self) { innerH in
            if abs(metrics.measuredContentHeight - innerH) > 0.5 {
                metrics.measuredContentHeight = innerH
            }
        }
        .onPreferenceChange(CardBodyHeightKey.self) { cardH in
            guard cardH > 60 else { return }
            let totalH = cardH + CCStyle.shadowPadTop + CCStyle.shadowPadBottom
            onTotalPanelHeightChange?(totalH)
        }
    }

    @ViewBuilder
    private var mainContentStack: some View {
        let isDark = (colorScheme == .dark)

        Group {
            switch tabState.selectedTab {
            case .displays:
                VStack(alignment: .leading, spacing: 0) {
                    let multi = displayManager.displays.count > 1
                    ForEach(Array(displayManager.displays.enumerated()), id: \.element.id) { idx, disp in
                        DisplayCardView(display: disp, isMultiDisplay: multi, manager: displayManager)
                        if idx < displayManager.displays.count - 1 {
                            Divider()
                                .opacity(isDark ? 0.25 : 0.32)
                                .padding(.horizontal, 13)
                        }
                    }
                }
            case .mouse:
                MouseScrollTabView()
                    .padding(.horizontal, 12)
                    .padding(.top, 4)
                    .padding(.bottom, 10)
            case .virtual:
                VirtualScreensTabView()
                    .padding(.horizontal, 12)
                    .padding(.top, 4)
                    .padding(.bottom, 10)
            case .pip:
                PiPStreamTabView()
                    .padding(.horizontal, 12)
                    .padding(.top, 4)
                    .padding(.bottom, 10)
            case .settings:
                LayoutAndSettingsTabView()
                    .padding(.horizontal, 12)
                    .padding(.top, 4)
                    .padding(.bottom, 10)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .background(
            GeometryReader { geo in
                Color.clear.preference(key: InnerContentHeightKey.self, value: geo.size.height)
            }
        )
    }

    private var bottomToolbar: some View {
        HStack(spacing: 2) {
            ForEach(NovaTab.primaryTabs) { tab in
                let isSelected = (tabState.selectedTab == tab)
                let badgeCount: Int = {
                    if tab == .virtual { return virtualManager.activeScreens.count }
                    if tab == .pip { return pipManager.sessions.count }
                    return 0
                }()

                Button {
                    withAnimation(.easeInOut(duration: 0.14)) {
                        tabState.selectedTab = tab
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: tab.icon)
                            .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                        Text(tab.rawValue)
                            .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                            .lineLimit(1)
                        if badgeCount > 0 {
                            Text("\(badgeCount)")
                                .font(.system(size: 8.5, weight: .bold))
                                .lineLimit(1)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 0.5)
                                .background(Color.accentColor.opacity(0.24), in: Capsule())
                        }
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4.5)
                    .background(
                        RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                            .fill(isSelected ? Color.accentColor.opacity(0.16) : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            Spacer(minLength: 4)

            HStack(spacing: 1) {
                // Settings Gear Button (BetterDisplay style right-side utility icon)
                let isSettingsSelected = (tabState.selectedTab == .settings)
                Button {
                    withAnimation(.easeInOut(duration: 0.14)) {
                        tabState.selectedTab = isSettingsSelected ? .displays : .settings
                    }
                } label: {
                    Image(systemName: isSettingsSelected ? "gearshape.fill" : "gearshape")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(isSettingsSelected ? Color.accentColor : Color.secondary)
                        .frame(width: 23, height: 23)
                        .background(
                            Circle()
                                .fill(isSettingsSelected ? Color.accentColor.opacity(0.16) : Color.clear)
                        )
                }
                .buttonStyle(.plain)
                .help("应用与快捷键设置")

                // Quick Layout Lock Toggle
                Button {
                    layoutManager.setLayoutLocked(!layoutManager.isLayoutLocked)
                } label: {
                    Image(systemName: layoutManager.isLayoutLocked ? "lock.fill" : "lock.open")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(layoutManager.isLayoutLocked ? Color.green : Color.secondary)
                        .frame(width: 23, height: 23)
                        .background(
                            Circle()
                                .fill(layoutManager.isLayoutLocked ? Color.green.opacity(0.16) : Color.clear)
                        )
                }
                .buttonStyle(.plain)
                .help(layoutManager.isLayoutLocked ? "多屏布局已锁定（点击解除）" : "锁定当前多屏排列与分辨率")

                // Refresh Displays & DDC
                Button {
                    displayManager.forceRefreshAll()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.secondary)
                        .frame(width: 23, height: 23)
                }
                .buttonStyle(.plain)
                .help("刷新显示器与 DDC 状态")

                // Quit
                Button {
                    NSApplication.shared.terminate(nil)
                } label: {
                    Image(systemName: "power")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.secondary)
                        .frame(width: 23, height: 23)
                }
                .buttonStyle(.plain)
                .help("退出 NovaDisplay")
            }
        }
        .padding(.horizontal, 13)
        .padding(.top, 8)
        .padding(.bottom, 10.5)
    }
}
