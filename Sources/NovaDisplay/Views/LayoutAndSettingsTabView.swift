import SwiftUI

private final class SettingsTabFormState: ObservableObject {
    @Published var newProfileName: String = ""
    @Published var copiedCLI: Bool = false
    @Published var copiedPmset: Bool = false
    @Published var showHotkeys: Bool = false
}

struct LayoutAndSettingsTabView: View {
    @ObservedObject var loginItemManager = LoginItemManager.shared
    @ObservedObject var layoutManager = LayoutProtectionManager.shared
    @ObservedObject var hotkeyManager = HotkeyAndOSDManager.shared
    @ObservedObject var displayManager = DisplayManager.shared
    @ObservedObject var iconManager = StatusBarIconManager.shared
    @ObservedObject var sleepGuard = SleepGuardManager.shared

    @StateObject private var form = SettingsTabFormState()

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            // 0. App Identity & Menu Bar Icon Style Picker
            CCModuleCard(padding: 10) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 9) {
                        if let appIcon = NSApplication.shared.applicationIconImage {
                            Image(nsImage: appIcon)
                                .resizable()
                                .interpolation(.high)
                                .frame(width: 34, height: 34)
                        }
                        VStack(alignment: .leading, spacing: 1.5) {
                            Text("NovaDisplay Pro")
                                .font(.system(size: 12, weight: .semibold))
                            Text("状态栏图标样式（点击实时切换）")
                                .font(.system(size: 9.5))
                                .foregroundStyle(Color.secondary)
                        }
                        Spacer()
                    }

                    HStack(spacing: 5) {
                        ForEach(MenuBarIconStyle.allCases) { style in
                            let selected = (iconManager.style == style)
                            Button {
                                iconManager.style = style
                            } label: {
                                HStack(spacing: 4) {
                                    Image(nsImage: StatusBarIconManager.renderIcon(style: style, asTemplate: true))
                                        .resizable()
                                        .interpolation(.high)
                                        .frame(width: 15, height: 15)
                                    Text(style.label)
                                        .font(.system(size: 10.5, weight: selected ? .semibold : .regular))
                                        .lineLimit(1)
                                }
                                .foregroundStyle(selected ? Color.accentColor : Color.primary)
                                .padding(.vertical, 5)
                                .frame(maxWidth: .infinity)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(selected ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.055))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .strokeBorder(selected ? Color.accentColor : Color.clear, lineWidth: 1)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            // 1. Launch at Login + Media Key Interception
            CCModuleCard(padding: 10) {
                VStack(alignment: .leading, spacing: 9) {
                    HStack(spacing: 8) {
                        Image(systemName: loginItemManager.launchAtLogin ? "power.circle.fill" : "power.circle")
                            .foregroundStyle(loginItemManager.launchAtLogin ? Color.green : Color.secondary)
                            .font(.system(size: 14))
                        VStack(alignment: .leading, spacing: 1) {
                            Text("开机自动启动")
                                .font(.system(size: 11.5, weight: .semibold))
                            Text("登录 macOS 后自动在菜单栏静默运行")
                                .font(.system(size: 9.5))
                                .foregroundStyle(Color.secondary)
                        }
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { loginItemManager.launchAtLogin },
                            set: { _ = loginItemManager.setLaunchAtLogin($0) }
                        ))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                    }

                    if loginItemManager.needsSystemApproval {
                        HStack {
                            Text("请在「系统设置 → 登录项与扩展」中允许")
                                .font(.system(size: 9.5))
                                .foregroundStyle(Color.orange)
                            Spacer()
                            Button("打开设置") { loginItemManager.openLoginItemsSettings() }
                                .buttonStyle(.bordered)
                                .tint(.orange)
                                .controlSize(.mini)
                        }
                    }

                    Divider().opacity(0.3)

                    HStack(spacing: 8) {
                        Image(systemName: "keyboard")
                            .foregroundStyle(hotkeyManager.interceptMediaKeysOnExternal ? Color.accentColor : Color.secondary)
                            .font(.system(size: 13))
                        VStack(alignment: .leading, spacing: 1) {
                            Text("接管键盘亮度与音量键")
                                .font(.system(size: 11.5, weight: .semibold))
                            Text("仅在音源为外接屏时拦截 F10/F11/F12")
                                .font(.system(size: 9.5))
                                .foregroundStyle(Color.secondary)
                        }
                        Spacer()
                        Toggle("", isOn: $hotkeyManager.interceptMediaKeysOnExternal)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                    }

                    if hotkeyManager.interceptMediaKeysOnExternal && !hotkeyManager.isAccessibilityTrusted {
                        HStack {
                            Text("开启辅助功能以屏蔽系统灰色禁音框")
                                .font(.system(size: 9.5))
                                .foregroundStyle(Color.orange)
                            Spacer()
                            Button("授权") { hotkeyManager.refreshAccessibilityStatus(prompt: true) }
                                .buttonStyle(.bordered)
                                .tint(.orange)
                                .controlSize(.mini)
                        }
                    }
                }
            }

            // 1.5 HDMI Lock-Screen Anti-Wake Sleep Guard
            CCModuleCard(padding: 10) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: sleepGuard.isEnabled ? "moon.zzz.fill" : "moon.zzz")
                            .foregroundStyle(sleepGuard.isEnabled ? Color.indigo : Color.secondary)
                            .font(.system(size: 13.5))
                        VStack(alignment: .leading, spacing: 1) {
                            Text("HDMI 锁屏防唤醒守护")
                                .font(.system(size: 11.5, weight: .semibold))
                            Text("无声/锁屏自动断流音频并冻结 DDC 探测，防止循环亮屏")
                                .font(.system(size: 9.5))
                                .foregroundStyle(Color.secondary)
                        }
                        Spacer()
                        Toggle("", isOn: $sleepGuard.isEnabled)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                    }

                    if sleepGuard.isEnabled {
                        Divider().opacity(0.3)

                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 4) {
                                    Text("不断流 · OLED 纯黑待机")
                                        .font(.system(size: 10.5, weight: .semibold))
                                    CCMicroBadge(text: "推荐", tint: .indigo)
                                }
                                Text("锁屏 4 秒后维持 HDMI 同步并输出 0 nit 纯黑，彻底杜绝扩展坞弹「无信号」循环；动键鼠毫秒级秒亮")
                                    .font(.system(size: 9))
                                    .foregroundStyle(Color.secondary)
                            }
                            Spacer()
                            Toggle("", isOn: $sleepGuard.blackoutStandbyOnLock)
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.mini)
                        }

                        if !sleepGuard.blackoutStandbyOnLock {
                            Divider().opacity(0.3)

                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("锁屏主动发送 DDC 待机 (VCP 0xD6)")
                                        .font(.system(size: 10.5, weight: .medium))
                                    Text("锁屏 2 秒后通知显示器进传统断流待机")
                                        .font(.system(size: 9))
                                        .foregroundStyle(Color.secondary)
                                }
                                Spacer()
                                Toggle("", isOn: $sleepGuard.sendDDCStandbyOnLock)
                                    .labelsHidden()
                                    .toggleStyle(.switch)
                                    .controlSize(.mini)
                            }
                        }
                    }
                }
            }

            // 2. Multi-Display Layout Lock & Profiles
            CCModuleCard(padding: 10) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: layoutManager.isLayoutLocked ? "lock.display" : "display.2")
                            .foregroundStyle(layoutManager.isLayoutLocked ? Color.green : Color.secondary)
                            .font(.system(size: 13.5))
                        VStack(alignment: .leading, spacing: 1) {
                            Text("多屏防错乱布局锁定")
                                .font(.system(size: 11.5, weight: .semibold))
                            Text("睡眠唤醒后自动恢复多屏排列坐标")
                                .font(.system(size: 9.5))
                                .foregroundStyle(Color.secondary)
                        }
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { layoutManager.isLayoutLocked },
                            set: { layoutManager.setLayoutLocked($0) }
                        ))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                    }

                    if layoutManager.isLayoutLocked {
                        HStack {
                            Text("已锁定 \(layoutManager.lockedSnapshot?.displays.count ?? 0) 台屏幕坐标")
                                .font(.system(size: 9.5))
                                .foregroundStyle(Color.green)
                            Spacer()
                            Button("更新快照") { layoutManager.refreshLockedSnapshot() }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                        }
                    }

                    Divider().opacity(0.3)

                    HStack(spacing: 6) {
                        TextField("输入布局方案名（如：办公双屏）", text: $form.newProfileName)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                        Button("保存") {
                            _ = layoutManager.saveCurrentAsProfile(name: form.newProfileName)
                            form.newProfileName = ""
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }

                    if !layoutManager.savedProfiles.isEmpty {
                        ForEach(layoutManager.savedProfiles) { profile in
                            HStack(spacing: 6) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(profile.name)
                                        .font(.system(size: 11, weight: .semibold))
                                    Text("\(profile.displays.count) 屏 · \(profile.displays.map { "\($0.width)×\($0.height)" }.joined(separator: " + "))")
                                        .font(.system(size: 9.5))
                                        .foregroundStyle(Color.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Button("恢复") { _ = layoutManager.applyProfile(name: profile.name) }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                Button {
                                    layoutManager.deleteProfile(name: profile.name)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 10))
                                        .foregroundStyle(Color.red)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                            .padding(6)
                            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                    }
                }
            }

            // 3. Global Hotkeys Reference (Collapsible)
            CCModuleCard(padding: 4) {
                CCDisclosureRow(
                    icon: "command",
                    title: "全局快捷键说明",
                    summary: "⌃⌥⌘ + 方向/H/X/R",
                    isExpanded: $form.showHotkeys
                ) {
                    VStack(alignment: .leading, spacing: 4) {
                        hotkeyRow("F10 / F11 / F12", "外接屏音量与静音")
                        hotkeyRow("⌃⌥⌘ ← / → / M", "免授权音量加减与静音")
                        hotkeyRow("⌃⌥⌘ ↑ / ↓", "屏幕亮度与极暗护眼")
                        hotkeyRow("⌃⌥⌘ H", "切换 HDR / 高刷自适应 HDR")
                        hotkeyRow("⌃⌥⌘ X", "开关 XDR 峰值亮度激发")
                        hotkeyRow("⌃⌥⌘ R", "紧急安全复原全部设置")
                    }
                }
            }

            // 4. CLI & Safety Reset
            CCModuleCard(padding: 10) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label("CLI 命令行工具", systemImage: "terminal")
                            .font(.system(size: 11.5, weight: .semibold))
                        Spacer()
                        Button(form.copiedCLI ? "已复制" : "复制命令") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString("novadisplay status", forType: .string)
                            form.copiedCLI = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { form.copiedCLI = false }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }

                    Text("novadisplay status | hdr | colormodes | autostart on")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)

                    HStack(spacing: 8) {
                        Button {
                            displayManager.panicResetAll()
                        } label: {
                            Label("全局安全复原", systemImage: "arrow.counterclockwise.circle")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button(role: .destructive) {
                            NSApplication.shared.terminate(nil)
                        } label: {
                            Label("退出", systemImage: "power")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red.opacity(0.85))
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    private func hotkeyRow(_ keys: String, _ desc: String) -> some View {
        HStack {
            Text(keys)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(Color.primary)
            Spacer()
            Text(desc)
                .font(.system(size: 10))
                .foregroundStyle(Color.secondary)
        }
    }
}
