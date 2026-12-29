import AppKit
import SwiftUI
import CNovaDisplayBridge

private final class ControlCenterFloatingPanel: NSPanel {
    var onEscapePressed: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onEscapePressed?()
    }
}

private final class PanelHostingView<Content: View>: NSHostingView<Content> {
    var onIntrinsicHeightChanged: ((CGFloat) -> Void)?
    private var pendingHeightNotify = false

    override var isOpaque: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        wantsLayer = true
        layer?.backgroundColor = .clear
    }

    override func invalidateIntrinsicContentSize() {
        super.invalidateIntrinsicContentSize()
        guard !pendingHeightNotify else { return }
        pendingHeightNotify = true
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.pendingHeightNotify = false
            let h = self.fittingSize.height
            if h > 0 {
                self.onIntrinsicHeightChanged?(h)
            }
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let cardY = isFlipped ? CCStyle.shadowPadTop : CCStyle.shadowPadBottom
        let cardRect = CGRect(
            x: CCStyle.shadowPadHorizontal,
            y: cardY,
            width: max(0, bounds.width - CCStyle.shadowPadHorizontal * 2),
            height: max(0, bounds.height - CCStyle.shadowPadTop - CCStyle.shadowPadBottom)
        )
        guard cardRect.contains(point) else { return nil }
        return super.hitTest(point)
    }
}

@MainActor
final class NovaAppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var panel: ControlCenterFloatingPanel?
    private var hostingView: PanelHostingView<MenuBarRootView>?
    private let panelMetrics = MenuBarPanelMetrics()
    private var globalClickMonitor: Any?
    private var localClickMonitor: Any?
    private var resignKeyObserver: NSObjectProtocol?
    private var lastAnchorTopY: CGFloat = 0
    private var lastAnchorOriginX: CGFloat = 0
    private var sigIntSource: DispatchSourceSignal?
    private var sigTermSource: DispatchSourceSignal?

    private var totalPanelWidth: CGFloat {
        CCStyle.popoverWidth + CCStyle.shadowPadHorizontal * 2
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        setupSignalCleanupHandlers()

        // Boot core services
        _ = DisplayManager.shared
        _ = LayoutProtectionManager.shared
        _ = LoginItemManager.shared
        HotkeyAndOSDManager.shared.start()
        SmoothScrollManager.shared.start()
        SleepGuardManager.shared.start()
        IPCServer.shared.start()

        setupMenuBarStatusItem()

        // Start silently in the menu bar when launched automatically at macOS login; pop open on manual launch
        let launchedAsLoginItem: Bool = {
            if CommandLine.arguments.contains("--background") { return true }
            guard let ev = NSAppleEventManager.shared().currentAppleEvent else { return false }
            return ev.eventID == kAEOpenApplication &&
                ev.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        }()

        if !launchedAsLoginItem {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.showControlPanel()
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showControlPanel()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        performSafeCleanup()
    }

    private func performSafeCleanup() {
        removeDismissMonitors()
        SleepGuardManager.shared.shutdown()
        IPCServer.shared.stop()
        NDShutdownVirtualAudioBridge()
        NDStopAllSoftwareAudioVolumes()
        PiPStreamManager.shared.stopAll()
        XDRBoostManager.shared.disableAll()
        VirtualScreenManager.shared.removeAll()
        TransferAndOverlayEngine.shared.resetAll()
    }

    private func setupMenuBarStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = StatusBarIconManager.shared.makeStatusBarTemplateImage()
            button.action = #selector(togglePopover(_:))
            button.target = self
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        StatusBarIconManager.shared.onStyleChanged = { [weak item] newImage in
            item?.button?.image = newImage
        }
        statusItem = item
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        if let p = panel, p.isVisible {
            hideControlPanel()
        } else {
            showControlPanel()
        }
    }

    private func resolveTargetScreen() -> NSScreen {
        if let btnWin = statusItem?.button?.window, let s = btnWin.screen {
            return s
        }
        if let did = DisplayManager.shared.activeCursorDisplayID(),
           let s = TransferAndOverlayEngine.screen(for: did) {
            return s
        }
        return NSScreen.main ?? NSScreen.screens[0]
    }

    private func ensurePanelCreated() -> (ControlCenterFloatingPanel, PanelHostingView<MenuBarRootView>) {
        if let existingPanel = panel, let existingHosting = hostingView {
            return (existingPanel, existingHosting)
        }

        let rootView = MenuBarRootView(metrics: panelMetrics) { [weak self] exactTotalHeight in
            self?.applyPanelHeight(exactTotalHeight)
        }
        let hosting = PanelHostingView(rootView: rootView)
        hosting.sizingOptions = [.intrinsicContentSize]
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = .clear
        hosting.onIntrinsicHeightChanged = { [weak self] newTotalHeight in
            self?.applyPanelHeight(newTotalHeight)
        }

        let fit = hosting.fittingSize
        let initialSize = CGSize(
            width: totalPanelWidth,
            height: max(220, fit.height > 0 ? fit.height : 520)
        )
        hosting.frame = CGRect(origin: .zero, size: initialSize)
        hosting.autoresizingMask = [.width, .height]

        let p = ControlCenterFloatingPanel(
            contentRect: CGRect(origin: .zero, size: initialSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isReleasedWhenClosed = false
        p.isOpaque = false
        p.backgroundColor = .clear
        // Disable WindowServer rectangular backing shadow; MenuBarRootView draws its own pure outer continuous-squircle shadow
        p.hasShadow = false
        p.level = .popUpMenu
        p.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle, .fullScreenAuxiliary]
        p.onEscapePressed = { [weak self] in
            self?.hideControlPanel()
        }
        p.contentView = hosting

        panel = p
        hostingView = hosting
        return (p, hosting)
    }

    private func computeAnchorFrame(forTotalHeight rawTotalH: CGFloat, on targetScreen: NSScreen) -> (frame: CGRect, topY: CGFloat, originX: CGFloat) {
        let panelW = totalPanelWidth
        let maxTotalH = max(320, targetScreen.visibleFrame.height - 12 + CCStyle.shadowPadBottom)
        let clampedH = min(max(rawTotalH, 180), maxTotalH)

        let topBarBottomY: CGFloat
        let idealCenterX: CGFloat
        if let btn = statusItem?.button, let btnWin = btn.window, btnWin.frame.width > 0 {
            let btnRect = btnWin.frame
            topBarBottomY = min(btnRect.minY, targetScreen.visibleFrame.maxY)
            idealCenterX = btnRect.midX
        } else {
            topBarBottomY = min(targetScreen.visibleFrame.maxY, targetScreen.frame.maxY - 28)
            idealCenterX = targetScreen.frame.maxX - CCStyle.popoverWidth * 0.5 - 12
        }

        // Keep visual card at least 10pt inside horizontal screen edges
        let minPanelX = targetScreen.frame.minX + 10 - CCStyle.shadowPadHorizontal
        let maxPanelX = targetScreen.frame.maxX - 10 - CCStyle.popoverWidth - CCStyle.shadowPadHorizontal
        let originX = min(max(idealCenterX - panelW * 0.5, minPanelX), maxPanelX)

        // Panel top sits flush with menu bar bottom; CCStyle.shadowPadTop (8pt) creates the floating Control Center gap
        let topAnchorY = topBarBottomY
        let frame = CGRect(x: originX, y: topAnchorY - clampedH, width: panelW, height: clampedH)
        return (frame, topAnchorY, originX)
    }

    private func applyPanelHeight(_ desiredTotalHeight: CGFloat) {
        guard let p = panel else { return }
        let targetScreen = p.screen ?? resolveTargetScreen()
        let maxTotalH = max(320, targetScreen.visibleFrame.height - 12 + CCStyle.shadowPadBottom)
        let clampedH = min(max(desiredTotalHeight, 180), maxTotalH)
        guard abs(clampedH - p.frame.height) > 0.5 || abs(p.frame.width - totalPanelWidth) > 0.5 else { return }

        let topY = lastAnchorTopY > 0 ? lastAnchorTopY : p.frame.maxY
        let originX = lastAnchorOriginX != 0 ? lastAnchorOriginX : p.frame.minX
        let nextFrame = CGRect(x: originX, y: topY - clampedH, width: totalPanelWidth, height: clampedH)
        p.setFrame(nextFrame, display: true, animate: false)
    }

    private func visibleCardScreenRect(for p: NSPanel) -> CGRect {
        CGRect(
            x: p.frame.minX + CCStyle.shadowPadHorizontal,
            y: p.frame.minY + CCStyle.shadowPadBottom,
            width: max(0, p.frame.width - CCStyle.shadowPadHorizontal * 2),
            height: max(0, p.frame.height - CCStyle.shadowPadTop - CCStyle.shadowPadBottom)
        )
    }

    func showControlPanel() {
        DisplayManager.shared.refreshDisplays(readInitialDDC: true)
        LoginItemManager.shared.refreshStatus()
        SmoothScrollManager.shared.refreshActiveDisplayHz()

        let targetScreen = resolveTargetScreen()
        let newMaxScroll = max(260, min(targetScreen.visibleFrame.height - 116, 620))
        if abs(panelMetrics.maxScrollHeight - newMaxScroll) > 1.0 {
            panelMetrics.maxScrollHeight = newMaxScroll
        }

        let (p, hosting) = ensurePanelCreated()
        hosting.layoutSubtreeIfNeeded()
        let fitH = hosting.fittingSize.height
        let resolvedTotalH = fitH > 100 ? fitH : p.frame.height

        let anchor = computeAnchorFrame(forTotalHeight: resolvedTotalH, on: targetScreen)
        lastAnchorTopY = anchor.topY
        lastAnchorOriginX = anchor.originX
        p.setFrame(anchor.frame, display: true)
        p.alphaValue = 0.0
        p.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        // One immediate post-order layout check in case SwiftUI resolved environment metrics upon window attachment
        let postAttachH = hosting.fittingSize.height
        if postAttachH > 100 && abs(postAttachH - p.frame.height) > 1.0 {
            applyPanelHeight(postAttachH)
        }

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            p.animator().alphaValue = 1.0
        }

        installDismissMonitors()
    }

    func hideControlPanel() {
        removeDismissMonitors()
        guard let p = panel, p.isVisible else { return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.10
            p.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                self?.panel?.orderOut(nil)
                self?.panel?.alphaValue = 1.0
            }
        })
    }

    private func installDismissMonitors() {
        removeDismissMonitors()
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self, let p = self.panel, p.isVisible else { return }
                let loc = NSEvent.mouseLocation
                if self.visibleCardScreenRect(for: p).contains(loc) { return }
                if let btnWin = self.statusItem?.button?.window, btnWin.frame.contains(loc) { return }
                self.hideControlPanel()
            }
        }
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self = self, let p = self.panel, p.isVisible else { return event }
            let loc = NSEvent.mouseLocation
            if !self.visibleCardScreenRect(for: p).contains(loc) {
                if let btnWin = self.statusItem?.button?.window, btnWin.frame.contains(loc) {
                    return event
                }
                self.hideControlPanel()
            }
            return event
        }
        resignKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self, let p = self.panel, p.isVisible else { return }
                let loc = NSEvent.mouseLocation
                if let btnWin = self.statusItem?.button?.window, btnWin.frame.contains(loc) { return }
                self.hideControlPanel()
            }
        }
    }

    private func removeDismissMonitors() {
        if let mon = globalClickMonitor {
            NSEvent.removeMonitor(mon)
            globalClickMonitor = nil
        }
        if let local = localClickMonitor {
            NSEvent.removeMonitor(local)
            localClickMonitor = nil
        }
        if let obs = resignKeyObserver {
            NotificationCenter.default.removeObserver(obs)
            resignKeyObserver = nil
        }
    }

    private func setupSignalCleanupHandlers() {
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)

        let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intSrc.setEventHandler { [weak self] in
            self?.performSafeCleanup()
            exit(0)
        }
        intSrc.resume()
        sigIntSource = intSrc

        let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSrc.setEventHandler { [weak self] in
            self?.performSafeCleanup()
            exit(0)
        }
        termSrc.resume()
        sigTermSource = termSrc
    }
}

@main
struct NovaDisplayEntry {
    static func main() {
        let app = NSApplication.shared
        let delegate = NovaAppDelegate()
        app.delegate = delegate
        app.run()
    }
}
