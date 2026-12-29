import Foundation
import CoreGraphics
import NovaDisplayShared

// MARK: - Persistent Layout Models

public struct SavedDisplayGeometry: Codable, Hashable {
    public let uuid: String
    public let name: String
    public let originX: Int32
    public let originY: Int32
    public let width: Int
    public let height: Int
    public let isHiDPI: Bool
    public let refreshRate: Double
    public let isMain: Bool
    public let mirrorMasterUUID: String?
}

public struct LayoutProfile: Codable, Identifiable, Hashable {
    public var id: String { name }
    public let name: String
    public let createdAt: Date
    public let displays: [SavedDisplayGeometry]
}

// MARK: - Virtual Screen Presets & Spec

public enum VirtualScreenPreset: String, CaseIterable, Identifiable {
    case qhd16x9       = "2K QHD (2560×1440 HiDPI)"
    case uhd4k16x9     = "4K UHD (3840×2160 / 1920×1080 HiDPI)"
    case retina5k      = "5K Studio (2560×1440 Native 2x)"
    case macbook16x10  = "16:10 黄金生产力 (2560×1600 HiDPI)"
    case ultrawide21x9 = "21:9 带鱼屏 (3440×1440 HiDPI)"
    case superwide32x9 = "32:9 超宽带鱼屏 (5120×1440 HiDPI)"
    case ipadSidecar   = "4:3 iPad 随航比例 (2360×1770 HiDPI)"
    case portrait9x16  = "9:16 竖屏代码/直播屏 (1440×2560 HiDPI)"

    public var id: String { rawValue }

    public var logicalSize: (width: Int, height: Int) {
        switch self {
        case .qhd16x9:       return (2560, 1440)
        case .uhd4k16x9:     return (1920, 1080)
        case .retina5k:      return (2560, 1440)
        case .macbook16x10:  return (2560, 1600)
        case .ultrawide21x9: return (3440, 1440)
        case .superwide32x9: return (3840, 1080)
        case .ipadSidecar:   return (1920, 1440)
        case .portrait9x16:  return (1440, 2560)
        }
    }

    public var shortTitle: String {
        switch self {
        case .qhd16x9:       return "16:9 2K HiDPI"
        case .uhd4k16x9:     return "16:9 1080p HiDPI"
        case .retina5k:      return "5K Studio"
        case .macbook16x10:  return "16:10 生产力"
        case .ultrawide21x9: return "21:9 带鱼屏"
        case .superwide32x9: return "32:9 超宽屏"
        case .ipadSidecar:   return "4:3 随航"
        case .portrait9x16:  return "9:16 竖屏"
        }
    }
}

// MARK: - PiP Crop & Stream Options

public enum PiPCropPreset: String, CaseIterable, Identifiable {
    case full       = "完整画面"
    case centerZoom = "居中放大 (1.5x)"
    case leftHalf   = "左半屏"
    case rightHalf  = "右半屏"
    case topHalf    = "上半屏"
    case bottomHalf = "下半屏"

    public var id: String { rawValue }

    /// Normalized rect in [0, 1] space
    public var normalizedRect: CGRect {
        switch self {
        case .full:       return CGRect(x: 0.0, y: 0.0, width: 1.0, height: 1.0)
        case .centerZoom: return CGRect(x: 0.1667, y: 0.1667, width: 0.6667, height: 0.6667)
        case .leftHalf:   return CGRect(x: 0.0, y: 0.0, width: 0.5, height: 1.0)
        case .rightHalf:  return CGRect(x: 0.5, y: 0.0, width: 0.5, height: 1.0)
        case .topHalf:    return CGRect(x: 0.0, y: 0.0, width: 1.0, height: 0.5)
        case .bottomHalf: return CGRect(x: 0.0, y: 0.5, width: 1.0, height: 0.5)
        }
    }
}

// MARK: - Live Per-Display State

public struct ManagedDisplayState: Identifiable {
    public var id: CGDirectDisplayID { displayID }
    public let displayID: CGDirectDisplayID
    public let uuid: String
    public var name: String
    public var isBuiltin: Bool
    public var isVirtual: Bool
    public var isMain: Bool
    public var supportsDDC: Bool
    public var supportsDDCVolume: Bool
    public var supportsSoftwareVolume: Bool
    public var usesVirtualAudioDriver: Bool
    public var isDefaultAudioOutput: Bool
    public var supportsNativeBrightness: Bool
    public var supportsSystemHDR: Bool
    public var supportsForcedHDR: Bool
    public var isHDREnabled: Bool
    public var isForcedHDR: Bool
    public var activeColorModeSummary: String
    public var maxPotentialEDR: Double
    public var currentEDRHeadroom: Double

    public var width: Int
    public var height: Int
    public var pixelWidth: Int
    public var pixelHeight: Int
    public var refreshRate: Double
    public var isHiDPI: Bool
    public var rotation: Int

    public var brightness: Double          // 0.0 ... 1.0
    public var softDimming: Double         // 0.0 ... 0.90 (0% = off, 90% = ultra dark)
    public var xdrBoostEnabled: Bool
    public var xdrBoostFactor: Double      // 1.0 ... maxPotentialEDR
    public var contrast: Double            // 0.0 ... 1.0 (hardware DDC or software gamma contrast)
    public var volume: Double              // 0.0 ... 1.0 (hardware DDC speaker volume)
    public var isMuted: Bool
    public var warmth: Double              // -1.0 (cool) ... 0.0 ... 1.0 (warm eye-care)
    public var availableInputs: [InputSourceOptionDTO]
    public var activeInputCode: UInt16?
    public var forcedHiDPIVirtualID: CGDirectDisplayID?

    public var availableModes: [DisplayModeDTO]
    public var availableColorModes: [ColorModeDTO]
    public var pendingRevertSeconds: Int?
    public var autoAdaptedFromModeSummary: String?
    public var alternateAdaptedHDRMode: DisplayModeDTO?

    /// Highest-resolution mode at the SAME refresh rate (and matching HiDPI preference) that natively supports HDR.
    public var bestSameRateHDRMode: DisplayModeDTO? {
        let sameDPI = availableModes.filter {
            $0.supportsHDR &&
            $0.isHiDPI == isHiDPI &&
            abs($0.refreshRate - refreshRate) <= 2.5
        }
        if let top = sameDPI.first { return top }
        return availableModes.filter {
            $0.supportsHDR && abs($0.refreshRate - refreshRate) <= 2.5
        }.first
    }

    /// Highest-refresh-rate mode at the SAME logical resolution & DPI that natively supports HDR.
    public var bestSameResolutionHDRMode: DisplayModeDTO? {
        availableModes
            .filter { $0.supportsHDR && $0.width == width && $0.height == height && $0.isHiDPI == isHiDPI }
            .sorted { $0.refreshRate > $1.refreshRate }
            .first
    }

    /// True if display is external, physical, and lacks native 4K+ width (e.g., 1080p, 2K 2560x1440, 3440x1440)
    public var recommendsForcedHiDPI: Bool {
        !isBuiltin && !isVirtual && !isHiDPI && pixelWidth < 3840
    }

    public var supportsXDRBoost: Bool {
        maxPotentialEDR > 1.05
    }

    public var supportsAnyHDR: Bool {
        supportsSystemHDR || supportsForcedHDR
    }

    public var supportsVolumeControl: Bool {
        supportsDDCVolume || supportsSoftwareVolume
    }

    public var usesSoftwareVolume: Bool {
        !supportsDDCVolume && supportsSoftwareVolume
    }

    public func toDTO() -> DisplayInfoDTO {
        let volMode = supportsDDCVolume ? "DDC" : (usesVirtualAudioDriver ? "VirtualDriver" : (supportsSoftwareVolume ? "Software" : "None"))
        return DisplayInfoDTO(
            displayID: displayID,
            uuid: uuid,
            name: name,
            isBuiltin: isBuiltin,
            isVirtual: isVirtual,
            isMain: isMain,
            supportsDDC: supportsDDC,
            supportsNativeBrightness: supportsNativeBrightness,
            supportsSystemHDR: supportsSystemHDR,
            supportsForcedHDR: supportsForcedHDR,
            isHDREnabled: isHDREnabled,
            isForcedHDR: isForcedHDR,
            activeColorModeSummary: activeColorModeSummary,
            maxPotentialEDR: maxPotentialEDR,
            currentEDRHeadroom: curEDRValue,
            width: width,
            height: height,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            refreshRate: refreshRate,
            isHiDPI: isHiDPI,
            rotation: rotation,
            brightness: brightness,
            softDimming: softDimming,
            xdrBoostEnabled: xdrBoostEnabled,
            xdrBoostFactor: xdrBoostFactor,
            contrast: contrast,
            volume: volume,
            isMuted: isMuted,
            volumeControlMode: volMode,
            warmth: warmth,
            activeInputLabel: availableInputs.first(where: \.isActive)?.label,
            availableInputs: availableInputs,
            forcedHiDPIVirtualID: forcedHiDPIVirtualID
        )
    }

    private var curEDRValue: Double { currentEDRHeadroom }
}
