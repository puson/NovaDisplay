import SwiftUI
import AppKit

// MARK: - BetterDisplay / macOS Control Center Style Design System

enum CCStyle {
    static let popoverWidth: CGFloat = 364
    static let popoverCornerRadius: CGFloat = 18
    static let cardCornerRadius: CGFloat = 13
    static let sliderHeight: CGFloat = 25
    static let shadowPadTop: CGFloat = 8
    static let shadowPadHorizontal: CGFloat = 20
    static let shadowPadBottom: CGFloat = 24
}

// MARK: - Frosted Module Card Container

struct CCModuleCard<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    let padding: CGFloat
    let content: Content

    init(padding: CGFloat = 11, @ViewBuilder content: () -> Content) {
        self.padding = padding
        self.content = content()
    }

    var body: some View {
        let isDark = (colorScheme == .dark)
        content
            .padding(padding)
            .background(
                RoundedRectangle(cornerRadius: CCStyle.cardCornerRadius, style: .continuous)
                    .fill(isDark ? Color.white.opacity(0.085) : Color.white.opacity(0.55))
            )
            .overlay(
                RoundedRectangle(cornerRadius: CCStyle.cardCornerRadius, style: .continuous)
                    .strokeBorder(
                        isDark ? Color.white.opacity(0.13) : Color.black.opacity(0.08),
                        lineWidth: 0.75
                    )
            )
    }
}

// MARK: - Authentic Control Center Thick Capsule Slider (Continuous & Discrete Scrubbing)

private final class CCSliderLocalState: ObservableObject {
    @Published var isDragging: Bool = false
    @Published var dragValue: Double = 0.0
    @Published var isHovering: Bool = false
}

struct CCCapsuleSlider: View {
    @Environment(\.colorScheme) private var colorScheme

    let title: String
    let subtitleTag: String?
    let valueText: String
    let icon: String
    let iconTintWhenMuted: Bool
    let value: Double                      // Normalized 0.0 ... 1.0
    let tickCount: Int                     // 0 = continuous, >1 = discrete snap dots (e.g. resolution steps)
    let isEnabled: Bool
    let onIconTap: (() -> Void)?
    let onChanged: (Double) -> Void
    let onCommit: ((Double) -> Void)?

    @StateObject private var local = CCSliderLocalState()

    init(
        title: String,
        subtitleTag: String? = nil,
        valueText: String,
        icon: String,
        iconTintWhenMuted: Bool = false,
        value: Double,
        tickCount: Int = 0,
        isEnabled: Bool = true,
        onIconTap: (() -> Void)? = nil,
        onChanged: @escaping (Double) -> Void,
        onCommit: ((Double) -> Void)? = nil
    ) {
        self.title = title
        self.subtitleTag = subtitleTag
        self.valueText = valueText
        self.icon = icon
        self.iconTintWhenMuted = iconTintWhenMuted
        self.value = value
        self.tickCount = tickCount
        self.isEnabled = isEnabled
        self.onIconTap = onIconTap
        self.onChanged = onChanged
        self.onCommit = onCommit
    }

    var body: some View {
        let isDark = (colorScheme == .dark)
        let activeVal = min(max(local.isDragging ? local.dragValue : value, 0.0), 1.0)
        let h = CCStyle.sliderHeight

        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(isEnabled ? Color.primary : Color.secondary)

                if let tag = subtitleTag, !tag.isEmpty {
                    Text(tag)
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(Color.secondary)
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 1)
                        .background(Color.primary.opacity(0.08), in: Capsule())
                }

                Spacer(minLength: 4)

                Text(valueText)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(local.isDragging ? Color.accentColor : (iconTintWhenMuted ? Color.red : Color.secondary))
                    .lineLimit(1)
            }

            GeometryReader { geo in
                let totalW = max(h, geo.size.width)
                let fillW = h + (totalW - h) * CGFloat(activeVal)

                ZStack(alignment: .leading) {
                    // Recessed glass track
                    Capsule()
                        .fill(isDark ? Color.black.opacity(0.32) : Color.black.opacity(0.09))
                        .overlay(
                            Capsule()
                                .strokeBorder(isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.10), lineWidth: 0.6)
                        )

                    // Optional discrete step dots along track (BetterDisplay resolution slider style)
                    if tickCount > 1 {
                        HStack(spacing: 0) {
                            ForEach(0..<tickCount, id: \.self) { idx in
                                Circle()
                                    .fill(isDark ? Color.white.opacity(0.28) : Color.black.opacity(0.20))
                                    .frame(width: 3, height: 3)
                                if idx < tickCount - 1 {
                                    Spacer(minLength: 0)
                                }
                            }
                        }
                        .padding(.horizontal, h * 0.5)
                    }

                    // Active white Control Center fill bar
                    Capsule()
                        .fill(isEnabled
                              ? (isDark ? Color.white.opacity(0.92) : Color.white)
                              : Color.primary.opacity(0.18))
                        .frame(width: fillW, height: h)
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.black.opacity(isDark ? 0.0 : 0.085), lineWidth: 0.55)
                        )
                        .shadow(color: Color.black.opacity(isDark ? 0.25 : 0.10), radius: 2, x: 0, y: 0.5)
                        .overlay(alignment: .trailing) {
                            // Subtle macOS Control Center circular end knob ring
                            Circle()
                                .fill(Color.white)
                                .frame(width: h - 3, height: h - 3)
                                .overlay(
                                    Circle()
                                        .strokeBorder(Color.black.opacity(isDark ? 0.0 : 0.09), lineWidth: 0.5)
                                )
                                .shadow(color: Color.black.opacity(0.16), radius: 2.2, x: -0.5, y: 0)
                                .padding(.trailing, 1.5)
                                .opacity(isEnabled ? (local.isDragging || local.isHovering ? 1.0 : 0.85) : 0.0)
                        }

                    // Embedded left-side symbol (clickable when onIconTap is provided)
                    Group {
                        Image(systemName: icon)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(iconTintWhenMuted
                                             ? Color.red
                                             : (isEnabled ? Color.black.opacity(0.68) : Color.secondary))
                            .frame(width: h, height: h)
                    }
                    .contentShape(Circle())
                    .onTapGesture {
                        if isEnabled { onIconTap?() }
                    }
                }
                .contentShape(Capsule())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { gesture in
                            guard isEnabled else { return }
                            let raw = Double((gesture.location.x - h * 0.5) / max(1.0, totalW - h))
                            let clamped = min(max(raw, 0.0), 1.0)
                            let resolved: Double
                            if tickCount > 1 {
                                let stepIdx = (clamped * Double(tickCount - 1)).rounded()
                                resolved = stepIdx / Double(tickCount - 1)
                            } else {
                                resolved = clamped
                            }
                            local.isDragging = true
                            local.dragValue = resolved
                            onChanged(resolved)
                        }
                        .onEnded { gesture in
                            guard isEnabled else { return }
                            let raw = Double((gesture.location.x - h * 0.5) / max(1.0, totalW - h))
                            let clamped = min(max(raw, 0.0), 1.0)
                            let resolved: Double
                            if tickCount > 1 {
                                let stepIdx = (clamped * Double(tickCount - 1)).rounded()
                                resolved = stepIdx / Double(tickCount - 1)
                            } else {
                                resolved = clamped
                            }
                            local.isDragging = false
                            local.dragValue = resolved
                            onChanged(resolved)
                            onCommit?(resolved)
                        }
                )
                .onHover { hovering in
                    local.isHovering = hovering
                }
            }
            .frame(height: h)
        }
        .opacity(isEnabled ? 1.0 : 0.58)
    }
}

// MARK: - Control Center Quick Toggle Tile (2-Column Grid Style)

private final class CCTileHoverState: ObservableObject {
    @Published var isHovering: Bool = false
}

struct CCToggleTile: View {
    @Environment(\.colorScheme) private var colorScheme

    let icon: String
    let title: String
    let subtitle: String
    let isOn: Bool
    let activeColor: Color
    let action: () -> Void

    @StateObject private var hover = CCTileHoverState()

    var body: some View {
        let isDark = (colorScheme == .dark)
        Button(action: action) {
            HStack(spacing: 8) {
                ZStack {
                    Circle()
                        .fill(isOn ? activeColor : (isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.09)))
                        .frame(width: 26, height: 26)
                    Image(systemName: icon)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(isOn ? Color.white : Color.primary)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.primary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 9.5))
                        .foregroundStyle(isOn ? activeColor : Color.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.88)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6.5)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(isOn
                          ? activeColor.opacity(isDark ? 0.16 : 0.12)
                          : (hover.isHovering
                             ? Color.primary.opacity(0.08)
                             : (isDark ? Color.white.opacity(0.055) : Color.black.opacity(0.045))))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(
                        isOn ? activeColor.opacity(0.40) : Color.primary.opacity(0.08),
                        lineWidth: 0.75
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hover.isHovering = $0 }
    }
}

// MARK: - BetterDisplay Style Collapsible Menu Row

private final class CCRowHoverState: ObservableObject {
    @Published var isHovering: Bool = false
}

struct CCDisclosureRow<Content: View>: View {
    let icon: String
    let title: String
    let summary: String
    @Binding var isExpanded: Bool
    let content: Content

    @StateObject private var hover = CCRowHoverState()

    init(
        icon: String,
        title: String,
        summary: String,
        isExpanded: Binding<Bool>,
        @ViewBuilder content: () -> Content
    ) {
        self.icon = icon
        self.title = title
        self.summary = summary
        self._isExpanded = isExpanded
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: icon)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(isExpanded ? Color.accentColor : Color.secondary)
                        .frame(width: 16, alignment: .center)

                    Text(title)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color.primary)
                        .lineLimit(1)

                    Spacer(minLength: 6)

                    Text(summary)
                        .font(.system(size: 10.5))
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Image(systemName: "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Color.secondary.opacity(0.8))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6.5)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(hover.isHovering ? Color.primary.opacity(0.07) : Color.clear)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hover.isHovering = $0 }

            if isExpanded {
                content
                    .padding(.horizontal, 8)
                    .padding(.top, 4)
                    .padding(.bottom, 8)
            }
        }
    }
}

// MARK: - Subtle Micro Badge

struct CCMicroBadge: View {
    let text: String
    let tint: Color

    var body: some View {
        Text(text)
            .font(.system(size: 8.5, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 4.5)
            .padding(.vertical, 1)
            .background(tint.opacity(0.16), in: Capsule())
    }
}
