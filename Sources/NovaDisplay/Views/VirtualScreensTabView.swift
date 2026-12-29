import SwiftUI

private final class VirtualTabFormState: ObservableObject {
    @Published var customName: String = "Nova 虚拟屏"
    @Published var customWidth: String = "2560"
    @Published var customHeight: String = "1440"
    @Published var customRefreshRate: Double = 60.0
    @Published var customHiDPI: Bool = true
    @Published var customHDR: Bool = false
}

struct VirtualScreensTabView: View {
    @ObservedObject var virtualManager = VirtualScreenManager.shared
    @ObservedObject var displayManager = DisplayManager.shared

    @StateObject private var form = VirtualTabFormState()

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            // 1. Active Virtual Screens (Pinned on top when running)
            if !virtualManager.activeScreens.isEmpty {
                CCModuleCard(padding: 10) {
                    VStack(alignment: .leading, spacing: 7) {
                        HStack {
                            Text("运行中的虚拟屏幕 (\(virtualManager.activeScreens.count))")
                                .font(.system(size: 11.5, weight: .semibold))
                            Spacer()
                            Button("全部移除") {
                                virtualManager.removeAll()
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                    displayManager.refreshDisplays()
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }

                        ForEach(virtualManager.activeScreens) { vScreen in
                            HStack(spacing: 7) {
                                Image(systemName: "sparkles.tv.fill")
                                    .font(.system(size: 12))
                                    .foregroundStyle(Color.purple)

                                VStack(alignment: .leading, spacing: 1) {
                                    Text(vScreen.name)
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .lineLimit(1)
                                    Text(verbatim: "\(vScreen.width)×\(vScreen.height) @ \(Int(vScreen.refreshRate))Hz · \(vScreen.hiDPI ? "HiDPI" : "LoDPI")\(vScreen.hdr ? " · HDR" : "")")
                                        .font(.system(size: 9.5))
                                        .foregroundStyle(Color.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 4)

                                Button {
                                    Task {
                                        _ = await PiPStreamManager.shared.startDisplayPiP(displayID: vScreen.displayID, displayName: vScreen.name)
                                    }
                                } label: {
                                    Image(systemName: "pip.enter")
                                        .font(.system(size: 10.5))
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                .help("画中画预览")

                                Button {
                                    virtualManager.removeVirtualScreen(id: vScreen.id)
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                        displayManager.refreshDisplays()
                                    }
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 10))
                                        .foregroundStyle(Color.red)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                            .padding(7)
                            .background(Color.purple.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }
                }
            }

            // 2. Preset Grid
            CCModuleCard(padding: 10) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("一键创建虚拟显示器")
                            .font(.system(size: 11.5, weight: .semibold))
                        Spacer()
                        Text("免硬件欺骗器")
                            .font(.system(size: 9.5))
                            .foregroundStyle(Color.secondary)
                    }

                    let cols = [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)]
                    LazyVGrid(columns: cols, spacing: 6) {
                        ForEach(VirtualScreenPreset.allCases) { preset in
                            Button {
                                let sz = preset.logicalSize
                                _ = virtualManager.createVirtualScreen(
                                    name: preset.shortTitle,
                                    width: sz.width,
                                    height: sz.height,
                                    refreshRate: 60.0,
                                    hiDPI: true
                                )
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                                    displayManager.refreshDisplays()
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(preset.shortTitle)
                                            .font(.system(size: 11, weight: .semibold))
                                            .lineLimit(1)
                                        let sz = preset.logicalSize
                                        Text(verbatim: "\(sz.width)×\(sz.height)")
                                            .font(.system(size: 9.5, design: .monospaced))
                                            .foregroundStyle(Color.secondary)
                                    }
                                    Spacer(minLength: 2)
                                    Image(systemName: "plus.circle.fill")
                                        .font(.system(size: 12))
                                        .foregroundStyle(Color.accentColor)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                                .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            // 3. Custom Spec Builder (Compact 2-row Control Center layout)
            CCModuleCard(padding: 10) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("自定义虚拟屏参数")
                        .font(.system(size: 11.5, weight: .semibold))

                    HStack(spacing: 6) {
                        TextField("名称", text: $form.customName)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)

                        Picker("", selection: $form.customRefreshRate) {
                            Text("60Hz").tag(60.0)
                            Text("120Hz").tag(120.0)
                            Text("144Hz").tag(144.0)
                            Text("240Hz").tag(240.0)
                        }
                        .labelsHidden()
                        .frame(width: 74)
                        .controlSize(.small)
                    }

                    HStack(spacing: 6) {
                        TextField("宽", text: $form.customWidth)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                        Text("×")
                            .font(.system(size: 11))
                            .foregroundStyle(Color.secondary)
                        TextField("高", text: $form.customHeight)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)

                        Toggle("HiDPI", isOn: $form.customHiDPI)
                            .toggleStyle(.checkbox)
                            .controlSize(.mini)
                            .font(.system(size: 10.5))

                        Toggle("HDR", isOn: $form.customHDR)
                            .toggleStyle(.checkbox)
                            .controlSize(.mini)
                            .font(.system(size: 10.5))
                    }

                    Button {
                        let w = Int(form.customWidth) ?? 2560
                        let h = Int(form.customHeight) ?? 1440
                        let finalName = form.customName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Nova Virtual" : form.customName
                        _ = virtualManager.createVirtualScreen(
                            name: finalName,
                            width: w,
                            height: h,
                            refreshRate: form.customRefreshRate,
                            hiDPI: form.customHiDPI,
                            hdr: form.customHDR
                        )
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                            displayManager.refreshDisplays()
                        }
                    } label: {
                        Label("创建虚拟显示器", systemImage: "plus")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
        }
    }
}
