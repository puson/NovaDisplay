import AppKit
import SwiftUI
import ScreenCaptureKit
import CoreMedia
import CoreVideo
import IOSurface
import QuartzCore

// MARK: - Stream Output Delegate (Zero-Copy IOSurface -> CALayer)

private final class PiPStreamOutputHandler: NSObject, SCStreamOutput, SCStreamDelegate {
    weak var targetLayer: CALayer?
    var onStreamStopped: ((String?) -> Void)?

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of outputType: SCStreamOutputType) {
        guard outputType == .screen,
              sampleBuffer.isValid,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let surfaceRef = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue() else {
            return
        }
        let surfaceObj = surfaceRef as AnyObject
        DispatchQueue.main.async { [weak self] in
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self?.targetLayer?.contents = surfaceObj
            CATransaction.commit()
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in
            self?.onStreamStopped?(error.localizedDescription)
        }
    }
}

// MARK: - PiP Session Model

@MainActor
public final class PiPSession: ObservableObject, Identifiable {
    public let id: String = UUID().uuidString
    public let title: String
    public let sourceDescription: String

    @Published public var flipHorizontal: Bool = false { didSet { applyTransforms() } }
    @Published public var flipVertical: Bool = false   { didSet { applyTransforms() } }
    @Published public var rotationDegrees: Int = 0     { didSet { applyTransforms() } } // 0, 90, 180, 270
    @Published public var cropPreset: PiPCropPreset = .full { didSet { applyTransforms() } }
    @Published public var opacity: Double = 1.0 {
        didSet { panel?.alphaValue = CGFloat(min(max(opacity, 0.20), 1.0)) }
    }
    @Published public var isClickThrough: Bool = false {
        didSet { panel?.ignoresMouseEvents = isClickThrough }
    }
    @Published public var targetFPS: Int = 30

    fileprivate var stream: SCStream?
    fileprivate var outputHandler: PiPStreamOutputHandler?
    fileprivate var panel: NSPanel?
    fileprivate let videoLayer = CALayer()
    private let captureQueue = DispatchQueue(label: "com.novadisplay.pip.capture", qos: .userInteractive)

    public init(title: String, sourceDescription: String) {
        self.title = title
        self.sourceDescription = sourceDescription
    }

    fileprivate func attach(panel: NSPanel, stream: SCStream, handler: PiPStreamOutputHandler) throws {
        self.panel = panel
        self.stream = stream
        self.outputHandler = handler
        handler.targetLayer = videoLayer
        try stream.addStreamOutput(handler, type: .screen, sampleHandlerQueue: captureQueue)
        applyTransforms()
    }

    public func setupVideoHostView() -> NSView {
        let container = PiPVideoContainerView(videoLayer: videoLayer)
        return container
    }

    public func applyTransforms() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        videoLayer.contentsRect = cropPreset.normalizedRect

        var transform = CATransform3DIdentity
        if flipHorizontal {
            transform = CATransform3DScale(transform, -1.0, 1.0, 1.0)
        }
        if flipVertical {
            transform = CATransform3DScale(transform, 1.0, -1.0, 1.0)
        }
        let rad = CGFloat(Double(rotationDegrees) * .pi / 180.0)
        if rotationDegrees != 0 {
            transform = CATransform3DRotate(transform, rad, 0, 0, 1)
        }
        videoLayer.transform = transform

        CATransaction.commit()
    }

    public func stop() {
        let activeStream = stream
        stream = nil
        Task {
            try? await activeStream?.stopCapture()
        }
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
    }
}

private final class PiPVideoContainerView: NSView {
    private let videoLayer: CALayer

    init(videoLayer: CALayer) {
        self.videoLayer = videoLayer
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        videoLayer.contentsGravity = .resizeAspect
        layer?.addSublayer(videoLayer)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.bounds = bounds
        videoLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.commit()
    }
}

// MARK: - PiP Stream Manager

@MainActor
public final class PiPStreamManager: ObservableObject {
    public static let shared = PiPStreamManager()

    public struct CaptureWindowCandidate: Identifiable, Hashable {
        public let id: CGWindowID
        public let title: String
        public let appName: String
        public let width: Int
        public let height: Int
    }

    @Published public private(set) var sessions: [PiPSession] = []
    @Published public private(set) var availableWindows: [CaptureWindowCandidate] = []
    @Published public private(set) var hasScreenCapturePermission: Bool = CGPreflightScreenCaptureAccess()
    @Published public var lastErrorMessage: String?

    private init() {}

    public func openScreenCaptureSystemSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    public func relaunchApplication() {
        let bundleURL = Bundle.main.bundleURL
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: bundleURL, configuration: config) { _, _ in
            DispatchQueue.main.async {
                NSApplication.shared.terminate(nil)
            }
        }
    }

    public func checkAndRequestPermission() async -> Bool {
        // Query ScreenCaptureKit live instead of relying on CGPreflightScreenCaptureAccess(),
        // which caches 'false' for the lifetime of an LSUIElement process until relaunch!
        do {
            _ = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            hasScreenCapturePermission = true
            lastErrorMessage = nil
            return true
        } catch {
            let requested = CGRequestScreenCaptureAccess()
            if !requested {
                openScreenCaptureSystemSettings()
            }
            hasScreenCapturePermission = false
            return false
        }
    }

    public func refreshAvailableWindows() async {
        // Always probe SCShareableContent directly so newly-granted TCC authorization is detected live
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            self.hasScreenCapturePermission = true
            let myPID = ProcessInfo.processInfo.processIdentifier
            let candidates: [CaptureWindowCandidate] = content.windows.compactMap { w in
                guard let app = w.owningApplication,
                      app.processID != myPID,
                      w.frame.width >= 160,
                      w.frame.height >= 100 else {
                    return nil
                }
                let rawTitle = (w.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let displayTitle = rawTitle.isEmpty ? app.applicationName : "\(app.applicationName) — \(rawTitle)"
                return CaptureWindowCandidate(
                    id: w.windowID,
                    title: displayTitle,
                    appName: app.applicationName,
                    width: Int(w.frame.width),
                    height: Int(w.frame.height)
                )
            }
            self.availableWindows = candidates
            self.lastErrorMessage = nil
        } catch {
            self.hasScreenCapturePermission = false
        }
    }

    public func startDisplayPiP(
        displayID: CGDirectDisplayID,
        displayName: String,
        flipHorizontal: Bool = false,
        flipVertical: Bool = false,
        rotation: Int = 0,
        fps: Int = 30
    ) async -> Bool {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            self.hasScreenCapturePermission = true
            guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) else {
                lastErrorMessage = "未找到目标显示器 (ID: \(displayID))"
                return false
            }

            // Exclude our own PiP windows so mirroring a screen onto itself doesn't create infinite hall-of-mirrors!
            let myPID = ProcessInfo.processInfo.processIdentifier
            let ownWindows = content.windows.filter { $0.owningApplication?.processID == myPID }
            let filter = SCContentFilter(display: scDisplay, excludingWindows: ownWindows)

            let config = SCStreamConfiguration()
            config.width = min(max(scDisplay.width * 2, 1280), 3840)
            config.height = min(max(scDisplay.height * 2, 720), 2160)
            config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(min(max(fps, 15), 60)))
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.showsCursor = true
            config.queueDepth = 3

            let session = PiPSession(
                title: "PiP • \(displayName)",
                sourceDescription: "屏幕 \(scDisplay.width)×\(scDisplay.height)"
            )
            session.flipHorizontal = flipHorizontal
            session.flipVertical = flipVertical
            session.rotationDegrees = rotation
            session.targetFPS = fps

            return try await launchSession(session, filter: filter, config: config, aspectWidth: CGFloat(scDisplay.width), aspectHeight: CGFloat(scDisplay.height))
        } catch {
            self.hasScreenCapturePermission = false
            lastErrorMessage = "需要「录屏与系统录音」权限（若刚在系统设置打开开关，请点击重启生效）"
            return false
        }
    }

    public func startWindowPiP(windowID: CGWindowID, flipHorizontal: Bool = false, fps: Int = 30) async -> Bool {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
            self.hasScreenCapturePermission = true
            guard let scWindow = content.windows.first(where: { $0.windowID == windowID }) else {
                lastErrorMessage = "目标窗口已关闭或不可捕获"
                return false
            }

            let filter = SCContentFilter(desktopIndependentWindow: scWindow)
            let w = max(Int(scWindow.frame.width), 320)
            let h = max(Int(scWindow.frame.height), 200)

            let config = SCStreamConfiguration()
            config.width = min(w * 2, 3840)
            config.height = min(h * 2, 2160)
            config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(min(max(fps, 15), 60)))
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.showsCursor = false
            config.queueDepth = 3

            let appName = scWindow.owningApplication?.applicationName ?? "窗口"
            let winTitle = scWindow.title ?? appName
            let session = PiPSession(
                title: "PiP • \(winTitle)",
                sourceDescription: "\(appName) (\(w)×\(h))"
            )
            session.flipHorizontal = flipHorizontal
            session.targetFPS = fps

            return try await launchSession(session, filter: filter, config: config, aspectWidth: CGFloat(w), aspectHeight: CGFloat(h))
        } catch {
            lastErrorMessage = "启动窗口画中画失败：\(error.localizedDescription)"
            return false
        }
    }

    private func launchSession(
        _ session: PiPSession,
        filter: SCContentFilter,
        config: SCStreamConfiguration,
        aspectWidth: CGFloat,
        aspectHeight: CGFloat
    ) async throws -> Bool {
        let handler = PiPStreamOutputHandler()
        let stream = SCStream(filter: filter, configuration: config, delegate: handler)

        let ratio = max(0.35, min(3.2, aspectWidth / max(1.0, aspectHeight)))
        let initialWidth: CGFloat = 480
        let initialHeight: CGFloat = max(240, initialWidth / ratio)

        let screenRect = NSScreen.main?.visibleFrame ?? CGRect(x: 100, y: 100, width: 1440, height: 900)
        let originX = screenRect.maxX - initialWidth - 28 - CGFloat(sessions.count * 24)
        let originY = screenRect.minY + 36 + CGFloat(sessions.count * 24)

        let panel = NSPanel(
            contentRect: CGRect(x: originX, y: originY, width: initialWidth, height: initialHeight),
            styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.title = session.title
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.backgroundColor = .black
        panel.hasShadow = true

        let rootView = PiPFloatingWindowContentView(session: session) { [weak self, weak session] in
            if let s = session {
                self?.stopSession(id: s.id)
            }
        }
        panel.contentView = NSHostingView(rootView: rootView)

        let sessionID = session.id
        handler.onStreamStopped = { [weak self] _ in
            self?.stopSession(id: sessionID)
        }

        try session.attach(panel: panel, stream: stream, handler: handler)
        try await stream.startCapture()

        panel.orderFrontRegardless()
        sessions.append(session)
        lastErrorMessage = nil
        return true
    }

    public func stopSession(id: String) {
        guard let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
        let removed = sessions.remove(at: idx)
        removed.stop()
    }

    public func disableAllClickThrough() {
        for s in sessions {
            s.isClickThrough = false
        }
    }

    public func stopAll() {
        for s in sessions {
            s.stop()
        }
        sessions.removeAll()
    }
}

// MARK: - Floating PiP Window Overlay UI

private final class PiPHoverState: ObservableObject {
    @Published var isHovering: Bool = false
}

private struct PiPFloatingWindowContentView: View {
    @ObservedObject var session: PiPSession
    let onClose: () -> Void
    @StateObject private var hoverState = PiPHoverState()

    var body: some View {
        ZStack(alignment: .bottom) {
            PiPVideoNSViewRepresentable(session: session)
                .ignoresSafeArea()

            if hoverState.isHovering && !session.isClickThrough {
                HStack(spacing: 10) {
                    Text(session.title)
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                        .foregroundStyle(.white.opacity(0.9))

                    Spacer(minLength: 6)

                    Button {
                        session.flipHorizontal.toggle()
                    } label: {
                        Image(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                            .foregroundStyle(session.flipHorizontal ? Color.cyan : .white)
                    }
                    .buttonStyle(.plain)
                    .help("水平镜像翻转（提词器模式）")

                    Button {
                        session.flipVertical.toggle()
                    } label: {
                        Image(systemName: "arrow.up.and.down.righttriangle.up.righttriangle.down")
                            .foregroundStyle(session.flipVertical ? Color.cyan : .white)
                    }
                    .buttonStyle(.plain)
                    .help("垂直翻转")

                    Button {
                        session.rotationDegrees = (session.rotationDegrees + 90) % 360
                    } label: {
                        Image(systemName: "rotate.right")
                            .foregroundStyle(session.rotationDegrees != 0 ? Color.cyan : .white)
                    }
                    .buttonStyle(.plain)
                    .help("旋转 90°")

                    Menu {
                        ForEach(PiPCropPreset.allCases) { crop in
                            Button {
                                session.cropPreset = crop
                            } label: {
                                HStack {
                                    Text(crop.rawValue)
                                    if session.cropPreset == crop {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "crop")
                            .foregroundStyle(session.cropPreset != .full ? Color.cyan : .white)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("画面局部裁剪")

                    Button {
                        session.isClickThrough = true
                    } label: {
                        Image(systemName: "hand.point.up.braille")
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .help("开启鼠标穿透（可在菜单栏画中画页恢复）")

                    Button(action: onClose) {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.white.opacity(0.85))
                    }
                    .buttonStyle(.plain)
                    .help("关闭此画中画")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(10)
                .transition(.opacity)
            }
        }
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.16)) {
                hoverState.isHovering = hovering
            }
        }
    }
}

private struct PiPVideoNSViewRepresentable: NSViewRepresentable {
    let session: PiPSession

    func makeNSView(context: Context) -> NSView {
        session.setupVideoHostView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
