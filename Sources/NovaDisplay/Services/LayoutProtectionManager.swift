import AppKit
import CoreGraphics
import CNovaDisplayBridge

@MainActor
public final class LayoutProtectionManager: ObservableObject {
    public static let shared = LayoutProtectionManager()

    @Published public private(set) var isLayoutLocked: Bool = false
    @Published public private(set) var lockedSnapshot: LayoutProfile?
    @Published public private(set) var savedProfiles: [LayoutProfile] = []
    @Published public private(set) var lastRestoreStatus: String?

    private let profilesDefaultsKey = "NovaDisplay.SavedLayoutProfiles"
    private let lockEnabledKey = "NovaDisplay.LayoutLockEnabled"
    private let lockedSnapshotKey = "NovaDisplay.LockedSnapshot"
    private var isApplyingRestore = false

    private init() {
        loadFromDefaults()
        setupWakeObserver()
    }

    public func setLayoutLocked(_ locked: Bool) {
        isLayoutLocked = locked
        if locked {
            lockedSnapshot = captureCurrentProfile(name: "LockedLayout")
            lastRestoreStatus = "已锁定当前多屏排列与分辨率"
        } else {
            lockedSnapshot = nil
            lastRestoreStatus = "已解除多屏布局锁定"
        }
        saveToDefaults()
    }

    public func refreshLockedSnapshot() {
        guard isLayoutLocked else { return }
        lockedSnapshot = captureCurrentProfile(name: "LockedLayout")
        lastRestoreStatus = "已更新锁定快照"
        saveToDefaults()
    }

    @discardableResult
    public func saveCurrentAsProfile(name: String) -> LayoutProfile {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty ? "布局方案 \(savedProfiles.count + 1)" : trimmed
        let profile = captureCurrentProfile(name: finalName)
        savedProfiles.removeAll { $0.name == finalName }
        savedProfiles.insert(profile, at: 0)
        saveToDefaults()
        lastRestoreStatus = "已保存方案「\(finalName)」"
        return profile
    }

    public func deleteProfile(name: String) {
        savedProfiles.removeAll { $0.name == name }
        saveToDefaults()
    }

    @discardableResult
    public func applyProfile(name: String) -> Bool {
        guard let profile = savedProfiles.first(where: { $0.name == name }) else { return false }
        let ok = restore(profile: profile)
        lastRestoreStatus = ok ? "已恢复布局「\(name)」" : "部分显示器未连接，已尽力恢复「\(name)」"
        return ok
    }

    public func handleScreenReconfigurationIfLocked() {
        guard !SleepGuardManager.shared.isInProtectedSleep else { return }
        guard isLayoutLocked, !isApplyingRestore, let snapshot = lockedSnapshot else { return }
        // Check if current arrangement drifted from lockedSnapshot
        if hasLayoutDrifted(from: snapshot) {
            _ = restore(profile: snapshot)
            lastRestoreStatus = "检测到屏幕位置变动，已自动修正多屏布局"
        }
    }

    // MARK: - Capture & Restore Engine

    public func captureCurrentProfile(name: String) -> LayoutProfile {
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &displayIDs, &count) == .success else {
            return LayoutProfile(name: name, createdAt: Date(), displays: [])
        }

        var items: [SavedDisplayGeometry] = []
        for i in 0..<Int(count) {
            let did = displayIDs[i]
            guard let uuid = NDGetDisplayUUIDString(did) else { continue }
            let bounds = CGDisplayBounds(did)
            let mode = CGDisplayCopyDisplayMode(did)
            let w = mode?.width ?? Int(bounds.width)
            let h = mode?.height ?? Int(bounds.height)
            let pw = mode?.pixelWidth ?? w
            let hz = mode?.refreshRate ?? 60.0

            let mirrorMasterID = CGDisplayMirrorsDisplay(did)
            let mirrorUUID: String? = (mirrorMasterID != kCGNullDirectDisplay) ? NDGetDisplayUUIDString(mirrorMasterID) : nil

            let screenName = TransferAndOverlayEngine.screen(for: did)?.localizedName ?? "Display \(did)"

            items.append(
                SavedDisplayGeometry(
                    uuid: uuid,
                    name: screenName,
                    originX: Int32(bounds.origin.x.rounded()),
                    originY: Int32(bounds.origin.y.rounded()),
                    width: w,
                    height: h,
                    isHiDPI: pw > w,
                    refreshRate: hz,
                    isMain: CGDisplayIsMain(did) != 0,
                    mirrorMasterUUID: mirrorUUID
                )
            )
        }

        return LayoutProfile(name: name, createdAt: Date(), displays: items)
    }

    public func restore(profile: LayoutProfile) -> Bool {
        guard !profile.displays.isEmpty else { return false }
        isApplyingRestore = true
        defer {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.isApplyingRestore = false
            }
        }

        var configRef: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configRef) == .success, let config = configRef else {
            return false
        }

        var appliedCount = 0
        // Order main display first (origin 0,0 defines primary monitor in CoreGraphics!)
        let ordered = profile.displays.sorted { ($0.isMain ? 0 : 1) < ($1.isMain ? 0 : 1) }

        for item in ordered {
            let did = NDGetDisplayIDFromUUIDString(item.uuid)
            guard did != kCGNullDirectDisplay else { continue }

            // 1. Restore mirror state
            if let masterUUID = item.mirrorMasterUUID {
                let masterID = NDGetDisplayIDFromUUIDString(masterUUID)
                if masterID != kCGNullDirectDisplay {
                    CGConfigureDisplayMirrorOfDisplay(config, did, masterID)
                }
            } else {
                CGConfigureDisplayMirrorOfDisplay(config, did, kCGNullDirectDisplay)
                // 2. Restore origin (setting (0,0) assigns main display)
                CGConfigureDisplayOrigin(config, did, item.originX, item.originY)
            }

            // 3. Restore best matching display mode
            if let bestMode = Self.findMatchingMode(
                for: did,
                width: item.width,
                height: item.height,
                isHiDPI: item.isHiDPI,
                refreshRate: item.refreshRate
            ) {
                CGConfigureDisplayWithDisplayMode(config, did, bestMode, nil)
            }
            appliedCount += 1
        }

        if appliedCount > 0 {
            return CGCompleteDisplayConfiguration(config, .forSession) == .success
        } else {
            CGCancelDisplayConfiguration(config)
            return false
        }
    }

    private func hasLayoutDrifted(from profile: LayoutProfile) -> Bool {
        for item in profile.displays {
            let did = NDGetDisplayIDFromUUIDString(item.uuid)
            guard did != kCGNullDirectDisplay else { continue }
            if item.mirrorMasterUUID == nil {
                let bounds = CGDisplayBounds(did)
                if abs(Int32(bounds.origin.x.rounded()) - item.originX) > 2 ||
                   abs(Int32(bounds.origin.y.rounded()) - item.originY) > 2 {
                    return true
                }
            }
        }
        return false
    }

    private static func findMatchingMode(
        for displayID: CGDirectDisplayID,
        width: Int,
        height: Int,
        isHiDPI: Bool,
        refreshRate: Double
    ) -> CGDisplayMode? {
        let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(displayID, opts) as? [CGDisplayMode] else { return nil }
        let sameSize = modes.filter { $0.width == width && $0.height == height }
        guard !sameSize.isEmpty else { return nil }

        let dpiFiltered = sameSize.filter { ($0.pixelWidth > $0.width) == isHiDPI }
        let pool = dpiFiltered.isEmpty ? sameSize : dpiFiltered

        return pool.min { a, b in
            abs(a.refreshRate - refreshRate) < abs(b.refreshRate - refreshRate)
        }
    }

    private func setupWakeObserver() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // Wait ~1.5s after wake so external DP/HDMI monitors finish link training
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                Task { @MainActor [weak self] in
                    self?.handleScreenReconfigurationIfLocked()
                }
            }
        }
    }

    private func loadFromDefaults() {
        let ud = UserDefaults.standard
        if let data = ud.data(forKey: profilesDefaultsKey),
           let decoded = try? JSONDecoder().decode([LayoutProfile].self, from: data) {
            savedProfiles = decoded
        }
        isLayoutLocked = ud.bool(forKey: lockEnabledKey)
        if let snapData = ud.data(forKey: lockedSnapshotKey),
           let snap = try? JSONDecoder().decode(LayoutProfile.self, from: snapData) {
            lockedSnapshot = snap
        } else if isLayoutLocked {
            isLayoutLocked = false
        }
    }

    private func saveToDefaults() {
        let ud = UserDefaults.standard
        if let data = try? JSONEncoder().encode(savedProfiles) {
            ud.set(data, forKey: profilesDefaultsKey)
        }
        ud.set(isLayoutLocked, forKey: lockEnabledKey)
        if let snap = lockedSnapshot, let snapData = try? JSONEncoder().encode(snap) {
            ud.set(snapData, forKey: lockedSnapshotKey)
        } else {
            ud.removeObject(forKey: lockedSnapshotKey)
        }
    }
}
