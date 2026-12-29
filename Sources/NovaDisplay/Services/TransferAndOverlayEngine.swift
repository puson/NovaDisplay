import AppKit
import CoreGraphics

/// Unified per-display Gamma Transfer Table + Click-Through Sub-Zero Dimming Overlay controller.
/// Coordinates Soft Dimming, Color Warmth (Night Eye-Care), Software Contrast, and XDR Gamma Upscaling
/// without fighting over CGSetDisplayTransferByTable.
@MainActor
public final class TransferAndOverlayEngine {
    public static let shared = TransferAndOverlayEngine()

    private struct BaselineRamp {
        let red: [CGGammaValue]
        let green: [CGGammaValue]
        let blue: [CGGammaValue]
    }

    public struct TransferParameters: Equatable {
        public var softDimming: Double = 0.0      // 0.0 ... 0.90
        public var warmth: Double = 0.0           // -1.0 (cool) ... 1.0 (warm)
        public var softwareContrast: Double = 0.5 // 0.0 ... 1.0 (0.5 = neutral)
        public var xdrBoostFactor: Double = 1.0   // 1.0 ... maxEDR

        public var isIdentity: Bool {
            abs(softDimming) < 0.005 &&
            abs(warmth) < 0.005 &&
            abs(softwareContrast - 0.5) < 0.005 &&
            xdrBoostFactor <= 1.005
        }
    }

    private var baselines: [CGDirectDisplayID: BaselineRamp] = [:]
    private var activeParams: [CGDirectDisplayID: TransferParameters] = [:]
    private var overlayWindows: [CGDirectDisplayID: NSWindow] = [:]
    public private(set) var isBlackoutActive: Bool = false

    private init() {}

    /// Forces 100% digital RGB(0,0,0) output via hardware DCP Gamma LUT on all active displays without dropping HDMI clock
    public func setBlackoutActive(_ active: Bool) {
        guard isBlackoutActive != active else {
            if active { reassertBlackoutLUT() }
            return
        }
        isBlackoutActive = active
        if active {
            reassertBlackoutLUT()
        } else {
            // Restore normal color sync settings first, then re-apply any custom dimming/warmth/XDR curves
            baselines.removeAll()
            CGDisplayRestoreColorSyncSettings()
            let snapshot = activeParams
            for (did, params) in snapshot where !params.isIdentity {
                apply(params, to: did)
            }
        }
    }

    public func reassertBlackoutLUT() {
        guard isBlackoutActive else { return }
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(16, &ids, &count) == .success, count > 0 else { return }
        var zeros = [CGGammaValue](repeating: 0.0, count: 256)
        for i in 0..<Int(count) {
            let did = ids[i]
            if CGDisplayVendorNumber(did) == 0xF0F0 { continue }
            _ = ensureBaseline(for: did)
            CGSetDisplayTransferByTable(did, 256, &zeros, &zeros, &zeros)
        }
    }

    public func parameters(for displayID: CGDirectDisplayID) -> TransferParameters {
        activeParams[displayID] ?? TransferParameters()
    }

    public func apply(_ params: TransferParameters, to displayID: CGDirectDisplayID) {
        activeParams[displayID] = params
        if isBlackoutActive { return }

        if params.isIdentity {
            removeOverlay(for: displayID)
            // If no other display has active non-identity transfer, restore cleanly via ColorSync
            if activeParams.values.allSatisfy({ $0.isIdentity }) {
                CGDisplayRestoreColorSyncSettings()
                baselines.removeAll()
            } else if let base = baselines[displayID] {
                var r = base.red
                var g = base.green
                var b = base.blue
                CGSetDisplayTransferByTable(displayID, UInt32(r.count), &r, &g, &b)
            }
            return
        }

        let base = ensureBaseline(for: displayID)
        let count = base.red.count
        guard count > 1 else { return }

        // Split ultra-dark dimming between Gamma (down to 0.28) and Click-Through Overlay (up to 0.78 alpha)
        // so dark grays preserve smooth gradients without severe 8-bit quantization banding.
        let clampedDim = min(max(params.softDimming, 0.0), 0.92)
        let gammaDimMultiplier: Double
        let overlayAlpha: CGFloat

        if clampedDim <= 0.50 {
            gammaDimMultiplier = 1.0 - clampedDim * 0.90 // down to 0.55
            overlayAlpha = 0.0
        } else {
            gammaDimMultiplier = 0.55 - (clampedDim - 0.50) * 0.55 // down to ~0.32
            let extra = (clampedDim - 0.50) / 0.42
            overlayAlpha = CGFloat(min(max(extra * 0.72, 0.0), 0.75))
        }

        // Warmth channel gains (-1.0 cool <-> +1.0 warm amber)
        let w = min(max(params.warmth, -1.0), 1.0)
        let rWarm: Double
        let gWarm: Double
        let bWarm: Double
        if w >= 0 {
            rWarm = 1.0
            gWarm = 1.0 - 0.22 * w
            bWarm = 1.0 - 0.58 * w
        } else {
            let cw = -w
            rWarm = 1.0 - 0.25 * cw
            gWarm = 1.0 - 0.06 * cw
            bWarm = 1.0
        }

        // XDR Boost multiplier (only effective > 1.0 when XDR EDR trigger window is active)
        let boost = max(1.0, params.xdrBoostFactor)

        // Contrast slope around midpoint 0.5 (0.5 -> 1.0 slope)
        let contrastSlope = 0.5 + min(max(params.softwareContrast, 0.0), 1.0) // 0.5 ... 1.5

        var outR = [CGGammaValue](repeating: 0, count: count)
        var outG = [CGGammaValue](repeating: 0, count: count)
        var outB = [CGGammaValue](repeating: 0, count: count)

        for i in 0..<count {
            let applyContrast = { (v: Float) -> Double in
                let d = Double(v)
                if abs(contrastSlope - 1.0) < 0.01 { return d }
                let shifted = (d - 0.5) * contrastSlope + 0.5
                return min(max(shifted, 0.0), 1.0)
            }

            let cr = applyContrast(base.red[i]) * gammaDimMultiplier * rWarm * boost
            let cg = applyContrast(base.green[i]) * gammaDimMultiplier * gWarm * boost
            let cb = applyContrast(base.blue[i]) * gammaDimMultiplier * bWarm * boost

            outR[i] = CGGammaValue(max(0.0, cr))
            outG[i] = CGGammaValue(max(0.0, cg))
            outB[i] = CGGammaValue(max(0.0, cb))
        }

        CGSetDisplayTransferByTable(displayID, UInt32(count), &outR, &outG, &outB)
        updateOverlay(for: displayID, alpha: overlayAlpha, warmth: w)
    }

    public func resetAll() {
        isBlackoutActive = false
        for (_, win) in overlayWindows {
            win.orderOut(nil)
            win.close()
        }
        overlayWindows.removeAll()
        activeParams.removeAll()
        baselines.removeAll()
        CGDisplayRestoreColorSyncSettings()
    }

    private func ensureBaseline(for displayID: CGDirectDisplayID) -> BaselineRamp {
        if let existing = baselines[displayID] {
            return existing
        }
        let capacity: UInt32 = 256
        var r = [CGGammaValue](repeating: 0, count: Int(capacity))
        var g = [CGGammaValue](repeating: 0, count: Int(capacity))
        var b = [CGGammaValue](repeating: 0, count: Int(capacity))
        var sampleCount: UInt32 = 0

        let err = CGGetDisplayTransferByTable(displayID, capacity, &r, &g, &b, &sampleCount)
        if err == .success && sampleCount > 1 {
            let n = Int(sampleCount)
            let ramp = BaselineRamp(
                red: Array(r.prefix(n)),
                green: Array(g.prefix(n)),
                blue: Array(b.prefix(n))
            )
            baselines[displayID] = ramp
            return ramp
        }

        // Linear fallback ramp
        let linear = (0..<256).map { CGGammaValue(Double($0) / 255.0) }
        let fallback = BaselineRamp(red: linear, green: linear, blue: linear)
        baselines[displayID] = fallback
        return fallback
    }

    private func updateOverlay(for displayID: CGDirectDisplayID, alpha: CGFloat, warmth: Double) {
        guard alpha > 0.01, let screen = Self.screen(for: displayID) else {
            removeOverlay(for: displayID)
            return
        }

        let window: NSWindow
        if let existing = overlayWindows[displayID] {
            window = existing
            window.setFrame(screen.frame, display: true)
        } else {
            let w = NSWindow(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            w.isReleasedWhenClosed = false
            w.ignoresMouseEvents = true
            w.isOpaque = false
            w.hasShadow = false
            w.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.maximumWindow)))
            w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
            overlayWindows[displayID] = w
            window = w
        }

        if warmth > 0.1 {
            let amberTint = CGFloat(min(warmth * 0.12, 0.12))
            window.backgroundColor = NSColor(calibratedRed: amberTint, green: amberTint * 0.45, blue: 0.0, alpha: alpha)
        } else {
            window.backgroundColor = NSColor(calibratedWhite: 0.0, alpha: alpha)
        }
        window.orderFrontRegardless()
    }

    private func removeOverlay(for displayID: CGDirectDisplayID) {
        if let win = overlayWindows.removeValue(forKey: displayID) {
            win.orderOut(nil)
            win.close()
        }
    }

    public static func screen(for displayID: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { screen in
            guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return false
            }
            return num.uint32Value == displayID
        }
    }
}
