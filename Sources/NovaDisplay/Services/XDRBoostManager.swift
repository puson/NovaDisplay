import AppKit
import Metal
import QuartzCore

/// Unlocks sustained high-nit EDR/XDR brightness on Apple Silicon Liquid Retina XDR & HDR displays.
/// Uses a 1×1 click-through CAMetalLayer EDR activator window to engage hardware mini-LED / HDR headroom,
/// paired with TransferAndOverlayEngine gamma upscaling.
@MainActor
public final class XDRBoostManager {
    public static let shared = XDRBoostManager()

    private final class EDRTriggerContext {
        let window: NSWindow
        let metalLayer: CAMetalLayer
        var boostFactor: Double

        init(window: NSWindow, metalLayer: CAMetalLayer, boostFactor: Double) {
            self.window = window
            self.metalLayer = metalLayer
            self.boostFactor = boostFactor
        }
    }

    private let device: MTLDevice? = MTLCreateSystemDefaultDevice()
    private lazy var commandQueue: MTLCommandQueue? = device?.makeCommandQueue()
    private var contexts: [CGDirectDisplayID: EDRTriggerContext] = [:]
    private var keepAliveTimer: Timer?

    private init() {}

    public func isBoostEnabled(for displayID: CGDirectDisplayID) -> Bool {
        contexts[displayID] != nil
    }

    public func boostFactor(for displayID: CGDirectDisplayID) -> Double {
        contexts[displayID]?.boostFactor ?? 1.0
    }

    public func setXDRBoost(enabled: Bool, factor: Double, for displayID: CGDirectDisplayID) {
        guard enabled, factor > 1.01, let screen = TransferAndOverlayEngine.screen(for: displayID) else {
            disableXDRBoost(for: displayID)
            return
        }

        let maxEDR = max(1.5, Double(screen.maximumPotentialExtendedDynamicRangeColorComponentValue))
        let clampedFactor = min(max(factor, 1.0), maxEDR)

        if let existing = contexts[displayID] {
            existing.boostFactor = clampedFactor
            repositionTriggerWindow(existing.window, on: screen)
            renderEDRFrame(on: existing.metalLayer, headroom: clampedFactor)
        } else if let ctx = createTriggerContext(for: screen, factor: clampedFactor) {
            contexts[displayID] = ctx
            renderEDRFrame(on: ctx.metalLayer, headroom: clampedFactor)
        }

        var params = TransferAndOverlayEngine.shared.parameters(for: displayID)
        params.xdrBoostFactor = clampedFactor
        TransferAndOverlayEngine.shared.apply(params, to: displayID)

        ensureTimerState()
    }

    public func disableXDRBoost(for displayID: CGDirectDisplayID) {
        if let ctx = contexts.removeValue(forKey: displayID) {
            ctx.window.orderOut(nil)
            ctx.window.close()
        }
        var params = TransferAndOverlayEngine.shared.parameters(for: displayID)
        if params.xdrBoostFactor > 1.0 {
            params.xdrBoostFactor = 1.0
            TransferAndOverlayEngine.shared.apply(params, to: displayID)
        }
        ensureTimerState()
    }

    public func disableAll() {
        let ids = Array(contexts.keys)
        for id in ids {
            disableXDRBoost(for: id)
        }
        keepAliveTimer?.invalidate()
        keepAliveTimer = nil
    }

    private func createTriggerContext(for screen: NSScreen, factor: Double) -> EDRTriggerContext? {
        guard let device = device else { return nil }

        // Place 1x1 pixel window at top-left corner of target screen (tucked in rounded bezel/menubar corner)
        let origin = CGPoint(x: screen.frame.minX, y: screen.frame.maxY - 1.0)
        let rect = CGRect(origin: origin, size: CGSize(width: 1.0, height: 1.0))

        let window = NSWindow(
            contentRect: rect,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.level = .statusBar
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]

        let contentView = NSView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        contentView.wantsLayer = true

        let metalLayer = CAMetalLayer()
        metalLayer.device = device
        metalLayer.pixelFormat = .rgba16Float
        metalLayer.wantsExtendedDynamicRangeContent = true
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
        metalLayer.isOpaque = false
        metalLayer.drawableSize = CGSize(width: 2, height: 2)
        metalLayer.frame = contentView.bounds

        contentView.layer = metalLayer
        window.contentView = contentView
        window.orderFrontRegardless()

        return EDRTriggerContext(window: window, metalLayer: metalLayer, boostFactor: factor)
    }

    private func repositionTriggerWindow(_ window: NSWindow, on screen: NSScreen) {
        let origin = CGPoint(x: screen.frame.minX, y: screen.frame.maxY - 1.0)
        window.setFrame(CGRect(origin: origin, size: CGSize(width: 1.0, height: 1.0)), display: false)
    }

    private func renderEDRFrame(on layer: CAMetalLayer, headroom: Double) {
        guard let queue = commandQueue,
              let drawable = layer.nextDrawable(),
              let cmdBuf = queue.makeCommandBuffer() else {
            return
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        // Output peak linear HDR luminance above 1.0 so WindowServer unlocks XDR backlight headroom
        let peak = max(2.0, headroom * 1.6)
        pass.colorAttachments[0].clearColor = MTLClearColor(red: peak, green: peak, blue: peak, alpha: 0.02)

        if let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: pass) {
            encoder.endEncoding()
        }
        cmdBuf.present(drawable)
        cmdBuf.commit()
    }

    private func ensureTimerState() {
        if contexts.isEmpty {
            keepAliveTimer?.invalidate()
            keepAliveTimer = nil
        } else if keepAliveTimer == nil {
            keepAliveTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.tickEDRRefresh()
                }
            }
        }
    }

    private func tickEDRRefresh() {
        for (displayID, ctx) in contexts {
            if let screen = TransferAndOverlayEngine.screen(for: displayID) {
                repositionTriggerWindow(ctx.window, on: screen)
                renderEDRFrame(on: ctx.metalLayer, headroom: ctx.boostFactor)
                var params = TransferAndOverlayEngine.shared.parameters(for: displayID)
                if abs(params.xdrBoostFactor - ctx.boostFactor) > 0.01 {
                    params.xdrBoostFactor = ctx.boostFactor
                    TransferAndOverlayEngine.shared.apply(params, to: displayID)
                }
            }
        }
    }
}
