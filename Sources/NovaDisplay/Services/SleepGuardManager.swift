import AppKit
import CoreGraphics
import QuartzCore
import IOKit.pwr_mgt
import CNovaDisplayBridge

@MainActor
public final class SleepGuardManager: ObservableObject {
    public static let shared = SleepGuardManager()

    private enum Keys {
        static let enabled              = "nd.sleepGuard.enabled"
        static let blackoutStandby      = "nd.sleepGuard.blackoutStandby"
        static let sendDDCStandby       = "nd.sleepGuard.sendDDCStandby"
    }

    @Published public var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: Keys.enabled)
            if !isEnabled {
                shutdownOrExitAllProtection()
            }
        }
    }

    /// Keeps HDMI clock alive on lock screen while outputting 100% RGB(0,0,0) hardware LUT + 0% DDC brightness
    /// so USB-C Dock HDMI converter chips NEVER enter the "No Signal" wakeup loop!
    @Published public var blackoutStandbyOnLock: Bool {
        didSet {
            UserDefaults.standard.set(blackoutStandbyOnLock, forKey: Keys.blackoutStandby)
            if blackoutStandbyOnLock && sendDDCStandbyOnLock {
                sendDDCStandbyOnLock = false
            }
        }
    }

    /// Alternative mode: actively send VCP 0xD6 = 0x04 (DPMS Standby) upon lock when not using Blackout Standby
    @Published public var sendDDCStandbyOnLock: Bool {
        didSet {
            UserDefaults.standard.set(sendDDCStandbyOnLock, forKey: Keys.sendDDCStandby)
            if sendDDCStandbyOnLock && blackoutStandbyOnLock {
                blackoutStandbyOnLock = false
            }
        }
    }

    @Published public private(set) var isScreenLocked: Bool = false
    @Published public private(set) var areScreensAsleep: Bool = false
    @Published public private(set) var isInProtectedSleep: Bool = false
    @Published public private(set) var isBlackoutEngaged: Bool = false

    private var preventDisplaySleepAssertionID: IOPMAssertionID = IOPMAssertionID(0)
    private var userActivityAssertionID: IOPMAssertionID = IOPMAssertionID(0)
    private var blackoutMonitorTimer: Timer?
    private var lockIdleStartTime: CFTimeInterval = 0
    private var blackoutEngagedTime: CFTimeInterval = 0
    private var lastKeepAliveTickTime: CFTimeInterval = 0
    private var anchorMouseLocation: NSPoint = .zero
    private var savedPreBlackoutBrightness: [CGDirectDisplayID: UInt16] = [:]

    private var ddcStandbyWorkItem: DispatchWorkItem?
    private let ddcWorkerQueue = DispatchQueue(label: "com.novadisplay.sleepguard.ddc", qos: .utility)

    private init() {
        let ud = UserDefaults.standard
        self.isEnabled = ud.object(forKey: Keys.enabled) != nil ? ud.bool(forKey: Keys.enabled) : true
        self.blackoutStandbyOnLock = ud.object(forKey: Keys.blackoutStandby) != nil ? ud.bool(forKey: Keys.blackoutStandby) : true
        self.sendDDCStandbyOnLock = ud.object(forKey: Keys.sendDDCStandby) != nil ? ud.bool(forKey: Keys.sendDDCStandby) : false
    }

    public func start() {
        let distCenter = DistributedNotificationCenter.default()
        distCenter.addObserver(
            forName: NSNotification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleScreenLocked()
            }
        }

        distCenter.addObserver(
            forName: NSNotification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleScreenUnlocked()
            }
        }

        let wsCenter = NSWorkspace.shared.notificationCenter
        wsCenter.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleScreensSlept()
            }
        }

        wsCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleScreensWoke()
            }
        }
    }

    public func shutdown() {
        shutdownOrExitAllProtection()
    }

    // MARK: - Lock & Sleep Handlers

    private func handleScreenLocked() {
        isScreenLocked = true
        guard isEnabled else { return }

        // Always suspend physical HDMI audio forwarding while locked
        NDSetDisplaySleepSuspended(true)
        isInProtectedSleep = true

        if blackoutStandbyOnLock {
            startBlackoutLockSession()
            return
        }

        HotkeyAndOSDManager.shared.setSleepSuspended(true)

        if sendDDCStandbyOnLock {
            let externalIDs = DisplayManager.shared.displays
                .filter { !$0.isBuiltin && !$0.isVirtual && $0.supportsDDC }
                .map(\.displayID)

            ddcStandbyWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self = self, self.isScreenLocked, self.isEnabled else { return }
                    NDSetDisplaySleepSuspended(false)
                    let ids = externalIDs
                    self.ddcWorkerQueue.async {
                        for did in ids {
                            _ = NDWriteDDC(did, NDVCPCode.powerMode.rawValue, 0x04)
                        }
                        NDSetDisplaySleepSuspended(true)
                    }
                }
            }
            ddcStandbyWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8, execute: work)
        }
    }

    private func handleScreensSlept() {
        areScreensAsleep = true
        guard isEnabled else { return }
        // If not in keep-alive blackout mode, freeze DDC & audio cleanly
        if !blackoutStandbyOnLock {
            isInProtectedSleep = true
            NDSetDisplaySleepSuspended(true)
            HotkeyAndOSDManager.shared.setSleepSuspended(true)
        }
    }

    private func handleScreensWoke() {
        areScreensAsleep = false
        guard !isScreenLocked else { return }
        shutdownOrExitAllProtection()
    }

    private func handleScreenUnlocked() {
        isScreenLocked = false
        areScreensAsleep = false
        ddcStandbyWorkItem?.cancel()
        ddcStandbyWorkItem = nil
        shutdownOrExitAllProtection()
    }

    // MARK: - HDMI Keep-Signal Pure-Black OLED Standby Engine

    private func startBlackoutLockSession() {
        acquireDisplayKeepAliveAssertion()
        declareKeepAliveActivity()

        let now = CACurrentMediaTime()
        lockIdleStartTime = now
        lastKeepAliveTickTime = now
        anchorMouseLocation = NSEvent.mouseLocation

        blackoutMonitorTimer?.invalidate()
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.onBlackoutMonitorTick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        blackoutMonitorTimer = timer
    }

    private func onBlackoutMonitorTick() {
        guard isScreenLocked && isEnabled && blackoutStandbyOnLock else {
            stopBlackoutSessionAndRestoreVisuals()
            return
        }

        let now = CACurrentMediaTime()

        // Keep HDMI link alive every 3.2s so macOS loginwindow NEVER cuts video signal (preventing Dock HDMI "No Signal" loop!)
        if now - lastKeepAliveTickTime >= 3.2 {
            lastKeepAliveTickTime = now
            declareKeepAliveActivity()
            if isBlackoutEngaged {
                TransferAndOverlayEngine.shared.reassertBlackoutLUT()
            }
        }

        let userActivelyInteracting = checkIntentionalUserWakeInput()

        if isBlackoutEngaged {
            // Ignore trailing key-up / bounce within the first 0.65s after engaging blackout
            if userActivelyInteracting && (now - blackoutEngagedTime) > 0.65 {
                disengageBlackoutForPasswordEntry()
            }
        } else {
            if userActivelyInteracting {
                // User is actively typing password on lock screen; keep screen visible and reset idle timer
                lockIdleStartTime = now
                anchorMouseLocation = NSEvent.mouseLocation
            } else if (now - lockIdleStartTime) >= 4.2 {
                // 4.2s of no keyboard/mouse input on lock screen -> glide into 0.000-nit Pure-Black Standby!
                engageBlackoutNow()
            }
        }
    }

    /// Detects genuine keyboard presses, clicks, scrolls, or intentional mouse movement (> 8pt),
    /// ignoring phantom 0px HID++ receiver status packets so the screen never wakes falsely.
    private func checkIntentionalUserWakeInput() -> Bool {
        let recentThreshold: CFTimeInterval = 0.32
        let discreteTypes: [CGEventType] = [
            .keyDown,
            .flagsChanged,
            .leftMouseDown,
            .rightMouseDown,
            .otherMouseDown,
            .scrollWheel
        ]
        for evType in discreteTypes {
            if CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: evType) < recentThreshold {
                return true
            }
        }

        let curMouse = NSEvent.mouseLocation
        let movedDist = hypot(curMouse.x - anchorMouseLocation.x, curMouse.y - anchorMouseLocation.y)
        if movedDist > 8.0 {
            return true
        }
        return false
    }

    private func engageBlackoutNow() {
        guard !isBlackoutEngaged else { return }
        isBlackoutEngaged = true
        blackoutEngagedTime = CACurrentMediaTime()
        anchorMouseLocation = NSEvent.mouseLocation

        // 1. Snapshot current external DDC brightness & lower hardware backlight/OLED brightness to 0
        var toDim: [(CGDirectDisplayID, UInt16)] = []
        for disp in DisplayManager.shared.displays where !disp.isBuiltin && !disp.isVirtual && disp.supportsDDC {
            let curPct = UInt16(min(max((disp.brightness * 100.0).rounded(), 0.0), 100.0))
            if savedPreBlackoutBrightness[disp.displayID] == nil {
                savedPreBlackoutBrightness[disp.displayID] = max(curPct, 5)
            }
            toDim.append((disp.displayID, 0))
        }

        // 2. Force 100% RGB(0,0,0) digital zero via hardware DCP Gamma LUT immediately
        TransferAndOverlayEngine.shared.setBlackoutActive(true)
        NSCursor.setHiddenUntilMouseMoves(true)

        if !toDim.isEmpty {
            let items = toDim
            ddcWorkerQueue.async {
                NDSetDisplaySleepSuspended(false)
                for (did, zeroVal) in items {
                    _ = NDWriteDDC(did, NDVCPCode.brightness.rawValue, zeroVal)
                }
                NDSetDisplaySleepSuspended(true)
            }
        }
    }

    private func disengageBlackoutForPasswordEntry() {
        guard isBlackoutEngaged else { return }
        isBlackoutEngaged = false
        lockIdleStartTime = CACurrentMediaTime()
        anchorMouseLocation = NSEvent.mouseLocation

        // Instant 1ms visual restore via hardware LUT
        TransferAndOverlayEngine.shared.setBlackoutActive(false)
        restoreSavedDDCBrightnessIfNeeded()
    }

    private func stopBlackoutSessionAndRestoreVisuals() {
        blackoutMonitorTimer?.invalidate()
        blackoutMonitorTimer = nil

        if isBlackoutEngaged {
            isBlackoutEngaged = false
            TransferAndOverlayEngine.shared.setBlackoutActive(false)
        } else if TransferAndOverlayEngine.shared.isBlackoutActive {
            TransferAndOverlayEngine.shared.setBlackoutActive(false)
        }

        restoreSavedDDCBrightnessIfNeeded()
        releaseKeepAliveAssertions()
    }

    private func restoreSavedDDCBrightnessIfNeeded() {
        guard !savedPreBlackoutBrightness.isEmpty else { return }
        let toRestore = savedPreBlackoutBrightness
        savedPreBlackoutBrightness.removeAll()

        ddcWorkerQueue.async {
            let wasSuspended = NDIsDisplaySleepSuspended()
            NDSetDisplaySleepSuspended(false)
            for (did, briVal) in toRestore {
                _ = NDWriteDDC(did, NDVCPCode.brightness.rawValue, briVal)
            }
            if wasSuspended {
                NDSetDisplaySleepSuspended(true)
            }
        }
    }

    private func acquireDisplayKeepAliveAssertion() {
        guard preventDisplaySleepAssertionID == 0 else { return }
        var aid: IOPMAssertionID = 0
        let kr = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "NovaDisplay HDMI Anti-NoSignal Pure-Black Standby" as CFString,
            &aid
        )
        if kr == kIOReturnSuccess {
            preventDisplaySleepAssertionID = aid
        }
    }

    private func declareKeepAliveActivity() {
        var actID = userActivityAssertionID
        let kr = IOPMAssertionDeclareUserActivity(
            "NovaDisplay HDMI Clock KeepAlive" as CFString,
            kIOPMUserActiveLocal,
            &actID
        )
        if kr == kIOReturnSuccess {
            userActivityAssertionID = actID
        }
    }

    private func releaseKeepAliveAssertions() {
        if preventDisplaySleepAssertionID != 0 {
            IOPMAssertionRelease(preventDisplaySleepAssertionID)
            preventDisplaySleepAssertionID = 0
        }
        if userActivityAssertionID != 0 {
            IOPMAssertionRelease(userActivityAssertionID)
            userActivityAssertionID = 0
        }
    }

    private func shutdownOrExitAllProtection() {
        let wasProtected = isInProtectedSleep
        isInProtectedSleep = false
        NDSetDisplaySleepSuspended(false)
        stopBlackoutSessionAndRestoreVisuals()
        HotkeyAndOSDManager.shared.setSleepSuspended(false)

        if wasProtected && !isScreenLocked {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                guard !SleepGuardManager.shared.isInProtectedSleep else { return }
                DisplayManager.shared.refreshDisplays(readInitialDDC: true)
                LayoutProtectionManager.shared.handleScreenReconfigurationIfLocked()
            }
        }
    }
}
