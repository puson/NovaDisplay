import AppKit
import Foundation
import ServiceManagement

@MainActor
public final class LoginItemManager: ObservableObject {
    public static let shared = LoginItemManager()

    @Published public private(set) var launchAtLogin: Bool = false
    @Published public private(set) var needsSystemApproval: Bool = false
    @Published public private(set) var statusDescription: String? = nil

    private let launchAgentLabel = "com.puson.novadisplay"

    private var launchAgentURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
            .appendingPathComponent("\(launchAgentLabel).plist")
    }

    private init() {
        refreshStatus()
    }

    public func refreshStatus() {
        let smStatus = SMAppService.mainApp.status
        let hasAgentFile = FileManager.default.fileExists(atPath: launchAgentURL.path)

        switch smStatus {
        case .enabled:
            launchAtLogin = true
            needsSystemApproval = false
            statusDescription = "已开启（macOS 登录项已生效，重启后自动静默驻留菜单栏）"
        case .requiresApproval:
            launchAtLogin = true
            needsSystemApproval = true
            statusDescription = "需在「系统设置 → 通用 → 登录项与扩展」中允许 NovaDisplay"
        case .notRegistered, .notFound:
            if hasAgentFile {
                launchAtLogin = true
                needsSystemApproval = false
                statusDescription = "已开启（LaunchAgent 自动登录守护已生效）"
            } else {
                launchAtLogin = false
                needsSystemApproval = false
                statusDescription = nil
            }
        @unknown default:
            launchAtLogin = hasAgentFile
            needsSystemApproval = false
            statusDescription = hasAgentFile ? "已开启" : nil
        }
    }

    @discardableResult
    public func setLaunchAtLogin(_ enabled: Bool) -> Bool {
        if enabled {
            // Remove any legacy fallback plist first so macOS never launches duplicate instances
            removeFallbackLaunchAgent()

            do {
                try SMAppService.mainApp.register()
                let st = SMAppService.mainApp.status
                if st == .enabled {
                    launchAtLogin = true
                    needsSystemApproval = false
                    statusDescription = "已开启开机自动启动（重启后将在菜单栏静默运行）"
                    return true
                } else if st == .requiresApproval {
                    launchAtLogin = true
                    needsSystemApproval = true
                    statusDescription = "已提交注册，请在系统设置「登录项与扩展」中开启允许"
                    return true
                }
            } catch {
                // Fall back to user LaunchAgent when SMAppService rejects a non-/Applications dev path
            }

            if installFallbackLaunchAgent() {
                launchAtLogin = true
                needsSystemApproval = false
                statusDescription = "已开启开机自动启动（重启后将在菜单栏静默运行）"
                return true
            }

            refreshStatus()
            statusDescription = "注册开机自启失败，请手动在「系统设置 → 通用 → 登录项」中添加 NovaDisplay"
            return false
        } else {
            do {
                if SMAppService.mainApp.status == .enabled || SMAppService.mainApp.status == .requiresApproval {
                    try SMAppService.mainApp.unregister()
                }
            } catch {
                // Ignore if not registered via SMAppService
            }
            removeFallbackLaunchAgent()
            launchAtLogin = false
            needsSystemApproval = false
            statusDescription = "已关闭开机自动启动"
            return true
        }
    }

    public func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    private func installFallbackLaunchAgent() -> Bool {
        let appPath = Bundle.main.bundlePath
        guard appPath.hasSuffix(".app") else { return false }

        let dir = launchAgentURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let plist: [String: Any] = [
                "Label": launchAgentLabel,
                "ProgramArguments": ["/usr/bin/open", "-a", appPath, "--args", "--background"],
                "RunAtLoad": true,
                "LimitLoadToSessionType": "Aqua"
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: launchAgentURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    private func removeFallbackLaunchAgent() {
        try? FileManager.default.removeItem(at: launchAgentURL)
    }
}
