import AppKit
import CoreGraphics
import QuartzCore

public struct ExcludedAppEntry: Codable, Identifiable, Equatable {
    public let bundleID: String
    public let name: String
    public var id: String { bundleID }
}

public struct AppScrollRule: Codable, Identifiable, Equatable {
    public let bundleID: String
    public var name: String
    public var smoothEnabled: Bool
    public var reverseDirection: Bool

    public var id: String { bundleID }
}

private struct ScrollEngineConfig {
    var smoothEnabled: Bool = true
    var reverseDirection: Bool = false
    var stepPixels: Double = 40.0         // Pixels per discrete notch (15 ... 95)
    var smoothTau: Double = 0.095         // Exponential decay time constant in seconds (0.040 ... 0.190)
    var maxAcceleration: Double = 2.2     // Rapid-spin velocity multiplier (1.0 ... 3.6)
    var shiftHorizontal: Bool = true      // Shift + Vertical Wheel -> Smooth Horizontal Scroll
    var optionTurbo: Bool = true          // Option + Wheel -> 2.8x Turbo Scroll
    var bypassCommandControlZoom: Bool = true
}

/// Real-time 240Hz VSync-locked worker living exclusively on its own `.userInteractive` RunLoop thread
private final class ScrollPhysicsWorker: NSObject, @unchecked Sendable {
    static let syntheticEventTag: Int64 = 0x4E56_5343 // 'NVSC'

    var config = ScrollEngineConfig()
    var perAppRules: [String: (smooth: Bool, reverse: Bool)] = [:]
    var frontmostBundleID: String = ""

    private var runLoop: CFRunLoop?
    private var eventTap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var displayLink: CADisplayLink?
    private let privateEventSource = CGEventSource(stateID: .privateState)

    // Real-time 240Hz physics state (accessed exclusively on worker RunLoop thread)
    private var remainingY: Double = 0.0
    private var remainingX: Double = 0.0
    private var carryY: Double = 0.0
    private var carryX: Double = 0.0
    private var lastWheelTimestamp: CFTimeInterval = 0.0
    private var spinComboY: Double = 1.0
    private var spinComboX: Double = 1.0
    private var activeFlags: CGEventFlags = []

    private var needsActiveEventTap: Bool {
        if config.smoothEnabled || config.reverseDirection { return true }
        return perAppRules.values.contains { $0.smooth || $0.reverse }
    }

    func bindRunLoopAndStart(targetDisplayID: CGDirectDisplayID?) {
        let rl = CFRunLoopGetCurrent()
        self.runLoop = rl

        let keepAlive = NSMachPort()
        RunLoop.current.add(keepAlive, forMode: .common)

        rebuildDisplayLinkOnWorker(targetDisplayID: targetDisplayID)
        rebuildEventTapOnWorker()
    }

    func performAsync(_ block: @escaping @Sendable (ScrollPhysicsWorker) -> Void) {
        guard let rl = runLoop else { return }
        CFRunLoopPerformBlock(rl, CFRunLoopMode.commonModes.rawValue) { [weak self] in
            guard let self = self else { return }
            block(self)
        }
        CFRunLoopWakeUp(rl)
    }

    func rebuildDisplayLinkOnWorker(targetDisplayID: CGDirectDisplayID?) {
        displayLink?.invalidate()
        displayLink = nil

        let matchedScreen: NSScreen? = {
            if let did = targetDisplayID {
                for s in NSScreen.screens {
                    if let num = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                       num.uint32Value == did {
                        return s
                    }
                }
            }
            return NSScreen.screens.max(by: { $0.maximumFramesPerSecond < $1.maximumFramesPerSecond })
                ?? NSScreen.main
                ?? NSScreen.screens.first
        }()

        guard let targetScreen = matchedScreen else { return }
        let link = targetScreen.displayLink(target: self, selector: #selector(onDisplayLinkTick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 120, maximum: 240, preferred: 240)
        link.isPaused = (abs(remainingY) < 0.08 && abs(remainingX) < 0.08)
        link.add(to: .current, forMode: .common)
        displayLink = link
    }

    func rebuildEventTapOnWorker() {
        if let src = tapSource, let rl = runLoop {
            CFRunLoopRemoveSource(rl, src, .commonModes)
        }
        if let tap = eventTap {
            CFMachPortInvalidate(tap)
        }
        tapSource = nil
        eventTap = nil

        guard needsActiveEventTap else { return }
        guard AXIsProcessTrusted() else { return }

        let mask: CGEventMask = (1 << CGEventType.scrollWheel.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()

        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo = userInfo else { return Unmanaged.passUnretained(event) }
            let worker = Unmanaged<ScrollPhysicsWorker>.fromOpaque(userInfo).takeUnretainedValue()
            return worker.handleScrollCGEvent(type: type, event: event)
        }

        let createdTap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: refcon
        ) ?? CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: refcon
        )

        guard let tap = createdTap, let rl = runLoop else { return }
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(rl, src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.eventTap = tap
        self.tapSource = src
    }

    func ensureTapHealthyOnWorker() {
        guard needsActiveEventTap else {
            if eventTap != nil { rebuildEventTapOnWorker() }
            return
        }
        guard AXIsProcessTrusted() else { return }
        if let tap = eventTap {
            if !CFMachPortIsValid(tap) {
                rebuildEventTapOnWorker()
            } else if !CGEvent.tapIsEnabled(tap: tap) {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
        } else {
            rebuildEventTapOnWorker()
        }
    }

    private func handleScrollCGEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        guard type == .scrollWheel else {
            return Unmanaged.passUnretained(event)
        }

        // Skip our own synthetic 240Hz smooth frames immediately
        if event.getIntegerValueField(.eventSourceUserData) == Self.syntheticEventTag {
            return Unmanaged.passUnretained(event)
        }

        // Genuine Apple Trackpad / Magic Mouse ALWAYS carries non-zero scrollPhase or momentumPhase -> pass through untouched!
        let isContinuous = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
        let scrollPhase = event.getIntegerValueField(.scrollWheelEventScrollPhase)
        let momentumPhase = event.getIntegerValueField(.scrollWheelEventMomentumPhase)
        if isContinuous && (scrollPhase != 0 || momentumPhase != 0) {
            return Unmanaged.passUnretained(event)
        }

        // Resolve per-app independent Smooth & Reverse overrides (e.g. Windows App: smooth=OFF, reverse=ON)
        let effectiveSmooth: Bool
        let effectiveReverse: Bool
        if !frontmostBundleID.isEmpty, let appOverride = perAppRules[frontmostBundleID] {
            effectiveSmooth = appOverride.smooth
            effectiveReverse = appOverride.reverse
        } else {
            effectiveSmooth = config.smoothEnabled
            effectiveReverse = config.reverseDirection
        }

        let flags = event.flags
        let isZoomGesture = config.bypassCommandControlZoom &&
            (flags.contains(.maskCommand) || flags.contains(.maskControl))

        // Direct discrete pass-through when smooth scroll is OFF for this app (or globally), or Cmd/Ctrl zoom is active
        if !effectiveSmooth || isZoomGesture {
            // Cancel any residual inertia from a previous window so switching into an excluded app stops cleanly
            if remainingY != 0 || remainingX != 0 {
                remainingY = 0
                remainingX = 0
                carryY = 0
                carryX = 0
                displayLink?.isPaused = true
            }
            if effectiveReverse {
                flipEventDirectionInPlace(event)
            }
            return Unmanaged.passUnretained(event)
        }

        // Compute clean pixel impulse from discrete mouse wheel (or Logi Options+ phase=0 wheel stream)
        let dirSign: Double = effectiveReverse ? -1.0 : 1.0
        let now = CACurrentMediaTime()
        let dtSinceLast = now - lastWheelTimestamp
        lastWheelTimestamp = now

        var impulseY: Double = 0.0
        var impulseX: Double = 0.0

        if !isContinuous {
            var rawLinesY = event.getDoubleValueField(.scrollWheelEventDeltaAxis1)
            var rawLinesX = event.getDoubleValueField(.scrollWheelEventDeltaAxis2)
            if rawLinesY == 0 {
                let ptY = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
                if ptY != 0 { rawLinesY = ptY / 10.0 }
            }
            if rawLinesX == 0 {
                let ptX = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2)
                if ptX != 0 { rawLinesX = ptX / 10.0 }
            }

            // Tame erratic OS wheel acceleration while preserving responsive multi-notch spins
            let normY = rawLinesY == 0 ? 0.0 : copysign(min(pow(abs(rawLinesY), 0.72), 4.0), rawLinesY)
            let normX = rawLinesX == 0 ? 0.0 : copysign(min(pow(abs(rawLinesX), 0.72), 4.0), rawLinesX)

            if abs(normY) > 0 {
                if dtSinceLast < 0.095 {
                    spinComboY = min(config.maxAcceleration, spinComboY + 0.28 * (config.maxAcceleration - 1.0))
                } else if dtSinceLast > 0.18 {
                    spinComboY = 1.0
                } else {
                    spinComboY = max(1.0, spinComboY * 0.85)
                }
            }
            if abs(normX) > 0 {
                if dtSinceLast < 0.095 {
                    spinComboX = min(config.maxAcceleration, spinComboX + 0.28 * (config.maxAcceleration - 1.0))
                } else {
                    spinComboX = 1.0
                }
            }

            impulseY = normY * dirSign * config.stepPixels * spinComboY
            impulseX = normX * dirSign * config.stepPixels * spinComboX
        } else {
            // Synthetic wheel stream with phase == 0 (e.g. Logi Options+): upsample cleanly to 240Hz VSync
            let ptY = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
            let ptX = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2)
            let scale = config.stepPixels / 38.0
            impulseY = ptY * dirSign * scale
            impulseX = ptX * dirSign * scale
        }

        var sanitizedFlags = flags

        // Option (⌥) + Wheel -> 2.8x Turbo Dash
        if config.optionTurbo && flags.contains(.maskAlternate) {
            impulseY *= 2.8
            impulseX *= 2.8
            sanitizedFlags.remove(.maskAlternate)
        }

        // Shift (⇧) + Vertical Wheel -> Smooth Horizontal Scroll
        if config.shiftHorizontal && flags.contains(.maskShift) && abs(impulseY) > 0.01 && abs(impulseX) < 0.01 {
            impulseX = impulseY
            impulseY = 0.0
            sanitizedFlags.remove(.maskShift)
        }

        guard abs(impulseY) > 0.01 || abs(impulseX) > 0.01 else {
            return nil
        }

        // Instant zero-lag direction reversal braking
        if impulseY != 0 && remainingY != 0 && ((impulseY > 0) != (remainingY > 0)) {
            remainingY = 0.0
            carryY = 0.0
            spinComboY = 1.0
        }
        if impulseX != 0 && remainingX != 0 && ((impulseX > 0) != (remainingX > 0)) {
            remainingX = 0.0
            carryX = 0.0
            spinComboX = 1.0
        }

        remainingY = min(max(remainingY + impulseY, -5500.0), 5500.0)
        remainingX = min(max(remainingX + impulseX, -5500.0), 5500.0)
        activeFlags = sanitizedFlags.intersection([.maskShift, .maskControl, .maskAlternate, .maskCommand])

        if let link = displayLink, link.isPaused {
            link.isPaused = false
        } else if displayLink == nil {
            rebuildDisplayLinkOnWorker(targetDisplayID: nil)
            displayLink?.isPaused = false
        }

        // Swallow original choppy discrete event
        return nil
    }

    private func flipEventDirectionInPlace(_ event: CGEvent) {
        let d1 = event.getIntegerValueField(.scrollWheelEventDeltaAxis1)
        let d2 = event.getIntegerValueField(.scrollWheelEventDeltaAxis2)
        let p1 = event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)
        let p2 = event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2)
        let f1 = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)
        let f2 = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2)

        event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: -d1)
        event.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: -d2)
        event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: -p1)
        event.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: -p2)
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: -f1)
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: -f2)
        event.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
    }

    @objc private func onDisplayLinkTick(_ link: CADisplayLink) {
        let rawDt = link.targetTimestamp - link.timestamp
        let dt = min(max(rawDt > 0 ? rawDt : (1.0 / 240.0), 1.0 / 360.0), 1.0 / 30.0)
        let tau = min(max(config.smoothTau, 0.035), 0.25)
        let alpha = 1.0 - exp(-dt / tau)

        let stepY = remainingY * alpha
        let stepX = remainingX * alpha
        remainingY -= stepY
        remainingX -= stepX

        carryY += stepY
        carryX += stepX

        let finished = (abs(remainingY) < 0.14 && abs(remainingX) < 0.14)
        if finished {
            carryY += remainingY
            carryX += remainingX
            remainingY = 0.0
            remainingX = 0.0
        }

        let pxY = Int32(carryY.rounded(.towardZero))
        let pxX = Int32(carryX.rounded(.towardZero))
        carryY -= Double(pxY)
        carryX -= Double(pxX)

        if pxY != 0 || pxX != 0 {
            postSyntheticPixelScroll(pxY: pxY, pxX: pxX)
        }

        if finished {
            carryY = 0.0
            carryX = 0.0
            link.isPaused = true
        }
    }

    private func postSyntheticPixelScroll(pxY: Int32, pxX: Int32) {
        guard let ev = CGEvent(
            scrollWheelEvent2Source: privateEventSource,
            units: .pixel,
            wheelCount: 2,
            wheel1: pxY,
            wheel2: pxX,
            wheel3: 0
        ) else { return }

        ev.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        ev.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(pxY))
        ev.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(pxX))
        ev.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
        ev.flags = activeFlags
        ev.post(tap: .cgSessionEventTap)
    }
}

// MARK: - MainActor Observable Manager for SwiftUI & CLI

@MainActor
public final class SmoothScrollManager: ObservableObject {
    public static let shared = SmoothScrollManager()

    private enum Keys {
        static let smoothEnabled     = "nd.mouse.smoothEnabled"
        static let reverseDirection  = "nd.mouse.reverseDirection"
        static let stepPixels        = "nd.mouse.stepPixels"
        static let smoothnessNorm    = "nd.mouse.smoothnessNorm"
        static let accelerationNorm  = "nd.mouse.accelerationNorm"
        static let shiftHorizontal   = "nd.mouse.shiftHorizontal"
        static let optionTurbo       = "nd.mouse.optionTurbo"
        static let bypassZoom        = "nd.mouse.bypassZoom"
        static let appRules          = "nd.mouse.appRules"
        static let legacyExcluded    = "nd.mouse.excludedApps"
    }

    @Published public var smoothScrollEnabled: Bool {
        didSet {
            UserDefaults.standard.set(smoothScrollEnabled, forKey: Keys.smoothEnabled)
            pushConfigToWorker(rebuildTapIfNeeded: true)
        }
    }

    @Published public var reverseMouseScroll: Bool {
        didSet {
            UserDefaults.standard.set(reverseMouseScroll, forKey: Keys.reverseDirection)
            pushConfigToWorker(rebuildTapIfNeeded: true)
        }
    }

    /// Distance per discrete wheel notch in pixels (`15 ... 95`, default `40`)
    @Published public var stepPixels: Double {
        didSet {
            UserDefaults.standard.set(stepPixels, forKey: Keys.stepPixels)
            pushConfigToWorker()
        }
    }

    /// Normalized damping / inertia smoothness (`0.0 ... 1.0`, default `0.42` -> `tau = 0.099s`)
    @Published public var smoothnessNormalized: Double {
        didSet {
            UserDefaults.standard.set(smoothnessNormalized, forKey: Keys.smoothnessNorm)
            pushConfigToWorker()
        }
    }

    /// Normalized rapid-spin acceleration (`0.0 ... 1.0`, default `0.48` -> `2.2x`)
    @Published public var accelerationNormalized: Double {
        didSet {
            UserDefaults.standard.set(accelerationNormalized, forKey: Keys.accelerationNorm)
            pushConfigToWorker()
        }
    }

    @Published public var shiftHorizontalScroll: Bool {
        didSet {
            UserDefaults.standard.set(shiftHorizontalScroll, forKey: Keys.shiftHorizontal)
            pushConfigToWorker()
        }
    }

    @Published public var optionTurboScroll: Bool {
        didSet {
            UserDefaults.standard.set(optionTurboScroll, forKey: Keys.optionTurbo)
            pushConfigToWorker()
        }
    }

    @Published public var bypassZoomModifiers: Bool {
        didSet {
            UserDefaults.standard.set(bypassZoomModifiers, forKey: Keys.bypassZoom)
            pushConfigToWorker()
        }
    }

    @Published public private(set) var appRules: [AppScrollRule] = [] {
        didSet {
            if let data = try? JSONEncoder().encode(appRules) {
                UserDefaults.standard.set(data, forKey: Keys.appRules)
            }
            pushAppRulesToWorker()
        }
    }

    @Published public private(set) var activeTargetHz: Int = 240

    private let worker = ScrollPhysicsWorker()
    private var workerThread: Thread?
    private var healthTimer: Timer?

    public var accelerationMultiplier: Double {
        1.0 + min(max(accelerationNormalized, 0.0), 1.0) * 2.5
    }

    public var smoothTauSeconds: Double {
        0.042 + min(max(smoothnessNormalized, 0.0), 1.0) * 0.135
    }

    private init() {
        let ud = UserDefaults.standard
        let initSmooth = ud.object(forKey: Keys.smoothEnabled) != nil ? ud.bool(forKey: Keys.smoothEnabled) : true
        let initReverse = ud.object(forKey: Keys.reverseDirection) != nil ? ud.bool(forKey: Keys.reverseDirection) : false

        self.smoothScrollEnabled = initSmooth
        self.reverseMouseScroll = initReverse
        self.stepPixels = ud.object(forKey: Keys.stepPixels) != nil ? ud.double(forKey: Keys.stepPixels) : 40.0
        self.smoothnessNormalized = ud.object(forKey: Keys.smoothnessNorm) != nil ? ud.double(forKey: Keys.smoothnessNorm) : 0.42
        self.accelerationNormalized = ud.object(forKey: Keys.accelerationNorm) != nil ? ud.double(forKey: Keys.accelerationNorm) : 0.48
        self.shiftHorizontalScroll = ud.object(forKey: Keys.shiftHorizontal) != nil ? ud.bool(forKey: Keys.shiftHorizontal) : true
        self.optionTurboScroll = ud.object(forKey: Keys.optionTurbo) != nil ? ud.bool(forKey: Keys.optionTurbo) : true
        self.bypassZoomModifiers = ud.object(forKey: Keys.bypassZoom) != nil ? ud.bool(forKey: Keys.bypassZoom) : true

        if let data = ud.data(forKey: Keys.appRules),
           let decoded = try? JSONDecoder().decode([AppScrollRule].self, from: data) {
            self.appRules = decoded
        } else if let legacyData = ud.data(forKey: Keys.legacyExcluded),
                  let legacyList = try? JSONDecoder().decode([ExcludedAppEntry].self, from: legacyData) {
            // Seamless migration: preserve global reverseMouseScroll while disabling smooth scroll for migrated apps (e.g. Windows App)
            let migrated = legacyList.map {
                AppScrollRule(
                    bundleID: $0.bundleID,
                    name: $0.name,
                    smoothEnabled: false,
                    reverseDirection: initReverse
                )
            }
            self.appRules = migrated
            if let encoded = try? JSONEncoder().encode(migrated) {
                ud.set(encoded, forKey: Keys.appRules)
            }
            ud.removeObject(forKey: Keys.legacyExcluded)
        }
    }

    public func start() {
        guard workerThread == nil else { return }

        refreshActiveDisplayHz()
        let initialCfg = currentEngineConfig()
        var initialMap: [String: (smooth: Bool, reverse: Bool)] = [:]
        for r in appRules {
            initialMap[r.bundleID] = (r.smoothEnabled, r.reverseDirection)
        }
        let initialFrontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        let bestDisplayID = preferredHighRefreshDisplayID()

        worker.config = initialCfg
        worker.perAppRules = initialMap
        worker.frontmostBundleID = initialFrontBundle

        let ready = DispatchSemaphore(value: 0)
        let w = worker
        let t = Thread {
            w.bindRunLoopAndStart(targetDisplayID: bestDisplayID)
            ready.signal()
            CFRunLoopRun()
        }
        t.name = "com.novadisplay.smoothscroll.240hz"
        t.qualityOfService = .userInteractive
        t.start()
        ready.wait()
        workerThread = t

        setupObserversAndHealthWatchdog()
    }

    /// Adds a per-app override rule; defaults to turning OFF smooth scroll while inheriting current global reverse setting (ideal for Windows App / RDP / Games)
    public func addAppRule(bundleID: String, name: String) {
        guard !bundleID.isEmpty, bundleID != Bundle.main.bundleIdentifier else { return }
        guard !appRules.contains(where: { $0.bundleID == bundleID }) else { return }
        appRules.append(
            AppScrollRule(
                bundleID: bundleID,
                name: name,
                smoothEnabled: false,
                reverseDirection: reverseMouseScroll
            )
        )
    }

    public func setAppRuleSmooth(_ enabled: Bool, for bundleID: String) {
        guard let idx = appRules.firstIndex(where: { $0.bundleID == bundleID }) else { return }
        appRules[idx].smoothEnabled = enabled
    }

    public func setAppRuleReverse(_ reversed: Bool, for bundleID: String) {
        guard let idx = appRules.firstIndex(where: { $0.bundleID == bundleID }) else { return }
        appRules[idx].reverseDirection = reversed
    }

    public func removeAppRule(bundleID: String) {
        appRules.removeAll { $0.bundleID == bundleID }
    }

    public func appIcon(for bundleID: String) -> NSImage? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        return NSWorkspace.shared.icon(forFile: url.path)
    }

    public func candidateRunningApps() -> [ExcludedAppEntry] {
        let existingSet = Set(appRules.map(\.bundleID))
        let selfBundle = Bundle.main.bundleIdentifier ?? "com.puson.novadisplay"
        var seen = Set<String>()
        var result: [ExcludedAppEntry] = []

        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            guard let bid = app.bundleIdentifier,
                  bid != selfBundle,
                  !existingSet.contains(bid),
                  !seen.contains(bid) else { continue }
            seen.insert(bid)
            let title = app.localizedName ?? bid
            result.append(ExcludedAppEntry(bundleID: bid, name: title))
        }
        return result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public func notifyAccessibilityChanged() {
        worker.performAsync { w in
            w.ensureTapHealthyOnWorker()
        }
    }

    private func currentEngineConfig() -> ScrollEngineConfig {
        ScrollEngineConfig(
            smoothEnabled: smoothScrollEnabled,
            reverseDirection: reverseMouseScroll,
            stepPixels: stepPixels,
            smoothTau: smoothTauSeconds,
            maxAcceleration: accelerationMultiplier,
            shiftHorizontal: shiftHorizontalScroll,
            optionTurbo: optionTurboScroll,
            bypassCommandControlZoom: bypassZoomModifiers
        )
    }

    private func pushConfigToWorker(rebuildTapIfNeeded: Bool = false) {
        let cfg = currentEngineConfig()
        worker.performAsync { w in
            w.config = cfg
            if rebuildTapIfNeeded {
                w.ensureTapHealthyOnWorker()
            }
        }
    }

    private func pushAppRulesToWorker() {
        var map: [String: (smooth: Bool, reverse: Bool)] = [:]
        for r in appRules {
            map[r.bundleID] = (r.smoothEnabled, r.reverseDirection)
        }
        let immutableMap = map
        worker.performAsync { w in
            w.perAppRules = immutableMap
            w.ensureTapHealthyOnWorker()
        }
    }

    private func preferredHighRefreshDisplayID() -> CGDirectDisplayID? {
        guard let bestScreen = NSScreen.screens.max(by: { $0.maximumFramesPerSecond < $1.maximumFramesPerSecond })
                ?? NSScreen.main
                ?? NSScreen.screens.first,
              let num = bestScreen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        return num.uint32Value
    }

    public func refreshActiveDisplayHz() {
        let maxDispHz = DisplayManager.shared.displays.map { Int($0.refreshRate.rounded()) }.max() ?? 0
        let maxScreenFPS = NSScreen.screens.map(\.maximumFramesPerSecond).max() ?? 60
        activeTargetHz = max(60, max(maxDispHz, maxScreenFPS))
    }

    private func setupObserversAndHealthWatchdog() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let bid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier ?? ""
            Task { @MainActor [weak self] in
                self?.worker.performAsync { w in
                    w.frontmostBundleID = bid
                }
            }
        }

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.refreshActiveDisplayHz()
                let bestID = self.preferredHighRefreshDisplayID()
                self.worker.performAsync { w in
                    w.rebuildDisplayLinkOnWorker(targetDisplayID: bestID)
                }
            }
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.refreshActiveDisplayHz()
                let bestID = self.preferredHighRefreshDisplayID()
                self.worker.performAsync { w in
                    w.rebuildDisplayLinkOnWorker(targetDisplayID: bestID)
                    w.ensureTapHealthyOnWorker()
                }
            }
        }

        healthTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.refreshActiveDisplayHz()
                self.worker.performAsync { w in
                    w.ensureTapHealthyOnWorker()
                }
            }
        }
    }
}
