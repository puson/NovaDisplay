import Foundation
import CoreGraphics
import CNovaDisplayBridge
import NovaDisplayShared

@MainActor
public final class VirtualScreenManager: ObservableObject {
    public static let shared = VirtualScreenManager()

    public struct ActiveVirtualScreen: Identifiable {
        public let id: String
        public let handle: NDVirtualDisplayHandle
        public var name: String
        public var width: Int
        public var height: Int
        public var refreshRate: Double
        public var hiDPI: Bool
        public var hdr: Bool
        public var mirroredPhysicalDisplayID: CGDirectDisplayID?

        public var displayID: CGDirectDisplayID { handle.displayID }

        public func toDTO() -> VirtualScreenDTO {
            VirtualScreenDTO(
                id: id,
                displayID: handle.displayID,
                name: name,
                width: width,
                height: height,
                refreshRate: refreshRate,
                hiDPI: hiDPI,
                hdr: hdr,
                mirroredPhysicalDisplayID: mirroredPhysicalDisplayID
            )
        }
    }

    @Published public private(set) var activeScreens: [ActiveVirtualScreen] = []
    private var nextSerial: UInt32 = 1001

    private init() {}

    public var isSupported: Bool {
        NDVirtualDisplayHandle.isSupportedOnCurrentSystem()
    }

    @discardableResult
    public func createVirtualScreen(
        name: String,
        width: Int,
        height: Int,
        refreshRate: Double = 60.0,
        hiDPI: Bool = true,
        hdr: Bool = false,
        mirroredPhysicalDisplayID: CGDirectDisplayID? = nil
    ) -> ActiveVirtualScreen? {
        let clampedW = min(max(width, 800), 5120)
        let clampedH = min(max(height, 600), 3200)
        let hz = min(max(refreshRate, 30.0), 240.0)

        let maxPixelW = UInt32(hiDPI ? clampedW * 2 : clampedW)
        let maxPixelH = UInt32(hiDPI ? clampedH * 2 : clampedH)

        // Generate clean scaled logical resolutions + 2x backing resolution so macOS exposes full HiDPI scaling
        let scaleFactors: [Double] = [1.0, 0.90, 0.80, 0.75, 0.6667]
        var modeSpecs: [NDVirtualModeSpec] = []
        var seenPairs = Set<String>()

        let appendMode = { (w: Int, h: Int, rate: Double) in
            let evenW = (w / 2) * 2
            let evenH = (h / 2) * 2
            guard evenW >= 640, evenH >= 480 else { return }
            let key = "\(evenW)x\(evenH)@\(Int(rate))"
            if !seenPairs.contains(key) {
                seenPairs.insert(key)
                modeSpecs.append(NDVirtualModeSpec(width: UInt32(evenW), height: UInt32(evenH), refreshRate: rate))
            }
        }

        for factor in scaleFactors {
            let lw = Int((Double(clampedW) * factor).rounded())
            let lh = Int((Double(clampedH) * factor).rounded())
            appendMode(lw, lh, hz)
            if hiDPI {
                // Backing 2x pixel mode pairs with logical (lw, lh) to unlock Retina HiDPI in WindowServer
                appendMode(lw * 2, lh * 2, hz)
            }
        }
        if abs(hz - 60.0) > 1.0 {
            appendMode(clampedW, clampedH, 60.0)
            if hiDPI { appendMode(clampedW * 2, clampedH * 2, 60.0) }
        }

        let serial = nextSerial
        nextSerial += 1

        // Realistic physical size (~110 PPI logical / ~220 PPI Retina)
        let widthMM = CGFloat(Double(clampedW) / 110.0 * 25.4)
        let heightMM = CGFloat(Double(clampedH) / 110.0 * 25.4)

        guard let handle = NDVirtualDisplayHandle(
            name: name,
            vendorID: 0xF0F0,
            productID: 0x4E44 + serial,
            serialNum: serial,
            maxPixelsWide: maxPixelW,
            maxPixelsHigh: maxPixelH,
            sizeInMillimeters: CGSize(width: widthMM, height: heightMM),
            hiDPI: hiDPI,
            hdr: hdr,
            modes: modeSpecs
        ) else {
            return nil
        }

        let item = ActiveVirtualScreen(
            id: UUID().uuidString,
            handle: handle,
            name: name,
            width: clampedW,
            height: clampedH,
            refreshRate: hz,
            hiDPI: hiDPI,
            hdr: hdr,
            mirroredPhysicalDisplayID: mirroredPhysicalDisplayID
        )
        activeScreens.append(item)

        // Select the requested logical HiDPI resolution shortly after WindowServer registers the display
        let vDisplayID = handle.displayID
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            Self.selectPreferredMode(displayID: vDisplayID, targetWidth: clampedW, targetHeight: clampedH, preferHiDPI: hiDPI)
            if let physID = mirroredPhysicalDisplayID {
                _ = Self.configureMirror(physicalDisplayID: physID, masterVirtualID: vDisplayID)
            }
        }

        return item
    }

    /// 1-Click Non-4K Forced HiDPI: creates a matched 2x Retina virtual screen and hardware-mirrors the physical monitor to it.
    @discardableResult
    public func enableForcedHiDPI(for physicalDisplayID: CGDirectDisplayID, displayName: String) -> ActiveVirtualScreen? {
        // Remove any existing forced HiDPI screen bound to this physical display first
        disableForcedHiDPI(for: physicalDisplayID)

        let mode = CGDisplayCopyDisplayMode(physicalDisplayID)
        let nativeW = mode?.pixelWidth ?? CGDisplayPixelsWide(physicalDisplayID)
        let nativeH = mode?.pixelHeight ?? CGDisplayPixelsHigh(physicalDisplayID)
        let hz = (mode?.refreshRate ?? 60.0) > 0 ? (mode?.refreshRate ?? 60.0) : 60.0

        // Pick an ergonomic default Retina logical size (~80% of native 2K = 2048x1152, while still exposing full 2560x1440 HiDPI!)
        let baseW = min(max(nativeW, 1280), 3840)
        let baseH = min(max(nativeH, 720), 2160)

        guard let created = createVirtualScreen(
            name: "\(displayName) • HiDPI",
            width: baseW,
            height: baseH,
            refreshRate: hz,
            hiDPI: true,
            mirroredPhysicalDisplayID: physicalDisplayID
        ) else {
            return nil
        }

        // Default to crisp ~80% logical UI scale if monitor is QHD/Ultrawide (e.g. 2048x1152 on 2560x1440)
        if baseW >= 2560 {
            let sweetW = ((Int(Double(baseW) * 0.80)) / 2) * 2
            let sweetH = ((Int(Double(baseH) * 0.80)) / 2) * 2
            let vid = created.displayID
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) {
                Self.selectPreferredMode(displayID: vid, targetWidth: sweetW, targetHeight: sweetH, preferHiDPI: true)
            }
        }

        return created
    }

    public func disableForcedHiDPI(for physicalDisplayID: CGDirectDisplayID) {
        let matching = activeScreens.filter { $0.mirroredPhysicalDisplayID == physicalDisplayID }
        for screen in matching {
            removeVirtualScreen(id: screen.id)
        }
        _ = Self.configureMirror(physicalDisplayID: physicalDisplayID, masterVirtualID: kCGNullDirectDisplay)
    }

    public func forcedHiDPIVirtualDisplayID(for physicalDisplayID: CGDirectDisplayID) -> CGDirectDisplayID? {
        activeScreens.first(where: { $0.mirroredPhysicalDisplayID == physicalDisplayID })?.displayID
    }

    public func removeVirtualScreen(id: String) {
        guard let idx = activeScreens.firstIndex(where: { $0.id == id }) else { return }
        let removed = activeScreens.remove(at: idx)
        if let physID = removed.mirroredPhysicalDisplayID {
            _ = Self.configureMirror(physicalDisplayID: physID, masterVirtualID: kCGNullDirectDisplay)
        }
        removed.handle.invalidate()
    }

    public func removeVirtualScreen(displayID: CGDirectDisplayID) {
        if let match = activeScreens.first(where: { $0.displayID == displayID }) {
            removeVirtualScreen(id: match.id)
        }
    }

    public func removeAll() {
        for item in activeScreens {
            if let physID = item.mirroredPhysicalDisplayID {
                _ = Self.configureMirror(physicalDisplayID: physID, masterVirtualID: kCGNullDirectDisplay)
            }
            item.handle.invalidate()
        }
        activeScreens.removeAll()
    }

    // MARK: - CoreGraphics Mirror & Mode Helpers

    public static func configureMirror(physicalDisplayID: CGDirectDisplayID, masterVirtualID: CGDirectDisplayID) -> Bool {
        var configRef: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configRef) == .success, let config = configRef else {
            return false
        }
        let err = CGConfigureDisplayMirrorOfDisplay(config, physicalDisplayID, masterVirtualID)
        if err == .success {
            return CGCompleteDisplayConfiguration(config, .forSession) == .success
        } else {
            CGCancelDisplayConfiguration(config)
            return false
        }
    }

    public static func selectPreferredMode(
        displayID: CGDirectDisplayID,
        targetWidth: Int,
        targetHeight: Int,
        preferHiDPI: Bool
    ) {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode] else { return }

        let candidates = modes.filter { $0.width == targetWidth && $0.height == targetHeight }
        let chosen: CGDisplayMode?
        if preferHiDPI {
            chosen = candidates.first(where: { $0.pixelWidth > $0.width }) ?? candidates.first
        } else {
            chosen = candidates.first(where: { $0.pixelWidth == $0.width }) ?? candidates.first
        }

        guard let mode = chosen else { return }
        var configRef: CGDisplayConfigRef?
        if CGBeginDisplayConfiguration(&configRef) == .success, let config = configRef {
            if CGConfigureDisplayWithDisplayMode(config, displayID, mode, nil) == .success {
                CGCompleteDisplayConfiguration(config, .forSession)
            } else {
                CGCancelDisplayConfiguration(config)
            }
        }
    }
}
