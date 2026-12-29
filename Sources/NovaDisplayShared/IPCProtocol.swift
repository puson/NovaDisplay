import Foundation
import Darwin

// MARK: - Shared DTO Models

public struct DisplayModeDTO: Codable, Hashable, Identifiable {
    public var id: String { "\(width)x\(height)@\(Int(refreshRate.rounded()))-\(isHiDPI ? "hidpi" : "lodpi")-\(modeNumber)" }
    public let modeNumber: Int32
    public let width: Int
    public let height: Int
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let refreshRate: Double
    public let isHiDPI: Bool
    public let isCurrent: Bool
    public let supportsHDR: Bool

    public init(
        modeNumber: Int32,
        width: Int,
        height: Int,
        pixelWidth: Int,
        pixelHeight: Int,
        refreshRate: Double,
        isHiDPI: Bool,
        isCurrent: Bool,
        supportsHDR: Bool = false
    ) {
        self.modeNumber = modeNumber
        self.width = width
        self.height = height
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.refreshRate = refreshRate
        self.isHiDPI = isHiDPI
        self.isCurrent = isCurrent
        self.supportsHDR = supportsHDR
    }
}

public struct ColorModeDTO: Codable, Hashable, Identifiable {
    public var id: UInt32 { digitalOutColorID }
    public let colorElementID: UInt32
    public let digitalOutColorID: UInt32
    public let digitalOutTimingID: UInt32
    public let depth: Int
    public let encodingLabel: String
    public let rangeLabel: String
    public let colorimetryLabel: String
    public let eotf: Int
    public let eotfLabel: String
    public let isHDR: Bool
    public let isCurrent: Bool
    public let summary: String

    public init(
        colorElementID: UInt32,
        digitalOutColorID: UInt32,
        digitalOutTimingID: UInt32,
        depth: Int,
        encodingLabel: String,
        rangeLabel: String,
        colorimetryLabel: String,
        eotf: Int,
        eotfLabel: String,
        isHDR: Bool,
        isCurrent: Bool,
        summary: String
    ) {
        self.colorElementID = colorElementID
        self.digitalOutColorID = digitalOutColorID
        self.digitalOutTimingID = digitalOutTimingID
        self.depth = depth
        self.encodingLabel = encodingLabel
        self.rangeLabel = rangeLabel
        self.colorimetryLabel = colorimetryLabel
        self.eotf = eotf
        self.eotfLabel = eotfLabel
        self.isHDR = isHDR
        self.isCurrent = isCurrent
        self.summary = summary
    }
}

public struct DisplayInfoDTO: Codable, Identifiable {
    public var id: UInt32 { displayID }
    public let displayID: UInt32
    public let uuid: String
    public let name: String
    public let isBuiltin: Bool
    public let isVirtual: Bool
    public let isMain: Bool
    public let supportsDDC: Bool
    public let supportsNativeBrightness: Bool
    public let supportsSystemHDR: Bool
    public let supportsForcedHDR: Bool
    public let isHDREnabled: Bool
    public let isForcedHDR: Bool
    public let activeColorModeSummary: String
    public let maxPotentialEDR: Double
    public let currentEDRHeadroom: Double

    public let width: Int
    public let height: Int
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let refreshRate: Double
    public let isHiDPI: Bool
    public let rotation: Int

    public let brightness: Double          // 0.0 ... 1.0
    public let softDimming: Double         // 0.0 (none) ... 0.90 (90% darkened)
    public let xdrBoostEnabled: Bool
    public let xdrBoostFactor: Double      // 1.0 ... maxPotentialEDR
    public let contrast: Double            // 0.0 ... 1.0
    public let volume: Double              // 0.0 ... 1.0
    public let isMuted: Bool
    public let volumeControlMode: String   // "DDC", "Software", or "None"
    public let warmth: Double              // -1.0 (cool) ... 0.0 (neutral) ... 1.0 (warm)
    public let activeInputLabel: String?
    public let availableInputs: [InputSourceOptionDTO]
    public let forcedHiDPIVirtualID: UInt32?

    public init(
        displayID: UInt32,
        uuid: String,
        name: String,
        isBuiltin: Bool,
        isVirtual: Bool,
        isMain: Bool,
        supportsDDC: Bool,
        supportsNativeBrightness: Bool,
        supportsSystemHDR: Bool,
        supportsForcedHDR: Bool,
        isHDREnabled: Bool,
        isForcedHDR: Bool,
        activeColorModeSummary: String,
        maxPotentialEDR: Double,
        currentEDRHeadroom: Double,
        width: Int,
        height: Int,
        pixelWidth: Int,
        pixelHeight: Int,
        refreshRate: Double,
        isHiDPI: Bool,
        rotation: Int,
        brightness: Double,
        softDimming: Double,
        xdrBoostEnabled: Bool,
        xdrBoostFactor: Double,
        contrast: Double,
        volume: Double,
        isMuted: Bool,
        volumeControlMode: String = "None",
        warmth: Double,
        activeInputLabel: String? = nil,
        availableInputs: [InputSourceOptionDTO] = [],
        forcedHiDPIVirtualID: UInt32?
    ) {
        self.displayID = displayID
        self.uuid = uuid
        self.name = name
        self.isBuiltin = isBuiltin
        self.isVirtual = isVirtual
        self.isMain = isMain
        self.supportsDDC = supportsDDC
        self.supportsNativeBrightness = supportsNativeBrightness
        self.supportsSystemHDR = supportsSystemHDR
        self.supportsForcedHDR = supportsForcedHDR
        self.isHDREnabled = isHDREnabled
        self.isForcedHDR = isForcedHDR
        self.activeColorModeSummary = activeColorModeSummary
        self.maxPotentialEDR = maxPotentialEDR
        self.currentEDRHeadroom = currentEDRHeadroom
        self.width = width
        self.height = height
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.refreshRate = refreshRate
        self.isHiDPI = isHiDPI
        self.rotation = rotation
        self.brightness = brightness
        self.softDimming = softDimming
        self.xdrBoostEnabled = xdrBoostEnabled
        self.xdrBoostFactor = xdrBoostFactor
        self.contrast = contrast
        self.volume = volume
        self.isMuted = isMuted
        self.volumeControlMode = volumeControlMode
        self.warmth = warmth
        self.activeInputLabel = activeInputLabel
        self.availableInputs = availableInputs
        self.forcedHiDPIVirtualID = forcedHiDPIVirtualID
    }
}

public struct VirtualScreenDTO: Codable, Identifiable {
    public let id: String
    public let displayID: UInt32
    public let name: String
    public let width: Int
    public let height: Int
    public let refreshRate: Double
    public let hiDPI: Bool
    public let hdr: Bool
    public let mirroredPhysicalDisplayID: UInt32?

    public init(
        id: String,
        displayID: UInt32,
        name: String,
        width: Int,
        height: Int,
        refreshRate: Double,
        hiDPI: Bool,
        hdr: Bool = false,
        mirroredPhysicalDisplayID: UInt32?
    ) {
        self.id = id
        self.displayID = displayID
        self.name = name
        self.width = width
        self.height = height
        self.refreshRate = refreshRate
        self.hiDPI = hiDPI
        self.hdr = hdr
        self.mirroredPhysicalDisplayID = mirroredPhysicalDisplayID
    }
}

public struct AppStatusDTO: Codable {
    public let version: String
    public let layoutLocked: Bool
    public let savedLayoutProfiles: [String]
    public let activePiPCount: Int
    public let mediaKeysInterceptEnabled: Bool
    public let displays: [DisplayInfoDTO]
    public let virtualScreens: [VirtualScreenDTO]

    public init(
        version: String,
        layoutLocked: Bool,
        savedLayoutProfiles: [String],
        activePiPCount: Int,
        mediaKeysInterceptEnabled: Bool,
        displays: [DisplayInfoDTO],
        virtualScreens: [VirtualScreenDTO]
    ) {
        self.version = version
        self.layoutLocked = layoutLocked
        self.savedLayoutProfiles = savedLayoutProfiles
        self.activePiPCount = activePiPCount
        self.mediaKeysInterceptEnabled = mediaKeysInterceptEnabled
        self.displays = displays
        self.virtualScreens = virtualScreens
    }
}

// MARK: - Input Source Options & Presets (VESA MCCS 0x60)

public struct InputSourceOptionDTO: Codable, Hashable, Identifiable {
    public var id: UInt16 { code }
    public let code: UInt16
    public let label: String
    public let isActive: Bool

    public init(code: UInt16, label: String, isActive: Bool) {
        self.code = code
        self.label = label
        self.isActive = isActive
    }
}

public enum DisplayInputSource: UInt16, Codable, CaseIterable, Identifiable {
    case displayPort1 = 0x0F
    case displayPort2 = 0x10
    case hdmi1        = 0x11
    case hdmi2        = 0x12
    case usbC         = 0x1B
    case thunderbolt  = 0x19

    public var id: UInt16 { rawValue }

    public var label: String {
        switch self {
        case .displayPort1: return "DP 1"
        case .displayPort2: return "DP 2"
        case .hdmi1:        return "HDMI 1"
        case .hdmi2:        return "HDMI 2"
        case .usbC:         return "USB-C"
        case .thunderbolt:  return "Thunderbolt"
        }
    }

    public static func from(name: String) -> DisplayInputSource? {
        switch name.lowercased().replacingOccurrences(of: "-", with: "").replacingOccurrences(of: " ", with: "") {
        case "dp1", "displayport1", "dp": return .displayPort1
        case "dp2", "displayport2": return .displayPort2
        case "hdmi1", "hdmi": return .hdmi1
        case "hdmi2": return .hdmi2
        case "usbc", "typec": return .usbC
        case "tb", "thunderbolt": return .thunderbolt
        default: return nil
        }
    }
}

// MARK: - IPC Request & Response

public struct IPCRequest: Codable {
    public var action: String
    public var displayID: UInt32?
    public var doubleValue: Double?
    public var intValue: Int?
    public var intValue2: Int?
    public var boolValue: Bool?
    public var boolValue2: Bool?
    public var stringValue: String?

    public init(
        action: String,
        displayID: UInt32? = nil,
        doubleValue: Double? = nil,
        intValue: Int? = nil,
        intValue2: Int? = nil,
        boolValue: Bool? = nil,
        boolValue2: Bool? = nil,
        stringValue: String? = nil
    ) {
        self.action = action
        self.displayID = displayID
        self.doubleValue = doubleValue
        self.intValue = intValue
        self.intValue2 = intValue2
        self.boolValue = boolValue
        self.boolValue2 = boolValue2
        self.stringValue = stringValue
    }
}

public struct IPCResponse: Codable {
    public let ok: Bool
    public let message: String
    public let status: AppStatusDTO?
    public let modes: [DisplayModeDTO]?
    public let colorModes: [ColorModeDTO]?

    public init(
        ok: Bool,
        message: String,
        status: AppStatusDTO? = nil,
        modes: [DisplayModeDTO]? = nil,
        colorModes: [ColorModeDTO]? = nil
    ) {
        self.ok = ok
        self.message = message
        self.status = status
        self.modes = modes
        self.colorModes = colorModes
    }
}

// MARK: - Unix Domain Socket Transport

public enum NDIPCConfig {
    public static var socketPath: String {
        "/tmp/novadisplay-\(getuid()).sock"
    }
}

public enum NDIPCClient {
    public static func send(_ request: IPCRequest, timeoutSeconds: Int = 3) -> IPCResponse? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var tv = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = NDIPCConfig.socketPath.utf8CString
        guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return nil }

        withUnsafeMutablePointer(to: &addr.sun_path) { sunPathPtr in
            let rawPtr = UnsafeMutableRawPointer(sunPathPtr).assumingMemoryBound(to: CChar.self)
            for (idx, ch) in pathBytes.enumerated() {
                rawPtr[idx] = ch
            }
        }

        let connectRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectRes == 0 else { return nil }

        guard var payload = try? JSONEncoder().encode(request) else { return nil }
        payload.append(0x0A) // newline delimiter

        let sentAll: Bool = payload.withUnsafeBytes { bufPtr in
            guard let base = bufPtr.baseAddress else { return false }
            var totalSent = 0
            while totalSent < payload.count {
                let n = write(fd, base.advanced(by: totalSent), payload.count - totalSent)
                if n <= 0 { return false }
                totalSent += n
            }
            return true
        }
        guard sentAll else { return nil }
        shutdown(fd, SHUT_WR)

        var responseData = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n > 0 {
                responseData.append(buffer, count: n)
            } else {
                break
            }
        }

        guard !responseData.isEmpty else { return nil }
        return try? JSONDecoder().decode(IPCResponse.self, from: responseData)
    }
}
