import AppKit
import CoreGraphics
import CNovaDisplayBridge
import NovaDisplayShared

@MainActor
public final class DisplayManager: ObservableObject {
    public static let shared = DisplayManager()

    @Published public private(set) var displays: [ManagedDisplayState] = []
    @Published public private(set) var isVirtualAudioDriverInstalled: Bool = NDIsVirtualAudioDriverInstalled()
    @Published public var statusBanner: String?

    private struct PendingColorRevert {
        var remainingSeconds: Int
        let fallbackColorID: UInt32
        let fallbackTimingID: UInt32
        let wasSystemHDR: Bool
    }

    private struct SavedPreHDRMode: Codable {
        let modeNumber: Int32
        let width: Int
        let height: Int
        let isHiDPI: Bool
        let refreshRate: Double
        var adaptedWidth: Int
        var adaptedHeight: Int
        var adaptedRefreshRate: Double
    }

    private let ddcQueue = DispatchQueue(label: "com.novadisplay.ddc.worker", qos: .userInitiated)
    private var pendingDDCWork: [String: DispatchWorkItem] = [:]
    private var pendingDDCGeneration: [String: UInt64] = [:]
    private var softAudioIdleWork: [CGDirectDisplayID: DispatchWorkItem] = [:]
    private var cachedDDCValues: [String: (brightness: Double, contrast: Double, volume: Double, hasVolume: Bool)] = [:]
    private var cachedDDCInputs: [String: (options: [InputSourceOptionDTO], activeCode: UInt16?)] = [:]
    private var ddcPollingUUIDs: Set<String> = []
    private var preMuteDDCVolumes: [String: Double] = [:]
    private var preForceColorModes: [CGDirectDisplayID: (colorID: UInt32, timingID: UInt32)] = [:]
    private var preHDRModes: [String: SavedPreHDRMode] = [:]
    private var pendingHDRActivations: Set<CGDirectDisplayID> = []
    private var pendingColorReverts: [CGDirectDisplayID: PendingColorRevert] = [:]
    private var revertCountdownTimer: Timer?
    private var isObservingReconfig = false

    private init() {
        refreshDisplays(readInitialDDC: true)
        registerScreenNotifications()
    }

    // MARK: - Display Enumeration

    public func forceRefreshAll() {
        cachedDDCValues.removeAll()
        cachedDDCInputs.removeAll()
        refreshDisplays(readInitialDDC: true)
    }

    public func refreshDisplays(readInitialDDC: Bool = false) {
        guard !NDIsDisplaySleepSuspended() else { return }
        var activeIDs = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        if CGGetActiveDisplayList(16, &activeIDs, &count) != .success || count == 0 {
            guard CGGetOnlineDisplayList(16, &activeIDs, &count) == .success else { return }
        }

        let oldMap = Dictionary(uniqueKeysWithValues: displays.map { ($0.displayID, $0) })
        let hasVirtAudioDriver = NDIsVirtualAudioDriverInstalled()
        self.isVirtualAudioDriverInstalled = hasVirtAudioDriver
        var bridgedAnySoftAudioDisplay = false
        var anyDDCVolProbePending = false
        var updated: [ManagedDisplayState] = []

        for i in 0..<Int(count) {
            let did = activeIDs[i]
            let isBuiltin = CGDisplayIsBuiltin(did) != 0
            let isVirtual = CGDisplayVendorNumber(did) == 0xF0F0
            let isMain = CGDisplayIsMain(did) != 0
            let uuid = NDGetDisplayUUIDString(did) ?? "display-\(did)"

            let nsScreen = TransferAndOverlayEngine.screen(for: did)
            let hwName = NDGetDisplayProductName(did)
            let name = nsScreen?.localizedName ?? hwName ?? (isBuiltin ? "Built-in Retina Display" : (isVirtual ? "Nova Virtual Screen" : "External Display \(did)"))

            let maxEDR = Double(nsScreen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1.0)
            let curEDR = Double(nsScreen?.maximumExtendedDynamicRangeColorComponentValue ?? 1.0)

            let currentMode = CGDisplayCopyDisplayMode(did)
            let width = currentMode?.width ?? CGDisplayPixelsWide(did)
            let height = currentMode?.height ?? CGDisplayPixelsHigh(did)
            let pixelWidth = currentMode?.pixelWidth ?? width
            let pixelHeight = currentMode?.pixelHeight ?? height
            let rawHz = currentMode?.refreshRate ?? 0
            let refreshRate = rawHz > 0 ? rawHz : 60.0
            let isHiDPI = pixelWidth > width
            let rotation = Int(CGDisplayRotation(did).rounded())

            var nativeBri: Float = 0.75
            let hasNativeBri = !isVirtual && NDGetNativeBrightness(did, &nativeBri)
            let hasDDC = !isBuiltin && !isVirtual && NDHasDDCService(did)

            let prev = (oldMap[did]?.uuid == uuid) ? oldMap[did] : nil
            let transferParams = TransferAndOverlayEngine.shared.parameters(for: did)
            let xdrEnabled = XDRBoostManager.shared.isBoostEnabled(for: did)
            let xdrFactor = xdrEnabled ? XDRBoostManager.shared.boostFactor(for: did) : max(1.25, min(maxEDR, 1.6))

            let brightnessVal: Double
            if hasNativeBri {
                brightnessVal = Double(nativeBri)
            } else if let prevBri = prev?.brightness {
                brightnessVal = prevBri
            } else if let cached = cachedDDCValues[uuid] {
                brightnessVal = cached.brightness
            } else {
                brightnessVal = 0.75
            }

            let modes = Self.enumerateModes(for: did, currentModeID: currentMode?.ioDisplayModeID)
            let forcedVirtualID = VirtualScreenManager.shared.forcedHiDPIVirtualDisplayID(for: did)

            let colorModes: [ColorModeDTO] = isVirtual ? [] : Self.queryHardwareColorModes(for: did).modes
            let supportsSysHDR = NDDisplaySupportsSystemHDR(did) || (isVirtual && (VirtualScreenManager.shared.activeScreens.first(where: { $0.displayID == did })?.hdr == true))
            let hasEDIDHDR = !isVirtual && NDDisplayHasEDIDHDRSupport(did)
            let hasHDRColorMode = colorModes.contains(where: \.isHDR) || modes.contains(where: \.supportsHDR)
            let supportsForcedHDR = !isBuiltin && !isVirtual && (hasEDIDHDR || hasHDRColorMode)

            var forcedHDRFlag: ObjCBool = false
            let rawHDRActive = NDIsHDRActive(did, &forcedHDRFlag) || (isVirtual && maxEDR > 1.05)
            let hdrActive = rawHDRActive || pendingHDRActivations.contains(did)
            let isForcedHDR = forcedHDRFlag.boolValue

            var autoAdaptedSummary: String? = nil
            var altHDRMode: DisplayModeDTO? = nil
            if let savedPre = loadPreHDRMode(for: uuid) {
                let isAtOrig = (width == savedPre.width && height == savedPre.height &&
                                isHiDPI == savedPre.isHiDPI && abs(refreshRate - savedPre.refreshRate) <= 2.0)
                if hdrActive && !isAtOrig {
                    autoAdaptedSummary = "\(savedPre.width)×\(savedPre.height) @ \(Int(savedPre.refreshRate.rounded()))Hz"
                    if abs(refreshRate - savedPre.refreshRate) <= 2.5 {
                        // Currently in same-Hz adapted HDR (e.g. 2304×1296 @ 240Hz); offer original-res lower-Hz HDR (e.g. 2560×1440 @ 120Hz)
                        altHDRMode = modes
                            .filter { $0.supportsHDR && $0.width == savedPre.width && $0.height == savedPre.height && $0.isHiDPI == savedPre.isHiDPI }
                            .sorted { $0.refreshRate > $1.refreshRate }
                            .first
                    } else {
                        // Currently in original-res lower-Hz HDR (e.g. 2560×1440 @ 120Hz); offer original-Hz adapted HDR (e.g. 2304×1296 @ 240Hz)
                        altHDRMode = modes
                            .filter { $0.supportsHDR && $0.isHiDPI == savedPre.isHiDPI && abs($0.refreshRate - savedPre.refreshRate) <= 2.5 }
                            .first
                    }
                } else if !hdrActive && isAtOrig {
                    clearPreHDRMode(for: uuid)
                }
            }

            let activeSignalSummary: String
            if let curCM = colorModes.first(where: \.isCurrent) {
                activeSignalSummary = curCM.summary
            } else if isBuiltin {
                activeSignalSummary = maxEDR > 1.05 ? "Apple Native XDR / P3" : "Apple Native P3"
            } else if isVirtual {
                activeSignalSummary = supportsSysHDR ? "Virtual BT.2020 HDR10" : "Virtual P3 SDR"
            } else {
                activeSignalSummary = hdrActive ? "HDR Signal" : "SDR Signal"
            }

            let savedDDCVolKey = "NovaDisplay.DDCHasVol.\(uuid)"
            let persistedHasDDCVol: Bool? = UserDefaults.standard.object(forKey: savedDDCVolKey) != nil
                ? UserDefaults.standard.bool(forKey: savedDDCVolKey)
                : nil
            let knownHasDDCVol: Bool? = cachedDDCValues[uuid]?.hasVolume ?? persistedHasDDCVol
            let hasDDCVol = knownHasDDCVol ?? (prev?.supportsDDCVolume ?? false)
            let ddcVolProbePending = hasDDC && (knownHasDDCVol == nil)
            if ddcVolProbePending { anyDDCVolProbePending = true }
            let hasSoftAudio = !isBuiltin && !isVirtual && NDHasDigitalAudioOutput(did)
            let usesVirtDriver = !hasDDCVol && !ddcVolProbePending && hasSoftAudio && hasVirtAudioDriver

            let savedSoftVolKey = "NovaDisplay.SoftVol.\(uuid)"
            let savedSoftMuteKey = "NovaDisplay.SoftMute.\(uuid)"
            let resolvedVolume: Double
            let resolvedMute: Bool
            if hasDDCVol {
                resolvedVolume = prev?.volume ?? cachedDDCValues[uuid]?.volume ?? 0.50
                resolvedMute = prev?.isMuted ?? false
                NDStopSoftwareAudioVolume(did)
            } else if usesVirtDriver {
                if !bridgedAnySoftAudioDisplay {
                    _ = NDConfigureVirtualAudioBridge(did, name)
                    bridgedAnySoftAudioDisplay = true
                }
                var vScalar: Float = 0.65
                var vMuted: ObjCBool = false
                if NDGetVirtualAudioVolume(&vScalar, &vMuted) {
                    resolvedVolume = Double(vScalar)
                    resolvedMute = vMuted.boolValue
                } else {
                    resolvedVolume = prev?.volume ?? 0.65
                    resolvedMute = prev?.isMuted ?? false
                }
            } else if hasSoftAudio && !ddcVolProbePending {
                if let prev = prev, prev.supportsSoftwareVolume {
                    resolvedVolume = prev.volume
                    resolvedMute = prev.isMuted
                } else if UserDefaults.standard.object(forKey: savedSoftVolKey) != nil {
                    resolvedVolume = min(max(UserDefaults.standard.double(forKey: savedSoftVolKey), 0.0), 1.0)
                    resolvedMute = UserDefaults.standard.bool(forKey: savedSoftMuteKey)
                } else {
                    resolvedVolume = 1.0
                    resolvedMute = false
                }
                if NDIsDisplayDefaultAudioOutput(did) && (resolvedVolume < 0.995 || resolvedMute) {
                    _ = NDSetSoftwareAudioVolume(did, Float(resolvedVolume), resolvedMute)
                } else {
                    NDStopSoftwareAudioVolume(did)
                }
            } else {
                resolvedVolume = prev?.volume ?? 0.50
                resolvedMute = prev?.isMuted ?? false
            }

            let isDefAudio = !isBuiltin && !isVirtual && NDIsDisplayDefaultAudioOutput(did)

            let item = ManagedDisplayState(
                displayID: did,
                uuid: uuid,
                name: name,
                isBuiltin: isBuiltin,
                isVirtual: isVirtual,
                isMain: isMain,
                supportsDDC: hasDDC,
                supportsDDCVolume: hasDDCVol,
                supportsSoftwareVolume: hasSoftAudio,
                usesVirtualAudioDriver: usesVirtDriver,
                isDefaultAudioOutput: isDefAudio,
                supportsNativeBrightness: hasNativeBri,
                supportsSystemHDR: supportsSysHDR,
                supportsForcedHDR: supportsForcedHDR,
                isHDREnabled: hdrActive,
                isForcedHDR: isForcedHDR,
                activeColorModeSummary: activeSignalSummary,
                maxPotentialEDR: maxEDR,
                currentEDRHeadroom: curEDR,
                width: width,
                height: height,
                pixelWidth: pixelWidth,
                pixelHeight: pixelHeight,
                refreshRate: refreshRate,
                isHiDPI: isHiDPI,
                rotation: rotation,
                brightness: brightnessVal,
                softDimming: transferParams.softDimming,
                xdrBoostEnabled: xdrEnabled,
                xdrBoostFactor: xdrFactor,
                contrast: prev?.contrast ?? cachedDDCValues[uuid]?.contrast ?? 0.50,
                volume: resolvedVolume,
                isMuted: resolvedMute,
                warmth: transferParams.warmth,
                availableInputs: cachedDDCInputs[uuid]?.options ?? prev?.availableInputs ?? [],
                activeInputCode: cachedDDCInputs[uuid]?.activeCode ?? prev?.activeInputCode,
                forcedHiDPIVirtualID: forcedVirtualID,
                availableModes: modes,
                availableColorModes: colorModes,
                pendingRevertSeconds: pendingColorReverts[did]?.remainingSeconds,
                autoAdaptedFromModeSummary: autoAdaptedSummary,
                alternateAdaptedHDRMode: altHDRMode
            )
            updated.append(item)

            let needsDDCPoll = hasDDC && (cachedDDCValues[uuid] == nil || cachedDDCInputs[uuid] == nil)
            if (readInitialDDC || needsDDCPoll) && hasDDC && !ddcPollingUUIDs.contains(uuid) && CGDisplayIsAsleep(did) == 0 {
                pollInitialDDC(for: did, uuid: uuid)
            }
        }

        if hasVirtAudioDriver && !bridgedAnySoftAudioDisplay && !anyDDCVolProbePending {
            NDDeactivateVirtualAudioBridge()
        }

        // Sort: Main display first, then physical displays, then virtual screens
        updated.sort { a, b in
            if a.isMain != b.isMain { return a.isMain }
            if a.isVirtual != b.isVirtual { return !a.isVirtual }
            return a.displayID < b.displayID
        }

        self.displays = updated
        HotkeyAndOSDManager.shared.updateSwallowFlag(with: updated)
    }

    private func pollInitialDDC(for displayID: CGDirectDisplayID, uuid: String) {
        ddcPollingUUIDs.insert(uuid)
        ddcQueue.async { [weak self] in
            // 1. Read active physical input source (VCP 0x60 + cached Capabilities 0xF3) first (~45ms)
            //    so opening the popover reflects any input switch immediately before fade-in completes.
            var curIn: UInt16 = 0, maxIn: UInt16 = 0
            let okIn = NDReadDDC(displayID, NDVCPCode.inputSource.rawValue, &curIn, &maxIn)
            let capCodes = NDCopyDDCSupportedInputCodes(displayID).map { $0.uint16Value }

            let inputResolved = Self.resolveInputOptions(
                supportedCodes: capCodes,
                okInput: okIn,
                rawCurrent: curIn,
                rawMax: maxIn
            )

            Task { @MainActor [weak self] in
                guard let self = self else { return }
                let inFlightInput = self.pendingDDCWork["\(displayID)-\(NDVCPCode.inputSource.rawValue)"] != nil
                if !inFlightInput && (okIn || self.cachedDDCInputs[uuid] == nil || !capCodes.isEmpty) {
                    let finalInput: (options: [InputSourceOptionDTO], activeCode: UInt16?)
                    if okIn || self.cachedDDCInputs[uuid]?.activeCode == nil {
                        finalInput = inputResolved
                    } else if let prevActive = self.cachedDDCInputs[uuid]?.activeCode {
                        // Preserve previously known active port if VCP 0x60 had a single transient NACK
                        let mergedOpts = inputResolved.options.map {
                            InputSourceOptionDTO(code: $0.code, label: $0.label, isActive: $0.code == prevActive)
                        }
                        finalInput = (mergedOpts, prevActive)
                    } else {
                        finalInput = inputResolved
                    }
                    self.cachedDDCInputs[uuid] = finalInput
                    if let idx = self.displays.firstIndex(where: { $0.displayID == displayID || $0.uuid == uuid }) {
                        self.displays[idx].availableInputs = finalInput.options
                        self.displays[idx].activeInputCode = finalInput.activeCode
                    }
                }
            }

            // 2. Sync live hardware brightness / contrast / volume right after
            var curB: UInt16 = 0, maxB: UInt16 = 100
            let okB = NDReadDDC(displayID, NDVCPCode.brightness.rawValue, &curB, &maxB)

            var curC: UInt16 = 0, maxC: UInt16 = 100
            let okC = NDReadDDC(displayID, NDVCPCode.contrast.rawValue, &curC, &maxC)

            var curV: UInt16 = 0, maxV: UInt16 = 100
            let okV = NDReadDDC(displayID, NDVCPCode.audioVolume.rawValue, &curV, &maxV)

            let bri = okB ? min(max(Double(curB) / Double(max(1, maxB)), 0.0), 1.0) : 0.75
            let con = okC ? min(max(Double(curC) / Double(max(1, maxC)), 0.0), 1.0) : 0.50
            let vol = okV ? min(max(Double(curV) / Double(max(1, maxV)), 0.0), 0.50) : 0.50

            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.ddcPollingUUIDs.remove(uuid)

                let prevCached = self.cachedDDCValues[uuid]
                let finalHasVol = okV || (prevCached?.hasVolume ?? false)
                if okB || okC || okV {
                    let nextBri = okB ? bri : (prevCached?.brightness ?? 0.75)
                    let nextCon = okC ? con : (prevCached?.contrast ?? 0.50)
                    let nextVol = okV ? vol : (prevCached?.volume ?? 0.50)
                    self.cachedDDCValues[uuid] = (nextBri, nextCon, nextVol, finalHasVol)
                    UserDefaults.standard.set(finalHasVol, forKey: "NovaDisplay.DDCHasVol.\(uuid)")
                }

                var needsAudioRoutingRefresh = (prevCached == nil)
                if let idx = self.displays.firstIndex(where: { $0.displayID == displayID || $0.uuid == uuid }) {
                    if okB && !self.displays[idx].supportsNativeBrightness &&
                       self.pendingDDCWork["\(displayID)-\(NDVCPCode.brightness.rawValue)"] == nil {
                        self.displays[idx].brightness = bri
                    }
                    if okC && self.pendingDDCWork["\(displayID)-\(NDVCPCode.contrast.rawValue)"] == nil {
                        self.displays[idx].contrast = con
                    }
                    if okV && self.pendingDDCWork["\(displayID)-\(NDVCPCode.audioVolume.rawValue)"] == nil {
                        self.displays[idx].volume = vol
                        if vol > 0.01 && self.displays[idx].isMuted {
                            self.displays[idx].isMuted = false
                        }
                    }
                    if self.displays[idx].supportsDDCVolume != finalHasVol {
                        self.displays[idx].supportsDDCVolume = finalHasVol
                        needsAudioRoutingRefresh = true
                    }
                }
                if needsAudioRoutingRefresh {
                    self.refreshDisplays()
                }
            }
        }
    }

    public nonisolated static func resolveInputOptions(
        supportedCodes: [UInt16],
        okInput: Bool,
        rawCurrent: UInt16,
        rawMax: UInt16
    ) -> (options: [InputSourceOptionDTO], activeCode: UInt16?) {
        var codes = supportedCodes
        if codes.isEmpty {
            codes = [0x0F, 0x10, 0x11, 0x12, 0x1B]
        }

        var activeCode: UInt16? = nil
        if okInput {
            let lowByte = rawCurrent & 0xFF
            if codes.contains(rawCurrent) {
                activeCode = rawCurrent
            } else if codes.contains(lowByte) {
                activeCode = lowByte
            } else if !codes.isEmpty && rawCurrent >= 1 && Int(rawCurrent) <= codes.count && (Int(rawMax) == codes.count || rawMax <= 8) {
                // MStar / Hisense / INNOCN / Realtek scalers return 1-based index into Capabilities vcp(60(...))
                activeCode = codes[Int(rawCurrent) - 1]
            } else if supportedCodes.isEmpty && lowByte > 0 && rawCurrent > 8 {
                codes.append(lowByte)
                activeCode = lowByte
            }
        }

        let hasDP2 = codes.contains(0x10)
        let hasHDMI2 = codes.contains(0x12)
        let hasExplicitUSBC = codes.contains(0x1B) || codes.contains(0x1C) || codes.contains(0x19)

        let options: [InputSourceOptionDTO] = codes.map { code in
            let label: String
            switch code {
            case 0x01: label = codes.contains(0x02) ? "VGA 1" : "VGA"
            case 0x02: label = "VGA 2"
            case 0x03: label = codes.contains(0x04) ? "DVI 1" : "DVI"
            case 0x04: label = "DVI 2"
            case 0x0F: label = hasDP2 ? "DP 1" : "DP"
            case 0x10: label = hasExplicitUSBC ? "DP 2" : "DP 2 / Type-C"
            case 0x11: label = hasHDMI2 ? "HDMI 1" : "HDMI"
            case 0x12: label = "HDMI 2"
            case 0x13: label = "HDMI 3"
            case 0x14: label = "HDMI 4"
            case 0x19: label = "Thunderbolt"
            case 0x1A: label = "Thunderbolt 2"
            case 0x1B: label = "USB-C"
            case 0x1C: label = "USB-C 2"
            default:   label = String(format: "接口 0x%02X", code)
            }
            return InputSourceOptionDTO(code: code, label: label, isActive: code == activeCode)
        }

        return (options, activeCode)
    }

    // MARK: - Brightness, Soft Dimming, Warmth, Contrast, Volume, Input Controls

    public func setBrightness(_ value: Double, for displayID: CGDirectDisplayID) {
        let clamped = min(max(value, 0.0), 1.0)
        guard let idx = displays.firstIndex(where: { $0.displayID == displayID }) else { return }
        displays[idx].brightness = clamped

        if displays[idx].supportsNativeBrightness {
            _ = NDSetNativeBrightness(displayID, Float(clamped))
        } else if displays[idx].supportsDDC {
            let vcpVal = UInt16((clamped * 100.0).rounded())
            scheduleDDCWrite(displayID: displayID, vcp: .brightness, value: vcpVal)
        } else {
            // Fallback for non-DDC monitors or virtual screens: map brightness directly to Soft Dimming!
            setSoftDimming(1.0 - clamped, for: displayID)
        }
    }

    public func stepBrightness(by delta: Double, for targetDisplayID: CGDirectDisplayID? = nil) -> (displayName: String, level: Double)? {
        let targetID = targetDisplayID ?? activeCursorDisplayID() ?? CGMainDisplayID()
        guard let idx = displays.firstIndex(where: { $0.displayID == targetID }) else { return nil }

        // Smooth hybrid stepping: if already at 0% hardware brightness and stepping down, engage Soft Dimming!
        let curBri = displays[idx].brightness
        let curDim = displays[idx].softDimming

        if delta < 0 && curBri <= 0.01 {
            let newDim = min(max(curDim + (-delta), 0.0), 0.85)
            setSoftDimming(newDim, for: targetID)
            return ("\(displays[idx].name) (极暗护眼)", max(0.0, 1.0 - newDim) * 0.15)
        } else if delta > 0 && curDim > 0.01 {
            let newDim = max(0.0, curDim - delta)
            setSoftDimming(newDim, for: targetID)
            return ("\(displays[idx].name) (极暗护眼)", newDim > 0 ? 0.10 : curBri)
        } else {
            let nextBri = min(max(curBri + delta, 0.0), 1.0)
            setBrightness(nextBri, for: targetID)
            return (displays[idx].name, nextBri)
        }
    }

    public func setSoftDimming(_ dimming: Double, for displayID: CGDirectDisplayID) {
        let clamped = min(max(dimming, 0.0), 0.90)
        if let idx = displays.firstIndex(where: { $0.displayID == displayID }) {
            displays[idx].softDimming = clamped
        }
        var params = TransferAndOverlayEngine.shared.parameters(for: displayID)
        params.softDimming = clamped
        TransferAndOverlayEngine.shared.apply(params, to: displayID)
    }

    public func setWarmth(_ warmth: Double, for displayID: CGDirectDisplayID) {
        let clamped = min(max(warmth, -1.0), 1.0)
        if let idx = displays.firstIndex(where: { $0.displayID == displayID }) {
            displays[idx].warmth = clamped
        }
        var params = TransferAndOverlayEngine.shared.parameters(for: displayID)
        params.warmth = clamped
        TransferAndOverlayEngine.shared.apply(params, to: displayID)
    }

    public func setContrast(_ contrast: Double, for displayID: CGDirectDisplayID) {
        let clamped = min(max(contrast, 0.0), 1.0)
        guard let idx = displays.firstIndex(where: { $0.displayID == displayID }) else { return }
        displays[idx].contrast = clamped

        if displays[idx].supportsDDC {
            let vcpVal = UInt16((clamped * 100.0).rounded())
            scheduleDDCWrite(displayID: displayID, vcp: .contrast, value: vcpVal)
        } else {
            var params = TransferAndOverlayEngine.shared.parameters(for: displayID)
            params.softwareContrast = clamped
            TransferAndOverlayEngine.shared.apply(params, to: displayID)
        }
    }

    public func setVolume(_ volume: Double, for displayID: CGDirectDisplayID) {
        let clamped = min(max(volume, 0.0), 1.0)
        guard let idx = displays.firstIndex(where: { $0.displayID == displayID }) else { return }
        displays[idx].volume = clamped
        if clamped > 0.01 && displays[idx].isMuted {
            displays[idx].isMuted = false
            if displays[idx].supportsDDCVolume {
                scheduleDDCWrite(displayID: displayID, vcp: .audioMute, value: 2)
            }
        }
        if displays[idx].supportsDDCVolume {
            let vcpVal = UInt16((clamped * 100.0).rounded())
            scheduleDDCWrite(displayID: displayID, vcp: .audioVolume, value: vcpVal)
        } else if displays[idx].supportsSoftwareVolume {
            applySoftwareVolumeState(for: idx)
        }
    }

    public func toggleMute(for displayID: CGDirectDisplayID) {
        guard let idx = displays.firstIndex(where: { $0.displayID == displayID }) else { return }
        let nextMute = !displays[idx].isMuted
        displays[idx].isMuted = nextMute
        if displays[idx].supportsDDCVolume {
            // Send BOTH VESA MCCS 0x8D (Mute) and 0x62 (Volume 0 / restore) so monitors without 0x8D (like 27D1U) mute cleanly!
            let uuid = displays[idx].uuid
            if nextMute {
                preMuteDDCVolumes[uuid] = max(0.0625, displays[idx].volume)
                scheduleDDCWrite(displayID: displayID, vcp: .audioMute, value: 1)
                scheduleDDCWrite(displayID: displayID, vcp: .audioVolume, value: 0)
            } else {
                let restoreVol = preMuteDDCVolumes[uuid] ?? max(0.25, displays[idx].volume)
                displays[idx].volume = restoreVol
                scheduleDDCWrite(displayID: displayID, vcp: .audioMute, value: 2)
                scheduleDDCWrite(displayID: displayID, vcp: .audioVolume, value: UInt16((restoreVol * 100.0).rounded()))
            }
        } else if displays[idx].supportsSoftwareVolume {
            applySoftwareVolumeState(for: idx)
        }
    }

    private func applySoftwareVolumeState(for idx: Int) {
        let disp = displays[idx]
        let did = disp.displayID
        UserDefaults.standard.set(disp.volume, forKey: "NovaDisplay.SoftVol.\(disp.uuid)")
        UserDefaults.standard.set(disp.isMuted, forKey: "NovaDisplay.SoftMute.\(disp.uuid)")

        if disp.usesVirtualAudioDriver {
            _ = NDConfigureVirtualAudioBridge(did, disp.name)
            _ = NDSetVirtualAudioVolume(Float(disp.volume), disp.isMuted)
            return
        }

        softAudioIdleWork[did]?.cancel()
        softAudioIdleWork[did] = nil

        let ok = NDSetSoftwareAudioVolume(did, Float(disp.volume), disp.isMuted)
        if !ok && (disp.volume < 0.995 || disp.isMuted) {
            statusBanner = "未安装虚拟声卡驱动时需系统音频捕获权限；建议点击下方「安装免紫标虚拟声卡驱动」"
            return
        }

        // When returned to 100% unmuted for 3s, release the audio tap back to zero-overhead direct passthrough
        if ok && disp.volume >= 0.995 && !disp.isMuted {
            let work = DispatchWorkItem {
                NDStopSoftwareAudioVolume(did)
            }
            softAudioIdleWork[did] = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: work)
        }
    }

    public func installVirtualAudioDriver() {
        let bundleDriverPath = (Bundle.main.resourcePath as NSString?)?.appendingPathComponent("NovaDisplayAudio.driver")
        let siblingDriverPath = Bundle.main.bundleURL
            .deletingLastPathComponent()
            .appendingPathComponent("NovaDisplayAudio.driver")
            .path
        let srcPath: String? = {
            if let bp = bundleDriverPath, FileManager.default.fileExists(atPath: bp) { return bp }
            if FileManager.default.fileExists(atPath: siblingDriverPath) { return siblingDriverPath }
            return nil
        }()

        guard let validSrc = srcPath else {
            statusBanner = "未找到 NovaDisplayAudio.driver 组件，请重新运行编译脚本"
            return
        }

        statusBanner = "请在弹出的系统授权框中验证密码 / Touch ID，完成虚拟音频驱动安装..."
        let escapedSrc = validSrc.replacingOccurrences(of: "'", with: "'\\''")
        let shellCmd = "mkdir -p /Library/Audio/Plug-Ins/HAL && rm -rf /Library/Audio/Plug-Ins/HAL/NovaDisplayAudio.driver && cp -R '\(escapedSrc)' /Library/Audio/Plug-Ins/HAL/NovaDisplayAudio.driver && chown -R root:wheel /Library/Audio/Plug-Ins/HAL/NovaDisplayAudio.driver && chmod -R 755 /Library/Audio/Plug-Ins/HAL/NovaDisplayAudio.driver && killall coreaudiod"
        let osaScript = "do shell script \"\(shellCmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\" with administrator privileges"

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            proc.arguments = ["-e", osaScript]
            let errPipe = Pipe()
            proc.standardError = errPipe
            try? proc.run()
            proc.waitUntilExit()
            let ok = (proc.terminationStatus == 0)

            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if ok {
                    NDStopAllSoftwareAudioVolumes()
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    self.refreshDisplays()
                    _ = NDActivateVirtualAudioAsDefaultOutput()
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    self.refreshDisplays()
                    self.statusBanner = "已安装虚拟声卡驱动！紫色录音图标已永久消除，系统原生音量滑块已就绪"
                } else {
                    self.statusBanner = "虚拟声卡驱动安装已取消或未授权"
                }
            }
        }
    }

    public func switchInputSource(code: UInt16, label: String, for displayID: CGDirectDisplayID) {
        let dispUUID = displays.first(where: { $0.displayID == displayID })?.uuid ?? (NDGetDisplayUUIDString(displayID) ?? "display-\(displayID)")
        if let idx = displays.firstIndex(where: { $0.displayID == displayID }) {
            let updatedOpts = displays[idx].availableInputs.map {
                InputSourceOptionDTO(code: $0.code, label: $0.label, isActive: $0.code == code)
            }
            displays[idx].availableInputs = updatedOpts
            displays[idx].activeInputCode = code
            cachedDDCInputs[dispUUID] = (updatedOpts, code)
        }
        scheduleDDCWrite(displayID: displayID, vcp: .inputSource, value: code)
        statusBanner = "已向显示器发送切换输入源指令：\(label)"

        // Re-sync actual hardware active input after 2.2s in case target port had no signal
        ddcQueue.asyncAfter(deadline: .now() + 2.2) { [weak self] in
            var curIn: UInt16 = 0, maxIn: UInt16 = 0
            guard NDReadDDC(displayID, NDVCPCode.inputSource.rawValue, &curIn, &maxIn) else { return }
            let capCodes = NDCopyDDCSupportedInputCodes(displayID).map { $0.uint16Value }
            let resolved = Self.resolveInputOptions(supportedCodes: capCodes, okInput: true, rawCurrent: curIn, rawMax: maxIn)
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.cachedDDCInputs[dispUUID] = resolved
                if let idx = self.displays.firstIndex(where: { $0.uuid == dispUUID }) {
                    self.displays[idx].availableInputs = resolved.options
                    self.displays[idx].activeInputCode = resolved.activeCode
                }
            }
        }
    }

    public func switchInputSource(_ source: DisplayInputSource, for displayID: CGDirectDisplayID) {
        // If user passes "usbc" on an MCCS 2.2 monitor whose USB-C port is 0x10 instead of 0x1B, smart-remap!
        if let disp = displays.first(where: { $0.displayID == displayID }), !disp.availableInputs.isEmpty {
            if let exact = disp.availableInputs.first(where: { $0.code == source.rawValue }) {
                switchInputSource(code: exact.code, label: exact.label, for: displayID)
                return
            }
            if source == .usbC, let typeCMapped = disp.availableInputs.first(where: { $0.code == 0x10 }) {
                switchInputSource(code: typeCMapped.code, label: typeCMapped.label, for: displayID)
                return
            }
        }
        switchInputSource(code: source.rawValue, label: source.label, for: displayID)
    }

    public func setXDRBoost(enabled: Bool, factor: Double, for displayID: CGDirectDisplayID) {
        guard let idx = displays.firstIndex(where: { $0.displayID == displayID }) else { return }
        let maxEDR = max(1.5, displays[idx].maxPotentialEDR)
        let clamped = min(max(factor, 1.0), maxEDR)
        displays[idx].xdrBoostEnabled = enabled
        displays[idx].xdrBoostFactor = clamped

        if enabled {
            // Push hardware backlight to 100% first so mini-LED full range opens cleanly
            if displays[idx].supportsNativeBrightness && displays[idx].brightness < 0.98 {
                setBrightness(1.0, for: displayID)
            }
            XDRBoostManager.shared.setXDRBoost(enabled: true, factor: clamped, for: displayID)
        } else {
            XDRBoostManager.shared.disableXDRBoost(for: displayID)
        }
    }

    // MARK: - HDR, Forced HDR (240Hz Hardware PQ Override) & Connection Color Modes

    private func loadPreHDRMode(for uuid: String) -> SavedPreHDRMode? {
        if let mem = preHDRModes[uuid] { return mem }
        let key = "NovaDisplay.PreHDRMode.\(uuid)"
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode(SavedPreHDRMode.self, from: data) else {
            return nil
        }
        preHDRModes[uuid] = decoded
        return decoded
    }

    private func savePreHDRMode(_ saved: SavedPreHDRMode, for uuid: String) {
        preHDRModes[uuid] = saved
        if let data = try? JSONEncoder().encode(saved) {
            UserDefaults.standard.set(data, forKey: "NovaDisplay.PreHDRMode.\(uuid)")
        }
    }

    private func clearPreHDRMode(for uuid: String) {
        preHDRModes.removeValue(forKey: uuid)
        UserDefaults.standard.removeObject(forKey: "NovaDisplay.PreHDRMode.\(uuid)")
    }

    @discardableResult
    public func setHDR(
        enabled: Bool,
        forceSignal: Bool = false,
        skipConfirmTimer: Bool = false,
        for displayID: CGDirectDisplayID
    ) -> Bool {
        let (modes, curColor, curTiming) = Self.queryHardwareColorModes(for: displayID)
        let sysSupported = NDDisplaySupportsSystemHDR(displayID)
        let dispIdx = displays.firstIndex(where: { $0.displayID == displayID })

        if enabled {
            if sysSupported && !forceSignal {
                cancelPendingRevert(for: displayID)
                if let idx = dispIdx { displays[idx].isHDREnabled = true }
                let ok = NDSetSystemHDREnabled(displayID, true)
                if !ok, let idx = displays.firstIndex(where: { $0.displayID == displayID }) {
                    displays[idx].isHDREnabled = false
                }
                statusBanner = ok ? "已开启 macOS 原生 HDR 模式" : "开启系统 HDR 失败"
                scheduleDelayedRefresh(0.35)
                return ok
            }

            // 1. Try direct SkyLight / Hardware HDR OutputMode at the current resolution & refresh rate
            let hdrCandidates = modes.filter(\.isHDR).sorted { a, b in
                if (a.eotf == 2) != (b.eotf == 2) { return a.eotf == 2 }
                let aRGB = (a.encodingLabel == "RGB")
                let bRGB = (b.encodingLabel == "RGB")
                if aRGB != bRGB { return aRGB }
                if a.depth != b.depth { return a.depth > b.depth }
                return (a.rangeLabel == "全范围") && (b.rangeLabel != "全范围")
            }

            if let bestHDR = hdrCandidates.first {
                let curIsHDR = modes.first(where: \.isCurrent)?.isHDR ?? false
                if !curIsHDR && curColor != 0 && curTiming != 0 {
                    preForceColorModes[displayID] = (curColor, curTiming)
                }
                let wasSysHDR = NDIsHDRActive(displayID, nil)
                let targetTiming = bestHDR.digitalOutTimingID != 0 ? bestHDR.digitalOutTimingID : curTiming

                if let idx = dispIdx { displays[idx].isHDREnabled = true }
                let ok = NDApplyDigitalOutColorMode(displayID, bestHDR.digitalOutColorID, targetTiming, true)
                if ok {
                    if !skipConfirmTimer && curColor != 0 && targetTiming != 0 && curColor != bestHDR.digitalOutColorID {
                        startPendingRevert(
                            for: displayID,
                            fallbackColorID: curColor,
                            fallbackTimingID: targetTiming,
                            wasSystemHDR: wasSysHDR
                        )
                    }
                    statusBanner = "已开启硬件 HDR 信号：\(bestHDR.summary)"
                    scheduleDelayedRefresh(0.35)
                    return true
                }
            }

            // 2. Current mode exceeds Apple Silicon DCP HDR scaler ceiling (e.g. 2560×1440 HiDPI 5K@240Hz on M4):
            //    Auto-adapt to the highest-resolution SAME-refresh-rate HiDPI HDR mode (e.g. 2304×1296 HiDPI @ 240Hz),
            //    or same-resolution 120Hz HDR mode, and remember current mode so turning HDR off restores it automatically!
            let curCGMode = CGDisplayCopyDisplayMode(displayID)
            let allModes = Self.enumerateModes(for: displayID, currentModeID: curCGMode?.ioDisplayModeID)
            let curW = curCGMode?.width ?? CGDisplayPixelsWide(displayID)
            let curH = curCGMode?.height ?? CGDisplayPixelsHigh(displayID)
            let curPW = curCGMode?.pixelWidth ?? curW
            let curHiDPI = curPW > curW
            let rawHz = curCGMode?.refreshRate ?? 60.0
            let curHz = rawHz > 0 ? rawHz : 60.0

            let sameRateHiDPI = allModes.first(where: {
                $0.supportsHDR && $0.isHiDPI == curHiDPI && abs($0.refreshRate - curHz) <= 2.5
            })
            let sameResHighHz = allModes
                .filter { $0.supportsHDR && $0.width == curW && $0.height == curH && $0.isHiDPI == curHiDPI }
                .sorted { $0.refreshRate > $1.refreshRate }
                .first
            let anyHDR = allModes.first(where: { $0.supportsHDR && $0.isHiDPI == curHiDPI })
                ?? allModes.first(where: \.supportsHDR)

            if let targetHDRMode = sameRateHiDPI ?? sameResHighHz ?? anyHDR {
                return activateAdaptiveHDRMode(targetHDRMode, for: displayID)
            }

            if let idx = displays.firstIndex(where: { $0.displayID == displayID }) {
                displays[idx].isHDREnabled = false
            }
            statusBanner = "未检测到任何支持硬件 HDR 的分辨率或刷新率档位"
            scheduleDelayedRefresh(0.35)
            return false
        } else {
            cancelPendingRevert(for: displayID)
            pendingHDRActivations.remove(displayID)
            let dispUUID = displays.first(where: { $0.displayID == displayID })?.uuid ?? (NDGetDisplayUUIDString(displayID) ?? "display-\(displayID)")
            if let idx = dispIdx {
                displays[idx].isHDREnabled = false
                displays[idx].isForcedHDR = false
                displays[idx].autoAdaptedFromModeSummary = nil
                displays[idx].alternateAdaptedHDRMode = nil
            }

            var isForced: ObjCBool = false
            _ = NDIsHDRActive(displayID, &isForced)
            _ = NDSetSystemHDREnabled(displayID, false)

            if isForced.boolValue || preForceColorModes[displayID] != nil {
                let saved = preForceColorModes.removeValue(forKey: displayID)
                var targetSDRColorID: UInt32 = 0
                if let saved = saved, saved.timingID == curTiming,
                   modes.contains(where: { $0.digitalOutColorID == saved.colorID && !$0.isHDR }) {
                    targetSDRColorID = saved.colorID
                } else {
                    let sdrCandidates = modes.filter { !$0.isHDR }.sorted { a, b in
                        let aRGB = (a.encodingLabel == "RGB")
                        let bRGB = (b.encodingLabel == "RGB")
                        if aRGB != bRGB { return aRGB }
                        if a.depth != b.depth { return a.depth > b.depth }
                        return (a.rangeLabel == "全范围") && (b.rangeLabel != "全范围")
                    }
                    targetSDRColorID = sdrCandidates.first?.digitalOutColorID ?? 0
                }
                if targetSDRColorID != 0 && curTiming != 0 {
                    _ = NDApplyDigitalOutColorMode(displayID, targetSDRColorID, curTiming, false)
                }
            }

            // If we auto-adapted from an SDR-only scaled mode (like 2560×1440 HiDPI @ 240Hz), restore it automatically!
            if let savedPre = loadPreHDRMode(for: dispUUID) {
                clearPreHDRMode(for: dispUUID)
                let allModes = Self.enumerateModes(for: displayID, currentModeID: nil)
                if let restoreMode = allModes.first(where: { $0.modeNumber == savedPre.modeNumber }) ??
                    allModes.first(where: {
                        $0.width == savedPre.width &&
                        $0.height == savedPre.height &&
                        $0.isHiDPI == savedPre.isHiDPI &&
                        abs($0.refreshRate - savedPre.refreshRate) <= 2.0
                    }) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                        guard let self = self else { return }
                        let restored = self.applyDisplayModeInternal(restoreMode, for: displayID)
                        self.statusBanner = restored
                            ? "已关闭 HDR 并自动恢复至 \(restoreMode.width)×\(restoreMode.height) @ \(Int(restoreMode.refreshRate.rounded()))Hz"
                            : "已关闭 HDR 并恢复标准 SDR 色彩显示"
                        self.scheduleDelayedRefresh(0.35)
                    }
                    return true
                }
            }

            statusBanner = "已关闭 HDR 并恢复标准 SDR 色彩显示"
            scheduleDelayedRefresh(0.35)
            return true
        }
    }

    @discardableResult
    private func activateAdaptiveHDRMode(_ targetMode: DisplayModeDTO, for displayID: CGDirectDisplayID) -> Bool {
        let curCG = CGDisplayCopyDisplayMode(displayID)
        let curW = curCG?.width ?? CGDisplayPixelsWide(displayID)
        let curH = curCG?.height ?? CGDisplayPixelsHigh(displayID)
        let curPW = curCG?.pixelWidth ?? curW
        let curHiDPI = curPW > curW
        let rawHz = curCG?.refreshRate ?? 60.0
        let curHz = rawHz > 0 ? rawHz : 60.0
        let curModeNum = curCG?.ioDisplayModeID ?? -1

        let dispUUID = displays.first(where: { $0.displayID == displayID })?.uuid ?? (NDGetDisplayUUIDString(displayID) ?? "display-\(displayID)")
        let existingPre = loadPreHDRMode(for: dispUUID)
        let createdNewPre: Bool
        if var existing = existingPre {
            existing.adaptedWidth = targetMode.width
            existing.adaptedHeight = targetMode.height
            existing.adaptedRefreshRate = targetMode.refreshRate
            savePreHDRMode(existing, for: dispUUID)
            createdNewPre = false
        } else {
            let saved = SavedPreHDRMode(
                modeNumber: curModeNum,
                width: curW,
                height: curH,
                isHiDPI: curHiDPI,
                refreshRate: curHz,
                adaptedWidth: targetMode.width,
                adaptedHeight: targetMode.height,
                adaptedRefreshRate: targetMode.refreshRate
            )
            savePreHDRMode(saved, for: dispUUID)
            createdNewPre = true
        }

        let origSummary: String = {
            if let p = loadPreHDRMode(for: dispUUID) {
                return "\(p.width)×\(p.height) @ \(Int(p.refreshRate.rounded()))Hz"
            }
            return "\(curW)×\(curH) @ \(Int(curHz.rounded()))Hz"
        }()

        cancelPendingRevert(for: displayID)
        pendingHDRActivations.insert(displayID)
        if let idx = displays.firstIndex(where: { $0.displayID == displayID }) {
            displays[idx].isHDREnabled = true
            displays[idx].autoAdaptedFromModeSummary = origSummary
        }

        guard applyDisplayModeInternal(targetMode, for: displayID) else {
            pendingHDRActivations.remove(displayID)
            if createdNewPre { clearPreHDRMode(for: dispUUID) }
            if let idx = displays.firstIndex(where: { $0.displayID == displayID }) {
                displays[idx].isHDREnabled = false
                displays[idx].autoAdaptedFromModeSummary = nil
            }
            statusBanner = "切换至 \(targetMode.width)×\(targetMode.height) @ \(Int(targetMode.refreshRate.rounded()))Hz 失败"
            return false
        }

        let targetHzInt = Int(targetMode.refreshRate.rounded())
        statusBanner = "正在激活 \(targetMode.width)×\(targetMode.height) @ \(targetHzInt)Hz 原生满血 HDR..."

        // Multi-stage activation handles fast (150ms) and DSC link-retraining (600-900ms) monitors reliably
        let tryEnableHDR: () -> Bool = {
            if NDIsHDRActive(displayID, nil) { return true }
            if NDSetSystemHDREnabled(displayID, true) { return true }
            let (cModes, _, cTiming) = Self.queryHardwareColorModes(for: displayID)
            if let best = cModes.first(where: { $0.eotf == 2 }) ?? cModes.first(where: \.isHDR) {
                let t = best.digitalOutTimingID != 0 ? best.digitalOutTimingID : cTiming
                return NDApplyDigitalOutColorMode(displayID, best.digitalOutColorID, t, true)
            }
            return NDIsHDRActive(displayID, nil)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [weak self] in
            guard let self = self, self.pendingHDRActivations.contains(displayID) else { return }
            if tryEnableHDR() {
                self.pendingHDRActivations.remove(displayID)
                self.statusBanner = "已开启 \(targetMode.width)×\(targetMode.height) @ \(targetHzInt)Hz 原生 HDR（关闭开关自动恢复 \(origSummary)）"
                self.refreshDisplays()
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.58) { [weak self] in
            guard let self = self, self.pendingHDRActivations.contains(displayID) else { return }
            if tryEnableHDR() {
                self.pendingHDRActivations.remove(displayID)
                self.statusBanner = "已开启 \(targetMode.width)×\(targetMode.height) @ \(targetHzInt)Hz 原生 HDR（关闭开关自动恢复 \(origSummary)）"
                self.refreshDisplays()
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.98) { [weak self] in
            guard let self = self, self.pendingHDRActivations.contains(displayID) else { return }
            let ok = tryEnableHDR()
            self.pendingHDRActivations.remove(displayID)
            self.statusBanner = ok
                ? "已开启 \(targetMode.width)×\(targetMode.height) @ \(targetHzInt)Hz 原生 HDR（关闭开关自动恢复 \(origSummary)）"
                : "已切至 \(targetMode.width)×\(targetMode.height) @ \(targetHzInt)Hz，请再点一次开启 HDR"
            self.refreshDisplays()
        }

        return true
    }

    @discardableResult
    public func toggleHDR(skipConfirmTimer: Bool = false, for targetDisplayID: CGDirectDisplayID? = nil) -> (displayName: String, enabled: Bool)? {
        let did = targetDisplayID ?? activeCursorDisplayID() ?? CGMainDisplayID()
        guard let disp = displays.first(where: { $0.displayID == did }), disp.supportsAnyHDR else {
            return nil
        }
        let next = !disp.isHDREnabled
        let ok = setHDR(enabled: next, forceSignal: !disp.supportsSystemHDR, skipConfirmTimer: skipConfirmTimer, for: did)
        return ok ? (disp.name, next) : nil
    }

    /// Switches a high-refresh (e.g. 240Hz) external monitor down to 120Hz (or highest HDR-capable Hz) at the SAME logical resolution
    /// and immediately activates native macOS EDR / System HDR (remembering the 240Hz mode to restore when HDR is turned off).
    @discardableResult
    public func switchToNativeHDRMode(for displayID: CGDirectDisplayID) -> Bool {
        guard let disp = displays.first(where: { $0.displayID == displayID }) else { return false }
        let allModes = Self.enumerateModes(for: displayID, currentModeID: nil)
        let sameGeoHDR = allModes
            .filter { $0.supportsHDR && $0.width == disp.width && $0.height == disp.height && $0.isHiDPI == disp.isHiDPI }
            .sorted { $0.refreshRate > $1.refreshRate }
        let sameGeo = allModes.filter { $0.width == disp.width && $0.height == disp.height && $0.isHiDPI == disp.isHiDPI }
        let pool = sameGeo.isEmpty ? allModes.filter { $0.isHiDPI == disp.isHiDPI } : sameGeo

        let preferred = sameGeoHDR.first
            ?? pool.first(where: { abs($0.refreshRate - 120.0) <= 2.5 })
            ?? pool.first(where: { $0.refreshRate >= 95.0 && $0.refreshRate <= 145.0 })
            ?? pool.first(where: { abs($0.refreshRate - 60.0) <= 2.0 })

        guard let targetMode = preferred else {
            statusBanner = "未找到可用于原生 HDR 的 120Hz / 60Hz 模式"
            return false
        }

        return activateAdaptiveHDRMode(targetMode, for: displayID)
    }

    /// Quick-switches between same-Hz adapted HDR (e.g. 2304×1296 @ 240Hz) and original-res HDR (e.g. 2560×1440 @ 120Hz)
    /// while preserving the original pre-HDR mode (2560×1440 @ 240Hz) for automatic restore when HDR is turned off.
    @discardableResult
    public func switchToAlternateAdaptedHDRMode(for displayID: CGDirectDisplayID) -> Bool {
        guard let disp = displays.first(where: { $0.displayID == displayID }),
              let alt = disp.alternateAdaptedHDRMode else {
            return false
        }
        return activateAdaptiveHDRMode(alt, for: displayID)
    }

    @discardableResult
    public func applyHardwareColorMode(
        _ mode: ColorModeDTO,
        skipConfirmTimer: Bool = false,
        for displayID: CGDirectDisplayID
    ) -> Bool {
        let (_, curColor, curTiming) = Self.queryHardwareColorModes(for: displayID)
        let targetTiming = mode.digitalOutTimingID != 0 ? mode.digitalOutTimingID : curTiming
        guard targetTiming != 0 else { return false }

        let wasSysHDR = NDIsHDRActive(displayID, nil)
        if mode.isHDR && curColor != 0 {
            preForceColorModes[displayID] = (curColor, targetTiming)
        }

        let ok = NDApplyDigitalOutColorMode(displayID, mode.digitalOutColorID, targetTiming, mode.isHDR)
        if ok {
            if !skipConfirmTimer && curColor != 0 && curColor != mode.digitalOutColorID {
                startPendingRevert(
                    for: displayID,
                    fallbackColorID: curColor,
                    fallbackTimingID: targetTiming,
                    wasSystemHDR: wasSysHDR
                )
            }
            statusBanner = "已应用底层连接色彩格式：\(mode.summary)"
            scheduleDelayedRefresh(0.4)
        } else {
            statusBanner = "切换底层连接色彩格式失败"
        }
        return ok
    }

    public func confirmColorModeChange(for displayID: CGDirectDisplayID) {
        cancelPendingRevert(for: displayID)
        if let idx = displays.firstIndex(where: { $0.displayID == displayID }) {
            displays[idx].pendingRevertSeconds = nil
        }
        statusBanner = "已确认保留当前显示色彩与 HDR 信号配置"
    }

    public func revertColorModeChange(for displayID: CGDirectDisplayID) {
        guard let pending = pendingColorReverts.removeValue(forKey: displayID) else { return }
        stopRevertTimerIfIdle()
        if let idx = displays.firstIndex(where: { $0.displayID == displayID }) {
            displays[idx].pendingRevertSeconds = nil
        }
        _ = NDApplyDigitalOutColorMode(displayID, pending.fallbackColorID, pending.fallbackTimingID, pending.wasSystemHDR)
        _ = NDSetSystemHDREnabled(displayID, pending.wasSystemHDR)
        statusBanner = "已自动还原至切换前的安全色彩模式"
        scheduleDelayedRefresh(0.4)
    }

    private func startPendingRevert(
        for displayID: CGDirectDisplayID,
        fallbackColorID: UInt32,
        fallbackTimingID: UInt32,
        wasSystemHDR: Bool
    ) {
        pendingColorReverts[displayID] = PendingColorRevert(
            remainingSeconds: 15,
            fallbackColorID: fallbackColorID,
            fallbackTimingID: fallbackTimingID,
            wasSystemHDR: wasSystemHDR
        )
        if let idx = displays.firstIndex(where: { $0.displayID == displayID }) {
            displays[idx].pendingRevertSeconds = 15
        }
        guard revertCountdownTimer == nil else { return }
        revertCountdownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tickPendingReverts()
            }
        }
    }

    private func tickPendingReverts() {
        var expired: [CGDirectDisplayID] = []
        for (did, var rev) in pendingColorReverts {
            rev.remainingSeconds -= 1
            if rev.remainingSeconds <= 0 {
                expired.append(did)
            } else {
                pendingColorReverts[did] = rev
                if let idx = displays.firstIndex(where: { $0.displayID == did }) {
                    displays[idx].pendingRevertSeconds = rev.remainingSeconds
                }
            }
        }
        for did in expired {
            revertColorModeChange(for: did)
        }
        stopRevertTimerIfIdle()
    }

    private func cancelPendingRevert(for displayID: CGDirectDisplayID) {
        pendingColorReverts.removeValue(forKey: displayID)
        if let idx = displays.firstIndex(where: { $0.displayID == displayID }) {
            displays[idx].pendingRevertSeconds = nil
        }
        stopRevertTimerIfIdle()
    }

    private func stopRevertTimerIfIdle() {
        if pendingColorReverts.isEmpty {
            revertCountdownTimer?.invalidate()
            revertCountdownTimer = nil
        }
    }

    private func scheduleDelayedRefresh(_ delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.refreshDisplays()
        }
    }

    // MARK: - Resolution & Forced HiDPI

    @discardableResult
    public func applyDisplayMode(_ modeDTO: DisplayModeDTO, for displayID: CGDirectDisplayID) -> Bool {
        if let disp = displays.first(where: { $0.displayID == displayID }) {
            clearPreHDRMode(for: disp.uuid)
        }
        return applyDisplayModeInternal(modeDTO, for: displayID)
    }

    @discardableResult
    private func applyDisplayModeInternal(_ modeDTO: DisplayModeDTO, for displayID: CGDirectDisplayID) -> Bool {
        let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        guard let cgModes = CGDisplayCopyAllDisplayModes(displayID, opts) as? [CGDisplayMode] else { return false }

        let target = cgModes.first(where: { $0.ioDisplayModeID == modeDTO.modeNumber }) ??
                     cgModes.first(where: {
                         $0.width == modeDTO.width &&
                         $0.height == modeDTO.height &&
                         ($0.pixelWidth > $0.width) == modeDTO.isHiDPI &&
                         abs(($0.refreshRate > 0 ? $0.refreshRate : 60.0) - modeDTO.refreshRate) < 1.5
                     })

        guard let chosen = target else { return false }

        var configRef: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configRef) == .success, let config = configRef else { return false }

        if CGConfigureDisplayWithDisplayMode(config, displayID, chosen, nil) == .success {
            let ok = CGCompleteDisplayConfiguration(config, .forSession) == .success
            if ok {
                LayoutProtectionManager.shared.refreshLockedSnapshot()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    self?.refreshDisplays()
                }
            }
            return ok
        } else {
            CGCancelDisplayConfiguration(config)
            return false
        }
    }

    public func toggleForcedHiDPI(for displayID: CGDirectDisplayID) {
        guard let disp = displays.first(where: { $0.displayID == displayID }) else { return }
        if VirtualScreenManager.shared.forcedHiDPIVirtualDisplayID(for: displayID) != nil {
            VirtualScreenManager.shared.disableForcedHiDPI(for: displayID)
            statusBanner = "已关闭「\(disp.name)」的虚拟强制 HiDPI"
        } else {
            if VirtualScreenManager.shared.enableForcedHiDPI(for: displayID, displayName: disp.name) != nil {
                statusBanner = "已为「\(disp.name)」启用 2x Retina 强制 HiDPI 渲染（按 ⌃⌥⌘R 可随时一键复原）"
            } else {
                statusBanner = "创建强制 HiDPI 虚拟屏失败"
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.refreshDisplays()
        }
    }

    // MARK: - Emergency Safety Reset (⌃⌥⌘R)

    public func panicResetAll() {
        for did in Array(pendingColorReverts.keys) {
            revertColorModeChange(for: did)
        }
        for disp in displays where !disp.isBuiltin && !disp.isVirtual {
            if disp.isHDREnabled || disp.isForcedHDR || preForceColorModes[disp.displayID] != nil {
                _ = setHDR(enabled: false, skipConfirmTimer: true, for: disp.displayID)
            }
        }
        NDStopAllSoftwareAudioVolumes()
        for i in displays.indices where displays[i].usesSoftwareVolume {
            displays[i].volume = 1.0
            displays[i].isMuted = false
            UserDefaults.standard.set(1.0, forKey: "NovaDisplay.SoftVol.\(displays[i].uuid)")
            UserDefaults.standard.set(false, forKey: "NovaDisplay.SoftMute.\(displays[i].uuid)")
        }
        XDRBoostManager.shared.disableAll()
        TransferAndOverlayEngine.shared.resetAll()
        VirtualScreenManager.shared.removeAll()
        PiPStreamManager.shared.disableAllClickThrough()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.refreshDisplays()
            self?.statusBanner = "已执行安全重置：HDR/色彩信号、曲线、遮罩、XDR 与虚拟镜像已全部恢复默认"
        }
    }

    // MARK: - Helpers

    /// Returns the external display currently selected as macOS Default Audio Output Device (if any).
    /// Strictly returns nil when audio output is MacBook speakers, USB Audio, Bluetooth AirPods, or headphones.
    public func preferredVolumeTargetDisplayID() -> CGDirectDisplayID? {
        for disp in displays where !disp.isBuiltin && !disp.isVirtual && disp.supportsVolumeControl {
            if NDIsDisplayDefaultAudioOutput(disp.displayID) {
                return disp.displayID
            }
        }
        return nil
    }

    public func activeCursorDisplayID() -> CGDirectDisplayID? {
        let mouseLoc = NSEvent.mouseLocation
        for screen in NSScreen.screens where screen.frame.contains(mouseLoc) {
            if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                return num.uint32Value
            }
        }
        return displays.first?.displayID
    }

    private func scheduleDDCWrite(displayID: CGDirectDisplayID, vcp: NDVCPCode, value: UInt16) {
        let key = "\(displayID)-\(vcp.rawValue)"
        pendingDDCWork[key]?.cancel()
        let gen = (pendingDDCGeneration[key] ?? 0) &+ 1
        pendingDDCGeneration[key] = gen

        let work = DispatchWorkItem { [weak self] in
            _ = NDWriteDDC(displayID, vcp.rawValue, value)
            Task { @MainActor [weak self] in
                if self?.pendingDDCGeneration[key] == gen {
                    self?.pendingDDCWork.removeValue(forKey: key)
                }
            }
        }
        pendingDDCWork[key] = work
        ddcQueue.asyncAfter(deadline: .now() + 0.065, execute: work)
    }

    public static func queryHardwareColorModes(
        for displayID: CGDirectDisplayID
    ) -> (modes: [ColorModeDTO], activeColorID: UInt32, activeTimingID: UInt32) {
        var curColorID: UInt32 = 0
        var curTimingID: UInt32 = 0
        let rawList = NDCopyAvailableColorModes(displayID, &curColorID, &curTimingID)

        let mapped: [ColorModeDTO] = rawList.map { m in
            let enc: String
            switch m.pixelEncoding {
            case 0: enc = "RGB"
            case 1: enc = "YCbCr 4:4:4"
            case 2: enc = "YCbCr 4:2:2"
            case 3: enc = "YCbCr 4:2:0"
            default: enc = "Enc(\(m.pixelEncoding))"
            }

            let rng = (m.dynamicRange == 1) ? "全范围" : "有限范围"

            let col: String
            switch m.colorimetry {
            case 9: col = "BT.2020"
            case 7: col = "BT.2020 YCC"
            case 10: col = "P3/sRGB"
            case 1, 2: col = "BT.709"
            default: col = "C\(m.colorimetry)"
            }

            let eotfText: String
            switch m.eotf {
            case 0: eotfText = "SDR"
            case 1: eotfText = "HDR Gamma"
            case 2: eotfText = "HDR10"
            case 3: eotfText = "HLG"
            default: eotfText = "EOTF(\(m.eotf))"
            }

            let isHDR = m.eotf >= 1
            let summary = "\(m.depth)-bit · \(eotfText) · \(enc) · \(rng)"

            return ColorModeDTO(
                colorElementID: m.colorElementID,
                digitalOutColorID: m.digitalOutColorID,
                digitalOutTimingID: m.digitalOutTimingID,
                depth: Int(m.depth),
                encodingLabel: enc,
                rangeLabel: rng,
                colorimetryLabel: col,
                eotf: Int(m.eotf),
                eotfLabel: eotfText,
                isHDR: isHDR,
                isCurrent: m.isCurrent,
                summary: summary
            )
        }

        let sorted = mapped.sorted { a, b in
            if a.isHDR != b.isHDR { return !a.isHDR && b.isHDR }
            let aRGB = (a.encodingLabel == "RGB")
            let bRGB = (b.encodingLabel == "RGB")
            if aRGB != bRGB { return aRGB }
            if a.depth != b.depth { return a.depth > b.depth }
            if (a.rangeLabel == "全范围") != (b.rangeLabel == "全范围") { return a.rangeLabel == "全范围" }
            return a.digitalOutColorID < b.digitalOutColorID
        }

        return (sorted, curColorID, curTimingID)
    }

    public static func enumerateModes(for displayID: CGDirectDisplayID, currentModeID: Int32?) -> [DisplayModeDTO] {
        let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        guard let rawModes = CGDisplayCopyAllDisplayModes(displayID, opts) as? [CGDisplayMode] else {
            return []
        }

        let isBuiltin = CGDisplayIsBuiltin(displayID) != 0
        let isVirtual = CGDisplayVendorNumber(displayID) == 0xF0F0
        let builtinOrVirtualHDR = (isBuiltin || isVirtual) ? NDDisplaySupportsSystemHDR(displayID) : false

        var dedup: [String: DisplayModeDTO] = [:]
        for m in rawModes where m.isUsableForDesktopGUI() {
            let w = m.width
            let h = m.height
            guard w >= 800, h >= 500 else { continue }
            let pw = m.pixelWidth
            let ph = m.pixelHeight
            let isHiDPI = pw > w
            let hz = m.refreshRate > 0 ? m.refreshRate : 60.0
            let isCurrent = (currentModeID != nil && m.ioDisplayModeID == currentModeID)
            let modeSupportsHDR = (!isBuiltin && !isVirtual)
                ? NDDisplayModeSupportsHDR(displayID, m.ioDisplayModeID)
                : builtinOrVirtualHDR
            let key = "\(w)x\(h)-\(isHiDPI ? "hi" : "lo")-\(Int(hz.rounded()))"

            let dto = DisplayModeDTO(
                modeNumber: m.ioDisplayModeID,
                width: w,
                height: h,
                pixelWidth: pw,
                pixelHeight: ph,
                refreshRate: hz,
                isHiDPI: isHiDPI,
                isCurrent: isCurrent,
                supportsHDR: modeSupportsHDR
            )
            if let existing = dedup[key] {
                if isCurrent {
                    dedup[key] = dto
                } else if !existing.isCurrent {
                    if modeSupportsHDR && !existing.supportsHDR {
                        dedup[key] = dto
                    } else if modeSupportsHDR == existing.supportsHDR && pw > existing.pixelWidth {
                        dedup[key] = dto
                    }
                }
            } else {
                dedup[key] = dto
            }
        }

        return dedup.values.sorted { a, b in
            if a.isHiDPI != b.isHiDPI { return a.isHiDPI && !b.isHiDPI }
            if a.width != b.width { return a.width > b.width }
            if a.height != b.height { return a.height > b.height }
            return a.refreshRate > b.refreshRate
        }
    }

    private func registerScreenNotifications() {
        guard !isObservingReconfig else { return }
        isObservingReconfig = true

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard !SleepGuardManager.shared.isInProtectedSleep else { return }
                self?.refreshDisplays(readInitialDDC: true)
                LayoutProtectionManager.shared.handleScreenReconfigurationIfLocked()
                // Re-probe DDC once monitor scaler I2C settles (~1.1s after port/cable switch)
                try? await Task.sleep(nanoseconds: 1_100_000_000)
                guard !SleepGuardManager.shared.isInProtectedSleep else { return }
                self?.refreshDisplays(readInitialDDC: true)
            }
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 800_000_000)
                guard !SleepGuardManager.shared.isInProtectedSleep else { return }
                self?.refreshDisplays(readInitialDDC: true)
            }
        }

        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 500_000_000)
                self?.refreshDisplays(readInitialDDC: true)
            }
        }

        NDRegisterAudioOutputChangeCallback { [weak self] in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                let hasVirt = NDIsVirtualAudioDriverInstalled()
                self.isVirtualAudioDriverInstalled = hasVirt
                var anyNeedsVirtDriver = false
                for i in self.displays.indices where !self.displays[i].isBuiltin && !self.displays[i].isVirtual {
                    let did = self.displays[i].displayID
                    let uuid = self.displays[i].uuid
                    let probePending = self.displays[i].supportsDDC && (self.cachedDDCValues[uuid]?.hasVolume == nil) && self.ddcPollingUUIDs.contains(uuid)
                    if hasVirt && !probePending && self.displays[i].usesSoftwareVolume {
                        self.displays[i].usesVirtualAudioDriver = true
                        anyNeedsVirtDriver = true
                        _ = NDConfigureVirtualAudioBridge(did, self.displays[i].name)
                    } else if self.displays[i].supportsDDCVolume {
                        self.displays[i].usesVirtualAudioDriver = false
                    }
                    let isDef = NDIsDisplayDefaultAudioOutput(did)
                    self.displays[i].isDefaultAudioOutput = isDef
                    if !hasVirt && !probePending && self.displays[i].usesSoftwareVolume {
                        if isDef && (self.displays[i].volume < 0.995 || self.displays[i].isMuted) {
                            _ = NDSetSoftwareAudioVolume(did, Float(self.displays[i].volume), self.displays[i].isMuted)
                        } else {
                            NDStopSoftwareAudioVolume(did)
                        }
                    }
                }
                if hasVirt && !anyNeedsVirtDriver && self.ddcPollingUUIDs.isEmpty {
                    NDDeactivateVirtualAudioBridge()
                }
                HotkeyAndOSDManager.shared.handleAudioOutputDeviceChanged()
            }
        }

        NDRegisterVirtualAudioVolumeChangeCallback { [weak self] vol, muted in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                for i in self.displays.indices where self.displays[i].usesVirtualAudioDriver {
                    self.displays[i].volume = Double(vol)
                    self.displays[i].isMuted = muted
                }
            }
        }
    }
}
