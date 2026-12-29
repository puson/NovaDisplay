import SwiftUI

private final class PiPTabFormState: ObservableObject {
    @Published var selectedWindowID: CGWindowID?
    @Published var teleprompterFlipH: Bool = false
    @Published var selectedFPS: Int = 30
}

struct PiPStreamTabView: View {
    @ObservedObject var pipManager = PiPStreamManager.shared
    @ObservedObject var displayManager = DisplayManager.shared

    @StateObject private var form = PiPTabFormState()

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if !pipManager.hasScreenCapturePermission {
                CCModuleCard(padding: 10) {
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.shield.fill")
                                .foregroundStyle(Color.orange)
                                .font(.system(size: 14))
                            VStack(alignment: .leading, spacing: 1) {
                                Text("需要「录屏与系统录音」权限")
                                    .font(.system(size: 11.5, weight: .semibold))
                                Text("在系统设置打开开关后，若未自动识别可点「重启生效」")
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(Color.secondary)
                            }
                            Spacer()
                        }

                        HStack(spacing: 6) {
                            Button("打开系统设置") {
                                Task {
                                    let ok = await pipManager.checkAndRequestPermission()
                                    if ok {
                                        await pipManager.refreshAvailableWindows()
                                    }
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)
                            .controlSize(.mini)

                            Button("已开启 · 重启生效") {
                                pipManager.relaunchApplication()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)

                            Spacer()
                        }
                    }
                }
            }

            if let err = pipManager.lastErrorMessage {
                Text(err)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color.red)
                    .padding(.horizontal, 4)
            }

            // 1. Active PiP Windows (Pinned on top when active)
            if !pipManager.sessions.isEmpty {
                CCModuleCard(padding: 10) {
                    VStack(alignment: .leading, spacing: 7) {
                        HStack {
                            Text("运行中的画中画 (\(pipManager.sessions.count))")
                                .font(.system(size: 11.5, weight: .semibold))
                            Spacer()
                            Button("解除穿透") { pipManager.disableAllClickThrough() }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            Button("全部关闭") { pipManager.stopAll() }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                        }

                        ForEach(pipManager.sessions) { session in
                            ActivePiPRowView(session: session) {
                                pipManager.stopSession(id: session.id)
                            }
                        }
                    }
                }
            }

            // 2. Capture Entire Screen
            CCModuleCard(padding: 10) {
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        Text("屏幕实时画中画")
                            .font(.system(size: 11.5, weight: .semibold))
                        Spacer()
                        Toggle("镜像", isOn: $form.teleprompterFlipH)
                            .toggleStyle(.checkbox)
                            .controlSize(.mini)
                            .font(.system(size: 10))
                        Picker("", selection: $form.selectedFPS) {
                            Text("30fps").tag(30)
                            Text("60fps").tag(60)
                        }
                        .labelsHidden()
                        .frame(width: 66)
                        .controlSize(.mini)
                    }

                    ForEach(displayManager.displays) { disp in
                        HStack(spacing: 7) {
                            Image(systemName: disp.isVirtual ? "sparkles.tv" : "display")
                                .font(.system(size: 11.5))
                                .foregroundStyle(disp.isVirtual ? Color.purple : Color.accentColor)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(disp.name)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .lineLimit(1)
                                Text(verbatim: "\(disp.width)×\(disp.height)")
                                    .font(.system(size: 9.5, design: .monospaced))
                                    .foregroundStyle(Color.secondary)
                            }
                            Spacer()
                            Button {
                                Task {
                                    _ = await pipManager.startDisplayPiP(
                                        displayID: disp.displayID,
                                        displayName: disp.name,
                                        flipHorizontal: form.teleprompterFlipH,
                                        fps: form.selectedFPS
                                    )
                                }
                            } label: {
                                Label("开启", systemImage: "pip.enter")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.mini)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5.5)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
            }

            // 3. Capture App Window
            CCModuleCard(padding: 10) {
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        Text("捕获指定应用窗口")
                            .font(.system(size: 11.5, weight: .semibold))
                        Spacer()
                        Button {
                            Task { await pipManager.refreshAvailableWindows() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 10))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .help("刷新窗口列表")
                    }

                    Picker("选择窗口", selection: $form.selectedWindowID) {
                        Text("选择要置顶悬浮的应用窗口...").tag(Optional<CGWindowID>.none)
                        ForEach(pipManager.availableWindows) { win in
                            Text(win.title).tag(Optional(win.id))
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)

                    Button {
                        guard let wid = form.selectedWindowID else { return }
                        Task {
                            _ = await pipManager.startWindowPiP(
                                windowID: wid,
                                flipHorizontal: form.teleprompterFlipH,
                                fps: form.selectedFPS
                            )
                        }
                    } label: {
                        Label("开启窗口悬浮置顶", systemImage: "macwindow.on.rectangle")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(form.selectedWindowID == nil)
                }
            }
        }
        .task {
            await pipManager.refreshAvailableWindows()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            Task {
                await pipManager.refreshAvailableWindows()
            }
        }
    }
}

private struct ActivePiPRowView: View {
    @ObservedObject var session: PiPSession
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(session.title)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                Spacer()
                Toggle("穿透", isOn: $session.isClickThrough)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(.system(size: 10))
                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Color.secondary)
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 6) {
                Button(session.flipHorizontal ? "镜像:开" : "镜像") {
                    session.flipHorizontal.toggle()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)

                Button("旋转 \(session.rotationDegrees)°") {
                    session.rotationDegrees = (session.rotationDegrees + 90) % 360
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)

                Spacer()
                Text("透明度 \(Int((session.opacity * 100).rounded()))%")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(Color.secondary)
            }

            Slider(value: $session.opacity, in: 0.25...1.0)
                .controlSize(.mini)
        }
        .padding(8)
        .background(Color.accentColor.opacity(0.09), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }
}
