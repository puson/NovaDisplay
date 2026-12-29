import Foundation
import Darwin
import CoreGraphics
import NovaDisplayShared

public final class IPCServer {
    public static let shared = IPCServer()

    private var serverFD: Int32 = -1
    private var acceptQueue: DispatchQueue?
    private var isRunning = false

    private init() {}

    public func start() {
        guard !isRunning else { return }
        let sockPath = NDIPCConfig.socketPath
        unlink(sockPath)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = sockPath.utf8CString
        guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            close(fd)
            return
        }

        withUnsafeMutablePointer(to: &addr.sun_path) { sunPathPtr in
            let rawPtr = UnsafeMutableRawPointer(sunPathPtr).assumingMemoryBound(to: CChar.self)
            for (idx, ch) in pathBytes.enumerated() {
                rawPtr[idx] = ch
            }
        }

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRes == 0, listen(fd, 8) == 0 else {
            close(fd)
            return
        }

        chmod(sockPath, 0o600)
        serverFD = fd
        isRunning = true

        let queue = DispatchQueue(label: "com.novadisplay.ipc.server", qos: .utility)
        acceptQueue = queue
        queue.async { [weak self] in
            self?.acceptLoop(fd: fd)
        }
    }

    public func stop() {
        isRunning = false
        if serverFD >= 0 {
            close(serverFD)
            serverFD = -1
        }
        unlink(NDIPCConfig.socketPath)
    }

    private func acceptLoop(fd: Int32) {
        while isRunning {
            var clientAddr = sockaddr_un()
            var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    accept(fd, sockPtr, &clientLen)
                }
            }
            if clientFD < 0 {
                if !isRunning { break }
                continue
            }
            handleClient(clientFD: clientFD)
        }
    }

    private func handleClient(clientFD: Int32) {
        defer { close(clientFD) }

        var requestData = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(clientFD, &buf, buf.count)
            if n > 0 {
                requestData.append(buf, count: n)
                if buf.prefix(n).contains(0x0A) { break }
            } else {
                break
            }
        }

        guard !requestData.isEmpty,
              let request = try? JSONDecoder().decode(IPCRequest.self, from: requestData) else {
            let errResp = IPCResponse(ok: false, message: "Invalid IPC JSON request")
            sendResponse(errResp, to: clientFD)
            return
        }

        let sema = DispatchSemaphore(value: 0)
        var responseBox = IPCResponse(ok: false, message: "Timeout")

        Task { @MainActor in
            responseBox = await Self.dispatchOnMain(request)
            sema.signal()
        }
        _ = sema.wait(timeout: .now() + 4.0)
        sendResponse(responseBox, to: clientFD)
    }

    private func sendResponse(_ response: IPCResponse, to fd: Int32) {
        guard let data = try? JSONEncoder().encode(response) else { return }
        data.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            var sent = 0
            while sent < data.count {
                let n = write(fd, base.advanced(by: sent), data.count - sent)
                if n <= 0 { break }
                sent += n
            }
        }
    }

    @MainActor
    private static func buildStatusDTO() -> AppStatusDTO {
        DisplayManager.shared.refreshDisplays()
        return AppStatusDTO(
            version: "1.1.0",
            layoutLocked: LayoutProtectionManager.shared.isLayoutLocked,
            savedLayoutProfiles: LayoutProtectionManager.shared.savedProfiles.map(\.name),
            activePiPCount: PiPStreamManager.shared.sessions.count,
            mediaKeysInterceptEnabled: HotkeyAndOSDManager.shared.interceptMediaKeysOnExternal,
            displays: DisplayManager.shared.displays.map { $0.toDTO() },
            virtualScreens: VirtualScreenManager.shared.activeScreens.map { $0.toDTO() }
        )
    }

    @MainActor
    private static func resolveDisplayID(_ requested: UInt32?) -> CGDirectDisplayID {
        if let r = requested, r != 0 {
            if DisplayManager.shared.displays.contains(where: { $0.displayID == r }) {
                return r
            }
            // Allow 1-based ordinal index (e.g., --display 1 for first display!)
            let idx = Int(r) - 1
            if idx >= 0 && idx < DisplayManager.shared.displays.count {
                return DisplayManager.shared.displays[idx].displayID
            }
        }
        return DisplayManager.shared.displays.first?.displayID ?? CGMainDisplayID()
    }

    @MainActor
    private static func dispatchOnMain(_ req: IPCRequest) async -> IPCResponse {
        let dm = DisplayManager.shared
        let did = resolveDisplayID(req.displayID)

        switch req.action {
        case "status":
            return IPCResponse(ok: true, message: "OK", status: buildStatusDTO())

        case "modes":
            let modes = DisplayManager.enumerateModes(for: did, currentModeID: CGDisplayCopyDisplayMode(did)?.ioDisplayModeID)
            return IPCResponse(ok: true, message: "Found \(modes.count) modes for display \(did)", status: buildStatusDTO(), modes: modes)

        case "colormodes":
            let res = DisplayManager.queryHardwareColorModes(for: did)
            return IPCResponse(
                ok: true,
                message: "Display \(did) hardware TimingID=\(res.activeTimingID), ActiveColorID=\(res.activeColorID), \(res.modes.count) ColorModes available",
                status: buildStatusDTO(),
                colorModes: res.modes
            )

        case "setHDR":
            let modeStr = (req.stringValue ?? "on").lowercased()
            let skipConfirm = req.boolValue2 ?? false
            switch modeStr {
            case "native":
                let ok = dm.switchToNativeHDRMode(for: did)
                return IPCResponse(ok: ok, message: ok ? "Switching display \(did) to 120Hz/60Hz Native HDR mode" : "Failed to switch to native HDR mode", status: buildStatusDTO())
            case "force":
                let ok = dm.setHDR(enabled: true, forceSignal: true, skipConfirmTimer: skipConfirm, for: did)
                return IPCResponse(ok: ok, message: ok ? "Forced hardware HDR10 PQ signal on display \(did)" : "Failed to force hardware HDR signal on display \(did)", status: buildStatusDTO())
            case "toggle":
                if let res = dm.toggleHDR(skipConfirmTimer: skipConfirm, for: did) {
                    return IPCResponse(ok: true, message: "HDR \(res.enabled ? "enabled" : "disabled") on '\(res.displayName)'", status: buildStatusDTO())
                }
                return IPCResponse(ok: false, message: "Display \(did) does not report HDR or Forced HDR capability", status: buildStatusDTO())
            case "off", "0", "false":
                let ok = dm.setHDR(enabled: false, skipConfirmTimer: true, for: did)
                return IPCResponse(ok: ok, message: "HDR disabled and restored to SDR on display \(did)", status: buildStatusDTO())
            default:
                let disp = dm.displays.first(where: { $0.displayID == did })
                let forceNeeded = !(disp?.supportsSystemHDR ?? false)
                let ok = dm.setHDR(enabled: true, forceSignal: forceNeeded, skipConfirmTimer: skipConfirm, for: did)
                return IPCResponse(ok: ok, message: ok ? "HDR enabled (\(forceNeeded ? "Forced Hardware PQ" : "macOS Native HDR")) on display \(did)" : "Failed to enable HDR on display \(did)", status: buildStatusDTO())
            }

        case "setColorMode":
            let requestedID = UInt32(req.intValue ?? 0)
            let skipConfirm = req.boolValue ?? false
            let res = DisplayManager.queryHardwareColorModes(for: did)
            guard let target = res.modes.first(where: { $0.digitalOutColorID == requestedID || $0.colorElementID == requestedID }) else {
                return IPCResponse(ok: false, message: "ColorMode ID \(requestedID) not found on display \(did). Run 'novadisplay colormodes' to inspect valid IDs.")
            }
            let ok = dm.applyHardwareColorMode(target, skipConfirmTimer: skipConfirm, for: did)
            return IPCResponse(ok: ok, message: ok ? "Applied hardware ColorMode \(target.digitalOutColorID): \(target.summary)" : "Failed to apply ColorMode \(target.digitalOutColorID)", status: buildStatusDTO())

        case "confirmColorMode":
            dm.confirmColorModeChange(for: did)
            return IPCResponse(ok: true, message: "Confirmed current ColorMode / HDR configuration on display \(did)", status: buildStatusDTO())

        case "revertColorMode":
            dm.revertColorModeChange(for: did)
            return IPCResponse(ok: true, message: "Reverted ColorMode on display \(did)", status: buildStatusDTO())

        case "setBrightness":
            let val = min(max(req.doubleValue ?? 0.75, 0.0), 1.0)
            dm.setBrightness(val, for: did)
            return IPCResponse(ok: true, message: "Brightness set to \(Int((val * 100).rounded()))% on display \(did)", status: buildStatusDTO())

        case "setSoftDim":
            let val = min(max(req.doubleValue ?? 0.0, 0.0), 0.90)
            dm.setSoftDimming(val, for: did)
            return IPCResponse(ok: true, message: "Soft dimming set to \(Int((val * 100).rounded()))% on display \(did)", status: buildStatusDTO())

        case "setWarmth":
            let val = min(max(req.doubleValue ?? 0.0, -1.0), 1.0)
            dm.setWarmth(val, for: did)
            return IPCResponse(ok: true, message: "Warmth set to \(String(format: "%.2f", val)) on display \(did)", status: buildStatusDTO())

        case "setContrast":
            let val = min(max(req.doubleValue ?? 0.5, 0.0), 1.0)
            dm.setContrast(val, for: did)
            return IPCResponse(ok: true, message: "Contrast set to \(Int((val * 100).rounded()))% on display \(did)", status: buildStatusDTO())

        case "setVolume":
            let val = min(max(req.doubleValue ?? 0.5, 0.0), 1.0)
            dm.setVolume(val, for: did)
            return IPCResponse(ok: true, message: "Volume set to \(Int((val * 100).rounded()))% on display \(did)", status: buildStatusDTO())

        case "toggleMute":
            dm.toggleMute(for: did)
            return IPCResponse(ok: true, message: "Toggled mute on display \(did)", status: buildStatusDTO())

        case "installAudioDriver":
            dm.installVirtualAudioDriver()
            return IPCResponse(ok: true, message: "Triggered administrator authorization to install NovaDisplayAudio.driver", status: buildStatusDTO())

        case "setLaunchAtLogin":
            let lm = LoginItemManager.shared
            if let enable = req.boolValue {
                let ok = lm.setLaunchAtLogin(enable)
                return IPCResponse(ok: ok, message: lm.statusDescription ?? (enable ? "Launch at login enabled" : "Launch at login disabled"), status: buildStatusDTO())
            } else {
                lm.refreshStatus()
                let stateText = lm.launchAtLogin ? "enabled" : "disabled"
                return IPCResponse(ok: true, message: "Launch at login is \(stateText) (\(lm.statusDescription ?? stateText))", status: buildStatusDTO())
            }

        case "setInputSource":
            guard let name = req.stringValue, let src = DisplayInputSource.from(name: name) else {
                return IPCResponse(ok: false, message: "Unknown input source. Use hdmi1, hdmi2, dp1, dp2, usbc, or tb.")
            }
            dm.switchInputSource(src, for: did)
            return IPCResponse(ok: true, message: "Switched display \(did) input source to \(src.label)", status: buildStatusDTO())

        case "setXDRBoost":
            let enabled = req.boolValue ?? true
            let factor = req.doubleValue ?? 1.6
            dm.setXDRBoost(enabled: enabled, factor: factor, for: did)
            return IPCResponse(ok: true, message: enabled ? "XDR Boost enabled (\(String(format: "%.2fx", factor))) on display \(did)" : "XDR Boost disabled on display \(did)", status: buildStatusDTO())

        case "setResolution":
            guard let w = req.intValue, let h = req.intValue2 else {
                return IPCResponse(ok: false, message: "Missing width/height")
            }
            let preferHiDPI = req.boolValue ?? true
            let targetHz = req.doubleValue ?? 60.0
            let modes = DisplayManager.enumerateModes(for: did, currentModeID: nil)
            let candidates = modes.filter { $0.width == w && $0.height == h }
            let filtered = candidates.filter { $0.isHiDPI == preferHiDPI }
            let pool = filtered.isEmpty ? candidates : filtered
            guard let best = pool.min(by: { abs($0.refreshRate - targetHz) < abs($1.refreshRate - targetHz) }) else {
                return IPCResponse(ok: false, message: "No matching resolution \(w)x\(h) found on display \(did)")
            }
            let ok = dm.applyDisplayMode(best, for: did)
            return IPCResponse(ok: ok, message: ok ? "Switched display \(did) to \(best.width)x\(best.height) (\(best.isHiDPI ? "HiDPI" : "LoDPI")) @ \(Int(best.refreshRate))Hz" : "Failed to switch display mode", status: buildStatusDTO())

        case "toggleForcedHiDPI":
            dm.toggleForcedHiDPI(for: did)
            return IPCResponse(ok: true, message: "Toggled 2x Retina Forced HiDPI for display \(did)", status: buildStatusDTO())

        case "createVirtual":
            let name = req.stringValue ?? "Nova Virtual Display"
            let w = req.intValue ?? 2560
            let h = req.intValue2 ?? 1440
            let hiDPI = req.boolValue ?? true
            let hdr = req.boolValue2 ?? false
            let hz = req.doubleValue ?? 60.0
            if let created = VirtualScreenManager.shared.createVirtualScreen(name: name, width: w, height: h, refreshRate: hz, hiDPI: hiDPI, hdr: hdr) {
                return IPCResponse(ok: true, message: "Created virtual display '\(created.name)' (ID: \(created.displayID), \(w)x\(h) \(hiDPI ? "HiDPI" : "LoDPI")\(hdr ? " HDR10" : ""))", status: buildStatusDTO())
            } else {
                return IPCResponse(ok: false, message: "Failed to create virtual display")
            }

        case "removeVirtual":
            if let targetVID = req.displayID, targetVID != 0 {
                VirtualScreenManager.shared.removeVirtualScreen(displayID: targetVID)
                return IPCResponse(ok: true, message: "Removed virtual display \(targetVID)", status: buildStatusDTO())
            } else {
                VirtualScreenManager.shared.removeAll()
                return IPCResponse(ok: true, message: "Removed all virtual displays", status: buildStatusDTO())
            }

        case "setLayoutLock":
            let lock = req.boolValue ?? true
            LayoutProtectionManager.shared.setLayoutLocked(lock)
            return IPCResponse(ok: true, message: lock ? "Multi-display layout lock enabled" : "Multi-display layout lock disabled", status: buildStatusDTO())

        case "saveLayoutProfile":
            let name = req.stringValue ?? "Default"
            let p = LayoutProtectionManager.shared.saveCurrentAsProfile(name: name)
            return IPCResponse(ok: true, message: "Saved layout profile '\(p.name)'", status: buildStatusDTO())

        case "applyLayoutProfile":
            let name = req.stringValue ?? "Default"
            let ok = LayoutProtectionManager.shared.applyProfile(name: name)
            return IPCResponse(ok: ok, message: ok ? "Applied layout profile '\(name)'" : "Profile '\(name)' not found or displays offline", status: buildStatusDTO())

        case "startDisplayPiP":
            let flipH = req.boolValue ?? false
            let dispName = dm.displays.first(where: { $0.displayID == did })?.name ?? "Display \(did)"
            let ok = await PiPStreamManager.shared.startDisplayPiP(displayID: did, displayName: dispName, flipHorizontal: flipH)
            return IPCResponse(ok: ok, message: ok ? "Started PiP window for '\(dispName)'" : (PiPStreamManager.shared.lastErrorMessage ?? "Failed to start PiP"), status: buildStatusDTO())

        case "stopAllPiP":
            PiPStreamManager.shared.stopAll()
            return IPCResponse(ok: true, message: "Closed all PiP windows", status: buildStatusDTO())

        case "panicReset":
            dm.panicResetAll()
            return IPCResponse(ok: true, message: "Executed full safety reset", status: buildStatusDTO())

        default:
            return IPCResponse(ok: false, message: "Unknown action '\(req.action)'")
        }
    }
}
