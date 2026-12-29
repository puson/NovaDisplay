import AppKit
import SwiftUI
import Carbon
import CNovaDisplayBridge

@MainActor
public final class HotkeyAndOSDManager: ObservableObject {
    public static let shared = HotkeyAndOSDManager()

    @Published public var interceptMediaKeysOnExternal: Bool = true {
        didSet {
            UserDefaults.standard.set(interceptMediaKeysOnExternal, forKey: "NovaDisplay.InterceptMediaKeys")
            Self.interceptMediaKeysEnabled = interceptMediaKeysOnExternal
            updateMediaKeyTap()
        }
    }
    @Published public private(set) var isAccessibilityTrusted: Bool = AXIsProcessTrusted()

    nonisolated(unsafe) fileprivate static var activeTapPort: CFMachPort? = nil
    nonisolated(unsafe) fileprivate static var interceptMediaKeysEnabled: Bool = true
    nonisolated(unsafe) fileprivate static var canSwallowEvents: Bool = false
    nonisolated(unsafe) fileprivate static var swallowExternalVolumeEvents: Bool = false
    nonisolated(unsafe) fileprivate static var swallowExternalBrightnessEvents: Bool = false

    private var appNapActivity: NSObjectProtocol?
    private var hotKeyRefs: [EventHotKeyRef] = []
    private var eventHandlerRef: EventHandlerRef?

    private var tapThread: Thread?
    private nonisolated(unsafe) var tapRunLoop: CFRunLoop?
    private var mediaEventTap: CFMachPort?
    private var mediaRunLoopSource: CFRunLoopSource?
    private var mediaTapIsFiltering: Bool = false
    private var watchdogTimer: Timer?

    // Top-Right Native macOS Tahoe Liquid Glass OSD Pill HUD state
    private var osdWindow: NSPanel?
    private var osdHideWorkItem: DispatchWorkItem?
    @Published fileprivate var osdUsesNativeGlass: Bool = false
    @Published fileprivate var osdIsStatusTextMode: Bool = false
    @Published fileprivate var osdIsVolumeKind: Bool = false
    @Published fileprivate var osdStatusText: String = ""
    @Published fileprivate var osdIcon: String = "speaker.wave.2.fill"
    @Published fileprivate var osdFilledSegments: Int = 10

    private init() {
        if UserDefaults.standard.object(forKey: "NovaDisplay.InterceptMediaKeys") != nil {
            interceptMediaKeysOnExternal = UserDefaults.standard.bool(forKey: "NovaDisplay.InterceptMediaKeys")
        }
        Self.interceptMediaKeysEnabled = interceptMediaKeysOnExternal
    }

    public func start() {
        setSleepSuspended(false)
        ensureTapRunLoopThread()
        registerCarbonHotkeys()
        updateMediaKeyTap()
        startSelfHealingWatchdog()

        // Prompt for Accessibility if media-key interception is enabled and neither AX nor ListenEvent is authorized yet
        if interceptMediaKeysOnExternal && !AXIsProcessTrusted() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                self?.refreshAccessibilityStatus(prompt: true)
            }
        }
    }

    public func setSleepSuspended(_ suspended: Bool) {
        if suspended {
            if let act = appNapActivity {
                ProcessInfo.processInfo.endActivity(act)
                appNapActivity = nil
            }
        } else if appNapActivity == nil {
            appNapActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep],
                reason: "NovaDisplay real-time media key & audio volume controller"
            )
        }
    }

    public func refreshAccessibilityStatus(prompt: Bool = false) {
        if prompt {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            isAccessibilityTrusted = AXIsProcessTrustedWithOptions(options)
        } else {
            isAccessibilityTrusted = AXIsProcessTrusted()
        }
        updateSwallowFlag()
        SmoothScrollManager.shared.notifyAccessibilityChanged()
        if isAccessibilityTrusted != mediaTapIsFiltering {
            updateMediaKeyTap()
        }
    }

    public func updateSwallowFlag(with explicitDisplays: [ManagedDisplayState]? = nil) {
        let list = explicitDisplays ?? DisplayManager.shared.displays
        Self.interceptMediaKeysEnabled = interceptMediaKeysOnExternal
        let canFilter = isAccessibilityTrusted && mediaTapIsFiltering && interceptMediaKeysOnExternal
        Self.canSwallowEvents = canFilter

        let hasDefaultExternalAudio = list.contains { disp in
            !disp.isBuiltin && !disp.isVirtual && disp.supportsVolumeControl && NDIsDisplayDefaultAudioOutput(disp.displayID)
        }
        Self.swallowExternalVolumeEvents = canFilter && hasDefaultExternalAudio

        let mouseLoc = NSEvent.mouseLocation
        var cursorScreenID: CGDirectDisplayID? = list.first?.displayID
        for screen in NSScreen.screens where screen.frame.contains(mouseLoc) {
            if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                cursorScreenID = num.uint32Value
                break
            }
        }

        if let curID = cursorScreenID,
           let disp = list.first(where: { $0.displayID == curID }),
           !disp.isBuiltin {
            Self.swallowExternalBrightnessEvents = interceptMediaKeysOnExternal
        } else {
            Self.swallowExternalBrightnessEvents = false
        }
    }

    public func handleAudioOutputDeviceChanged() {
        updateSwallowFlag()
        if !NDIsExternalDisplayDefaultAudioOutput(), osdIsVolumeKind {
            osdHideWorkItem?.cancel()
            osdWindow?.orderOut(nil)
        }
    }

    private func ensureTapRunLoopThread() {
        guard tapThread == nil else { return }
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            let rl = CFRunLoopGetCurrent()
            self?.tapRunLoop = rl
            // Attach a dummy port so CFRunLoopRun never exits when idle
            let keepAlivePort = NSMachPort()
            RunLoop.current.add(keepAlivePort, forMode: .common)
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "com.novadisplay.mediakey.tap"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        tapThread = thread
    }

    private func startSelfHealingWatchdog() {
        guard watchdogTimer == nil else { return }
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.verifyAndHealEventTap()
            }
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updateMediaKeyTap()
            }
        }
    }

    private func isTapEnabledInWindowServer() -> Bool {
        let myPID = getpid()
        var count: UInt32 = 0
        guard CGGetEventTapList(0, nil, &count) == .success, count > 0 else { return false }
        var list = [CGEventTapInformation](repeating: CGEventTapInformation(), count: Int(count) + 4)
        guard CGGetEventTapList(UInt32(list.count), &list, &count) == .success else { return false }
        for i in 0..<Int(count) where list[i].tappingProcess == myPID && (list[i].eventsOfInterest & (1 << 14)) != 0 {
            if list[i].enabled {
                return true
            }
        }
        return false
    }

    private func verifyAndHealEventTap() {
        let nowTrusted = AXIsProcessTrusted()
        if nowTrusted != isAccessibilityTrusted {
            isAccessibilityTrusted = nowTrusted
            updateMediaKeyTap()
            return
        }

        updateSwallowFlag()
        guard interceptMediaKeysOnExternal else { return }
        // Only attempt WindowServer tap healing when we actually hold AX or ListenEvent permission
        guard nowTrusted || CGPreflightListenEventAccess() else { return }

        if let tap = mediaEventTap {
            if !CFMachPortIsValid(tap) {
                updateMediaKeyTap()
            } else if !CGEvent.tapIsEnabled(tap: tap) || !isTapEnabledInWindowServer() {
                CGEvent.tapEnable(tap: tap, enable: true)
                if !isTapEnabledInWindowServer() {
                    updateMediaKeyTap()
                }
            }
        } else {
            updateMediaKeyTap()
        }
    }

    // MARK: - Carbon Global Hotkeys (Works Out-of-the-Box Without TCC!)

    private func registerCarbonHotkeys() {
        guard eventHandlerRef == nil else { return }

        var eventSpec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let callback: EventHandlerUPP = { _, event, _ -> OSStatus in
            guard let event = event else { return noErr }
            var hkID = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hkID
            )
            if status == noErr {
                let idVal = hkID.id
                DispatchQueue.main.async {
                    HotkeyAndOSDManager.shared.handleCarbonHotKey(id: idVal)
                }
            }
            return noErr
        }

        InstallEventHandler(GetEventDispatcherTarget(), callback, 1, &eventSpec, nil, &eventHandlerRef)

        let mods = UInt32(controlKey | optionKey | cmdKey)
        // 1: ⌃⌥⌘R -> Emergency Safety Reset
        registerHotKey(id: 1, keyCode: UInt32(kVK_ANSI_R), modifiers: mods)
        // 2: ⌃⌥⌘Up -> Brightness Up
        registerHotKey(id: 2, keyCode: UInt32(kVK_UpArrow), modifiers: mods)
        // 3: ⌃⌥⌘Down -> Brightness Down
        registerHotKey(id: 3, keyCode: UInt32(kVK_DownArrow), modifiers: mods)
        // 4: ⌃⌥⌘X -> Toggle XDR Peak Boost
        registerHotKey(id: 4, keyCode: UInt32(kVK_ANSI_X), modifiers: mods)
        // 5: ⌃⌥⌘H -> Toggle HDR / Forced HDR
        registerHotKey(id: 5, keyCode: UInt32(kVK_ANSI_H), modifiers: mods)
        // 6 / 8: ⌃⌥⌘Right / ⌃⌥⌘Equal(+) -> Volume Up
        registerHotKey(id: 6, keyCode: UInt32(kVK_RightArrow), modifiers: mods)
        registerHotKey(id: 8, keyCode: UInt32(kVK_ANSI_Equal), modifiers: mods)
        // 7 / 9: ⌃⌥⌘Left / ⌃⌥⌘Minus(-) -> Volume Down
        registerHotKey(id: 7, keyCode: UInt32(kVK_LeftArrow), modifiers: mods)
        registerHotKey(id: 9, keyCode: UInt32(kVK_ANSI_Minus), modifiers: mods)
        // 10: ⌃⌥⌘M -> Mute Toggle
        registerHotKey(id: 10, keyCode: UInt32(kVK_ANSI_M), modifiers: mods)
    }

    private func registerHotKey(id: UInt32, keyCode: UInt32, modifiers: UInt32) {
        let hotKeyID = EventHotKeyID(signature: OSType(0x4E564450), id: id) // 'NVDP'
        var ref: EventHotKeyRef?
        if RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetEventDispatcherTarget(), 0, &ref) == noErr,
           let validRef = ref {
            hotKeyRefs.append(validRef)
        }
    }

    private static func speakerSymbol(forSegments steps: Int, muted: Bool = false) -> String {
        if muted || steps <= 0 { return "speaker.slash.fill" }
        if steps <= 5 { return "speaker.wave.1.fill" }
        if steps <= 11 { return "speaker.wave.2.fill" }
        return "speaker.wave.3.fill"
    }

    private func handleCarbonHotKey(id: UInt32) {
        switch id {
        case 1:
            DisplayManager.shared.panicResetAll()
            showStatusOSD(icon: "arrow.counterclockwise.circle.fill", text: "已恢复默认显示设置")
        case 2:
            if let res = DisplayManager.shared.stepBrightness(by: 0.0625) {
                let steps = Int((res.level * 16.0).rounded())
                showBarOSD(icon: res.level < 0.45 ? "sun.min.fill" : "sun.max.fill", segments: steps, isVolume: false)
            }
        case 3:
            if let res = DisplayManager.shared.stepBrightness(by: -0.0625) {
                let steps = Int((res.level * 16.0).rounded())
                showBarOSD(icon: res.level < 0.45 ? "sun.min.fill" : "sun.max.fill", segments: steps, isVolume: false)
            }
        case 4:
            if let did = DisplayManager.shared.activeCursorDisplayID(),
               let disp = DisplayManager.shared.displays.first(where: { $0.displayID == did }),
               disp.supportsXDRBoost {
                let next = !disp.xdrBoostEnabled
                DisplayManager.shared.setXDRBoost(enabled: next, factor: max(1.5, disp.xdrBoostFactor), for: did)
                showStatusOSD(
                    icon: next ? "sparkles" : "sun.max.fill",
                    text: next ? "XDR 亮度激发已开启" : "XDR 亮度激发已关闭",
                    displayID: did
                )
            }
        case 5:
            if let res = DisplayManager.shared.toggleHDR(skipConfirmTimer: false) {
                showStatusOSD(
                    icon: res.enabled ? "wand.and.rays" : "tv",
                    text: res.enabled ? "HDR 高动态范围已开启" : "已恢复 SDR 标准动态范围"
                )
            }
        case 6, 8:
            handleMediaKeyDown(nxKeyCode: 0)
        case 7, 9:
            handleMediaKeyDown(nxKeyCode: 1)
        case 10:
            handleMediaKeyDown(nxKeyCode: 7)
        default:
            break
        }
    }

    // MARK: - Zero-Allocation Dedicated-Thread CGEventTap (F10/F11/F12 & Brightness Keys)

    private nonisolated static let mediaEventTapCallback: CGEventTapCallBack = { _, type, event, _ in
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = HotkeyAndOSDManager.activeTapPort {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        guard type.rawValue == 14 else { // NX_SYSDEFINED
            return Unmanaged.passUnretained(event)
        }

        // Pure-C field extraction (Field 99 = subtype, Field 149 = data1) — zero AppKit NSEvent allocation!
        guard let subField = CGEventField(rawValue: 99),
              event.getIntegerValueField(subField) == 8,
              let data1Field = CGEventField(rawValue: 149) else {
            return Unmanaged.passUnretained(event)
        }

        let data1 = Int(event.getIntegerValueField(data1Field))
        let keyCode = Int32((data1 & 0xFFFF0000) >> 16)
        let keyFlags = data1 & 0x0000FFFF
        let keyState = (keyFlags & 0xFF00) >> 8
        let isKeyDown = (keyState == 0x0A)

        // 0 = SoundUp, 1 = SoundDown, 2 = BrightnessUp, 3 = BrightnessDown, 7 = Mute
        guard keyCode == 0 || keyCode == 1 || keyCode == 2 || keyCode == 3 || keyCode == 7 else {
            return Unmanaged.passUnretained(event)
        }

        // Volume / Mute keys (0, 1, 7): ONLY intercept when the real-time macOS Default Audio Output Device
        // is an external display (e.g. 32X3A). Pass straight through to macOS for MacBook Speakers / USB Audio / AirPods!
        if keyCode == 0 || keyCode == 1 || keyCode == 7 {
            guard HotkeyAndOSDManager.interceptMediaKeysEnabled,
                  NDIsExternalDisplayDefaultAudioOutput() else {
                return Unmanaged.passUnretained(event)
            }
            if isKeyDown {
                DispatchQueue.main.async {
                    HotkeyAndOSDManager.shared.handleMediaKeyDown(nxKeyCode: keyCode)
                }
            }
            return HotkeyAndOSDManager.canSwallowEvents ? nil : Unmanaged.passUnretained(event)
        }

        // Brightness keys (2, 3): Intercept when mouse cursor is on an external display
        if keyCode == 2 || keyCode == 3 {
            guard HotkeyAndOSDManager.interceptMediaKeysEnabled,
                  HotkeyAndOSDManager.swallowExternalBrightnessEvents else {
                return Unmanaged.passUnretained(event)
            }
            if isKeyDown {
                DispatchQueue.main.async {
                    HotkeyAndOSDManager.shared.handleMediaKeyDown(nxKeyCode: keyCode)
                }
            }
            return HotkeyAndOSDManager.canSwallowEvents ? nil : Unmanaged.passUnretained(event)
        }

        return Unmanaged.passUnretained(event)
    }

    private func teardownMediaKeyTap() {
        Self.activeTapPort = nil
        if let src = mediaRunLoopSource, let rl = tapRunLoop {
            CFRunLoopRemoveSource(rl, src, .commonModes)
            mediaRunLoopSource = nil
        }
        if let tap = mediaEventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            mediaEventTap = nil
        }
        mediaTapIsFiltering = false
    }

    private func updateMediaKeyTap() {
        ensureTapRunLoopThread()
        teardownMediaKeyTap()
        isAccessibilityTrusted = AXIsProcessTrusted()
        guard interceptMediaKeysOnExternal, let rl = tapRunLoop else {
            updateSwallowFlag()
            return
        }

        let nxMask = CGEventMask(1 << 14) // NX_SYSDEFINED
        var createdTap: CFMachPort? = nil

        if isAccessibilityTrusted {
            createdTap = CGEvent.tapCreate(
                tap: .cghidEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: nxMask,
                callback: Self.mediaEventTapCallback,
                userInfo: nil
            ) ?? CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: nxMask,
                callback: Self.mediaEventTapCallback,
                userInfo: nil
            )
            if createdTap != nil {
                mediaTapIsFiltering = true
            }
        }

        if createdTap == nil {
            createdTap = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .listenOnly,
                eventsOfInterest: nxMask,
                callback: Self.mediaEventTapCallback,
                userInfo: nil
            ) ?? CGEvent.tapCreate(
                tap: .cghidEventTap,
                place: .headInsertEventTap,
                options: .listenOnly,
                eventsOfInterest: nxMask,
                callback: Self.mediaEventTapCallback,
                userInfo: nil
            )
            mediaTapIsFiltering = false
        }

        if let tap = createdTap, let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) {
            mediaEventTap = tap
            mediaRunLoopSource = src
            Self.activeTapPort = tap
            CFRunLoopAddSource(rl, src, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            CFRunLoopWakeUp(rl)
        }
        updateSwallowFlag()
    }

    private func handleMediaKeyDown(nxKeyCode: Int32) {
        updateSwallowFlag()
        switch nxKeyCode {
        case 2:
            guard let targetID = DisplayManager.shared.activeCursorDisplayID(),
                  let disp = DisplayManager.shared.displays.first(where: { $0.displayID == targetID }),
                  !disp.isBuiltin else { return }
            let curSteps = disp.softDimming > 0.01 ? 0 : Int((disp.brightness * 16.0).rounded())
            let targetBri = Double(min(16, curSteps + 1)) / 16.0
            if disp.softDimming > 0.01 {
                if let res = DisplayManager.shared.stepBrightness(by: 0.0625, for: targetID) {
                    let steps = Int((res.level * 16.0).rounded())
                    showBarOSD(icon: "sun.min.fill", segments: steps, isVolume: false, displayID: targetID)
                }
            } else {
                DisplayManager.shared.setBrightness(targetBri, for: targetID)
                let nextSteps = min(16, curSteps + 1)
                showBarOSD(icon: nextSteps < 7 ? "sun.min.fill" : "sun.max.fill", segments: nextSteps, isVolume: false, displayID: targetID)
            }
        case 3:
            guard let targetID = DisplayManager.shared.activeCursorDisplayID(),
                  let disp = DisplayManager.shared.displays.first(where: { $0.displayID == targetID }),
                  !disp.isBuiltin else { return }
            let curSteps = Int((disp.brightness * 16.0).rounded())
            if curSteps <= 0 {
                if let res = DisplayManager.shared.stepBrightness(by: -0.0625, for: targetID) {
                    let steps = Int((res.level * 16.0).rounded())
                    showBarOSD(icon: "sun.min.fill", segments: steps, isVolume: false, displayID: targetID)
                }
            } else {
                let nextSteps = max(0, curSteps - 1)
                DisplayManager.shared.setBrightness(Double(nextSteps) / 16.0, for: targetID)
                showBarOSD(icon: nextSteps < 7 ? "sun.min.fill" : "sun.max.fill", segments: nextSteps, isVolume: false, displayID: targetID)
            }
        case 0:
            guard let volID = DisplayManager.shared.preferredVolumeTargetDisplayID(),
                  let disp = DisplayManager.shared.displays.first(where: { $0.displayID == volID }) else { return }
            let curSteps = disp.isMuted ? 0 : Int((disp.volume * 16.0).rounded())
            let nextSteps = min(16, curSteps + 1)
            let nextVol = Double(nextSteps) / 16.0
            DisplayManager.shared.setVolume(nextVol, for: volID)
            showBarOSD(
                icon: Self.speakerSymbol(forSegments: nextSteps),
                segments: nextSteps,
                isVolume: true,
                displayID: volID
            )
        case 1:
            guard let volID = DisplayManager.shared.preferredVolumeTargetDisplayID(),
                  let disp = DisplayManager.shared.displays.first(where: { $0.displayID == volID }) else { return }
            let curSteps = disp.isMuted ? 0 : Int((disp.volume * 16.0).rounded())
            let nextSteps = max(0, curSteps - 1)
            let nextVol = Double(nextSteps) / 16.0
            DisplayManager.shared.setVolume(nextVol, for: volID)
            showBarOSD(
                icon: Self.speakerSymbol(forSegments: nextSteps),
                segments: nextSteps,
                isVolume: true,
                displayID: volID
            )
        case 7:
            guard let volID = DisplayManager.shared.preferredVolumeTargetDisplayID(),
                  let disp = DisplayManager.shared.displays.first(where: { $0.displayID == volID }) else { return }
            DisplayManager.shared.toggleMute(for: volID)
            let muted = !disp.isMuted
            let steps = muted ? 0 : Int((disp.volume * 16.0).rounded())
            showBarOSD(
                icon: Self.speakerSymbol(forSegments: steps, muted: muted),
                segments: steps,
                isVolume: true,
                displayID: volID
            )
        default:
            break
        }
    }

    // MARK: - Top-Right macOS Tahoe Native ControlCenter Style Liquid Glass OSD Capsule

    public func showBarOSD(icon: String, segments: Int, isVolume: Bool, displayID: CGDirectDisplayID? = nil) {
        osdIsStatusTextMode = false
        osdIsVolumeKind = isVolume
        osdIcon = icon
        osdFilledSegments = min(max(segments, 0), 16)
        presentOSDPanel(on: displayID)
    }

    public func showStatusOSD(icon: String, text: String, displayID: CGDirectDisplayID? = nil) {
        osdIsStatusTextMode = true
        osdIsVolumeKind = false
        osdIcon = icon
        osdStatusText = text
        presentOSDPanel(on: displayID)
    }

    private func presentOSDPanel(on displayID: CGDirectDisplayID?) {
        let targetScreen: NSScreen = {
            if let did = displayID ?? DisplayManager.shared.activeCursorDisplayID(),
               let s = TransferAndOverlayEngine.screen(for: did) {
                return s
            }
            return NSScreen.main ?? NSScreen.screens[0]
        }()

        // Matches native macOS Tahoe ControlCenter top-right Liquid Glass capsule proportions & alignment
        let hudSize = CGSize(width: 248, height: 54)
        let topBarBottomY = min(targetScreen.visibleFrame.maxY, targetScreen.frame.maxY - 28.0)
        let origin = CGPoint(
            x: targetScreen.frame.maxX - hudSize.width - 12.0,
            y: topBarBottomY - hudSize.height - 10.0
        )

        if osdWindow == nil {
            let panel = NSPanel(
                contentRect: CGRect(origin: origin, size: hudSize),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.isReleasedWhenClosed = false
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.ignoresMouseEvents = true
            panel.level = NSWindow.Level(rawValue: 2005)
            panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]

            if let glassCls = NSClassFromString("NSGlassEffectView") as? NSView.Type {
                osdUsesNativeGlass = true
                let hosting = NSHostingView(rootView: OSDHUDView(manager: self))
                hosting.frame = CGRect(origin: .zero, size: hudSize)
                hosting.autoresizingMask = [.width, .height]
                hosting.wantsLayer = true
                hosting.layer?.backgroundColor = .clear

                let glassView = glassCls.init(frame: CGRect(origin: .zero, size: hudSize))
                glassView.autoresizingMask = [.width, .height]
                glassView.setValue(hudSize.height / 2.0, forKey: "cornerRadius")
                if glassView.responds(to: NSSelectorFromString("setContentView:")) {
                    glassView.setValue(hosting, forKey: "contentView")
                } else {
                    glassView.addSubview(hosting)
                }
                panel.contentView = glassView
            } else {
                osdUsesNativeGlass = false
                panel.contentView = NSHostingView(rootView: OSDHUDView(manager: self))
            }
            osdWindow = panel
        } else {
            osdWindow?.setFrame(CGRect(origin: origin, size: hudSize), display: true)
        }

        osdWindow?.alphaValue = 1.0
        osdWindow?.orderFrontRegardless()

        osdHideWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.22
                self?.osdWindow?.animator().alphaValue = 0.0
            }, completionHandler: {
                Task { @MainActor [weak self] in
                    self?.osdWindow?.orderOut(nil)
                }
            })
        }
        osdHideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.45, execute: work)
    }
}

private struct OSDHUDView: View {
    @ObservedObject var manager: HotkeyAndOSDManager
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isLight = (colorScheme == .light)
        let activeColor = isLight ? Color.black.opacity(0.84) : Color.white.opacity(0.96)

        HStack(spacing: 12) {
            Image(systemName: manager.osdIcon)
                .font(.system(size: 19, weight: .semibold))
                .symbolRenderingMode(.monochrome)
                .foregroundStyle(activeColor)
                .frame(width: 25, height: 24, alignment: .leading)

            if manager.osdIsStatusTextMode {
                Text(manager.osdStatusText)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(activeColor)
                    .lineLimit(1)
                Spacer(minLength: 0)
            } else {
                // 16 discrete segments clipped to a Capsule — identical to macOS Tahoe ControlCenter OSD
                HStack(spacing: 1.75) {
                    ForEach(0..<16, id: \.self) { idx in
                        if idx < manager.osdFilledSegments {
                            Rectangle()
                                .fill(activeColor)
                        } else {
                            ZStack {
                                Rectangle()
                                    .fill(isLight ? Color.clear : Color.white.opacity(0.08))
                                Rectangle()
                                    .fill(Color.black.opacity(isLight ? 0.14 : 0.24))
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 5.5)
                .clipShape(Capsule())
            }
        }
        .padding(.leading, 21)
        .padding(.trailing, 22)
        .frame(width: 248, height: 54)
        .background {
            if !manager.osdUsesNativeGlass {
                Capsule()
                    .fill(.ultraThinMaterial)
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.75)
                    )
            }
        }
    }
}
