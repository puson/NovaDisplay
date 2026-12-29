import AppKit
import Combine

enum MenuBarIconStyle: String, CaseIterable, Identifiable {
    case sparkle  = "sparkle"
    case contrast = "contrast"
    case apple    = "apple"
    case minimal  = "minimal"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .sparkle:  return "星芒"
        case .contrast: return "分屏"
        case .apple:    return "苹果"
        case .minimal:  return "极简"
        }
    }
}

@MainActor
final class StatusBarIconManager: ObservableObject {
    static let shared = StatusBarIconManager()

    private let defaultsKey = "nd.menuBarIconStyle"

    @Published var style: MenuBarIconStyle {
        didSet {
            UserDefaults.standard.set(style.rawValue, forKey: defaultsKey)
            onStyleChanged?(makeStatusBarTemplateImage())
        }
    }

    var onStyleChanged: ((NSImage) -> Void)?

    private init() {
        let saved = UserDefaults.standard.string(forKey: defaultsKey) ?? ""
        if saved == "sun" {
            self.style = .apple
        } else {
            self.style = MenuBarIconStyle(rawValue: saved) ?? .sparkle
        }
    }

    func makeStatusBarTemplateImage() -> NSImage {
        Self.renderIcon(style: style, asTemplate: true)
    }

    static func renderIcon(style: MenuBarIconStyle, asTemplate: Bool = true) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let img = NSImage(size: size, flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)

            let ink = NSColor.black
            ink.setStroke()
            ink.setFill()

            // Crisp Studio Display outer bezel (1.45pt stroke matches Apple native menu bar icons)
            let screenRect = CGRect(x: 1.75, y: 4.75, width: 14.5, height: 10.25)
            let screenPath = NSBezierPath(roundedRect: screenRect, xRadius: 2.25, yRadius: 2.25)
            screenPath.lineWidth = 1.45
            screenPath.stroke()

            // Sculpted Studio Display tapered stand neck + rounded foot pill
            let neck = NSBezierPath()
            neck.move(to: CGPoint(x: 8.15, y: 4.75))
            neck.line(to: CGPoint(x: 9.85, y: 4.75))
            neck.line(to: CGPoint(x: 10.25, y: 2.35))
            neck.line(to: CGPoint(x: 7.75, y: 2.35))
            neck.close()
            neck.fill()

            let basePath = NSBezierPath()
            basePath.move(to: CGPoint(x: 5.75, y: 2.25))
            basePath.line(to: CGPoint(x: 12.25, y: 2.25))
            basePath.lineWidth = 1.4
            basePath.lineCapStyle = .round
            basePath.stroke()

            switch style {
            case .sparkle:
                // Concave curved 4-point Nova luminance star + companion micro-star
                drawCurvedStar(in: ctx, cx: 8.55, cy: 9.85, radius: 3.15, waist: 0.42)
                ctx.fillEllipse(in: CGRect(x: 11.85, y: 11.55, width: 1.25, height: 1.25))

            case .contrast:
                // BetterDisplay-inspired diagonal luminous screen split + micro star
                let inner = CGRect(x: 3.4, y: 6.4, width: 11.2, height: 6.95)
                let clipP = CGPath(roundedRect: inner, cornerWidth: 1.0, cornerHeight: 1.0, transform: nil)
                ctx.saveGState()
                ctx.addPath(clipP)
                ctx.clip()

                let tri = CGMutablePath()
                tri.move(to: CGPoint(x: inner.minX, y: inner.minY))
                tri.addLine(to: CGPoint(x: inner.minX, y: inner.maxY))
                tri.addLine(to: CGPoint(x: inner.minX + inner.width * 0.62, y: inner.maxY))
                tri.addLine(to: CGPoint(x: inner.minX + inner.width * 0.34, y: inner.minY))
                tri.closeSubpath()
                ctx.addPath(tri)
                ctx.fillPath()
                ctx.restoreGState()

                drawCurvedStar(in: ctx, cx: 11.55, cy: 9.75, radius: 2.1, waist: 0.34)

            case .apple:
                // Apple Studio Display with pixel-calibrated optically centered Apple Logo
                let cfg = NSImage.SymbolConfiguration(pointSize: 5.8, weight: .medium)
                    .applying(NSImage.SymbolConfiguration(paletteColors: [.black]))
                if let appleSym = NSImage(systemSymbolName: "apple.logo", accessibilityDescription: nil)?
                    .withSymbolConfiguration(cfg) {
                    let symSize = appleSym.size
                    let drawRect = CGRect(
                        x: 9.0 - symSize.width * 0.5 + 0.60,
                        y: 9.88 - symSize.height * 0.5 + 0.25,
                        width: symSize.width,
                        height: symSize.height
                    )
                    appleSym.draw(in: drawRect)
                }

            case .minimal:
                // Ultra-clean Studio Display with subtle Control Center luminance bar inside
                let barRect = CGRect(x: 5.0, y: 9.1, width: 8.0, height: 1.55)
                NSBezierPath(roundedRect: barRect, xRadius: 0.78, yRadius: 0.78).fill()
            }

            return true
        }
        img.isTemplate = asTemplate
        return img
    }

    private static func drawCurvedStar(in ctx: CGContext, cx: CGFloat, cy: CGFloat, radius r: CGFloat, waist c: CGFloat) {
        let p = CGMutablePath()
        p.move(to: CGPoint(x: cx, y: cy + r))
        p.addQuadCurve(to: CGPoint(x: cx + r, y: cy), control: CGPoint(x: cx + c, y: cy + c))
        p.addQuadCurve(to: CGPoint(x: cx, y: cy - r), control: CGPoint(x: cx + c, y: cy - c))
        p.addQuadCurve(to: CGPoint(x: cx - r, y: cy), control: CGPoint(x: cx - c, y: cy - c))
        p.addQuadCurve(to: CGPoint(x: cx, y: cy + r), control: CGPoint(x: cx - c, y: cy + c))
        p.closeSubpath()
        ctx.addPath(p)
        ctx.fillPath()
    }
}
