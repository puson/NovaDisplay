import Foundation
import CoreGraphics
import CNovaDisplayBridge
import NovaDisplayShared

// MARK: - CLI Argument Helpers

struct CLIArgs {
    let positionals: [String]
    let flags: Set<String>
    let options: [String: String]

    init(_ rawArgs: [String]) {
        var pos: [String] = []
        var flg: Set<String> = []
        var opt: [String: String] = [:]

        var i = 0
        while i < rawArgs.count {
            let token = rawArgs[i]
            if token.hasPrefix("--") {
                let key = String(token.dropFirst(2)).lowercased()
                if i + 1 < rawArgs.count && !rawArgs[i + 1].hasPrefix("-") {
                    opt[key] = rawArgs[i + 1]
                    i += 2
                } else {
                    flg.insert(key)
                    i += 1
                }
            } else if token.hasPrefix("-") && token.count > 1 && Double(token) == nil {
                let key = String(token.dropFirst(1)).lowercased()
                flg.insert(key)
                i += 1
            } else {
                pos.append(token)
                i += 1
            }
        }
        self.positionals = pos
        self.flags = flg
        self.options = opt
    }

    func uint32(_ key: String) -> UInt32? {
        guard let v = options[key] else { return nil }
        return UInt32(v)
    }

    func int(_ key: String) -> Int? {
        guard let v = options[key] else { return nil }
        return Int(v)
    }

    func double(_ key: String) -> Double? {
        guard let v = options[key] else { return nil }
        return Double(v)
    }
}

func printUsage() {
    let text = """
    NovaDisplay Pro CLI (novadisplay) v1.1.0 — macOS Display, HiDPI & Force HDR Tool

    用法:
      novadisplay status [--json]
      novadisplay modes [--display <ID或序号>]
      novadisplay colormodes [--display <ID或序号>]
      novadisplay hdr <on|off|toggle|force|native|confirm|revert> [--confirm] [--display <ID或序号>]
      novadisplay colormode --id <ColorID> [--confirm] [--display <ID或序号>]
      novadisplay set [--display <ID或序号>] [--brightness <0-100>] [--dim <0-90>]
                      [--warmth <-100..100>] [--contrast <0-100>] [--volume <0-100>]
                      [--mute] [--input <hdmi1|hdmi2|dp1|dp2|usbc|tb>]
      novadisplay mode --width <宽> --height <高> [--hidpi|--lodpi] [--hz <刷新率>] [--display <ID或序号>]
      novadisplay hidpi [--display <外接屏ID或序号>]
      novadisplay xdr <on|off> [--boost <1.1-2.2>] [--display <ID或序号>]
      novadisplay dummy create [--name <名称>] [--width <2560>] [--height <1440>] [--hz <60>] [--lodpi] [--hdr]
      novadisplay dummy remove [--display <虚拟屏ID>]
      novadisplay layout <lock|unlock|save|apply> [方案名]
      novadisplay pip <start|stop> [--display <ID或序号>] [--flip-h]
      novadisplay reset
    """
    print(text)
}

func printFormattedStatus(_ status: AppStatusDTO) {
    print("NovaDisplay Pro v\(status.version)  |  多屏布局锁定: \(status.layoutLocked ? "已开启" : "未开启")  |  活动 PiP: \(status.activePiPCount)")
    print(String(repeating: "─", count: 82))
    for (idx, d) in status.displays.enumerated() {
        let hdrBadge: String? = {
            if d.isForcedHDR { return "强制HDR已开启" }
            if d.isHDREnabled { return "HDR已开启" }
            if d.supportsSystemHDR { return "支持原生HDR" }
            if d.supportsForcedHDR { return "可强制HDR(高刷直通)" }
            return nil
        }()

        let tags = [
            d.isMain ? "主屏" : nil,
            d.isBuiltin ? "内置" : (d.isVirtual ? "虚拟屏" : "外接"),
            d.isHiDPI ? "HiDPI" : "LoDPI",
            d.supportsDDC ? "DDC" : nil,
            hdrBadge,
            d.maxPotentialEDR > 1.05 ? "EDR(\(String(format: "%.1fx", d.maxPotentialEDR)))" : nil
        ].compactMap { $0 }.joined(separator: ", ")

        print("[\(idx + 1)] \(d.name)  (ID: \(d.displayID))  [\(tags)]")
        print("    分辨率: \(d.width)×\(d.height) @ \(Int(d.refreshRate.rounded()))Hz (渲染像素 \(d.pixelWidth)×\(d.pixelHeight))  |  色彩链路: \(d.activeColorModeSummary)")
        let volDesc: String = {
            if d.volumeControlMode == "DDC" { return "\(Int((d.volume * 100).rounded()))%(DDC)" }
            if d.volumeControlMode == "VirtualDriver" { return d.isMuted ? "静音(原生虚拟声卡)" : "\(Int((d.volume * 100).rounded()))%(原生虚拟声卡)" }
            if d.volumeControlMode == "Software" { return d.isMuted ? "静音(软件调音)" : "\(Int((d.volume * 100).rounded()))%(软件调音)" }
            return "无"
        }()
        print("    亮度: \(Int((d.brightness * 100).rounded()))%  |  极暗调光: -\(Int((d.softDimming * 100).rounded()))%  |  对比度: \(Int((d.contrast * 100).rounded()))%  |  音量: \(volDesc)  |  XDR激发: \(d.xdrBoostEnabled ? String(format: "%.2fx", d.xdrBoostFactor) : "关")")
        if !d.availableInputs.isEmpty {
            let portsText = d.availableInputs.map { $0.isActive ? "[\($0.label) ✓]" : $0.label }.joined(separator: ", ")
            print("    物理接口: \(portsText)")
        }
    }
}

// MARK: - Direct Hardware Fallback (When Menu Bar App Is Not Running)

func runOfflineFallback(command: String, args: CLIArgs) -> Int32 {
    var active = [CGDirectDisplayID](repeating: 0, count: 16)
    var count: UInt32 = 0
    if CGGetActiveDisplayList(16, &active, &count) != .success || count == 0 {
        _ = CGGetOnlineDisplayList(16, &active, &count)
    }
    guard count > 0 else {
        fputs("未检测到活动或在线显示器。\n", stderr)
        return 1
    }

    let resolveOfflineDisplay = { (req: UInt32?) -> CGDirectDisplayID in
        guard let r = req, r != 0 else { return CGMainDisplayID() }
        for i in 0..<Int(count) where active[i] == r { return r }
        let idx = Int(r) - 1
        if idx >= 0 && idx < Int(count) { return active[idx] }
        return CGMainDisplayID()
    }

    let did = resolveOfflineDisplay(args.uint32("display"))

    switch command {
    case "status", "list":
        print("NovaDisplay CLI (离线硬件直连模式 — 启动 NovaDisplay.app 可解锁虚拟屏/XDR/PiP 驻留功能)")
        print(String(repeating: "─", count: 78))
        for i in 0..<Int(count) {
            let d = active[i]
            let mode = CGDisplayCopyDisplayMode(d)
            let w = mode?.width ?? CGDisplayPixelsWide(d)
            let h = mode?.height ?? CGDisplayPixelsHigh(d)
            let pw = mode?.pixelWidth ?? w
            let ph = mode?.pixelHeight ?? h
            let hz = mode?.refreshRate ?? 60.0
            var bri: Float = -1
            let hasNat = NDGetNativeBrightness(d, &bri)
            let hasDDC = NDHasDDCService(d)
            let briText = hasNat ? "\(Int((bri * 100).rounded()))%" : (hasDDC ? "DDC支持" : "N/A")
            print("[\(i + 1)] Display ID \(d)  \(CGDisplayIsBuiltin(d) != 0 ? "[内置]" : "[外接]")  \(w)×\(h) @ \(Int(hz.rounded()))Hz (\(pw)×\(ph)px)  亮度: \(briText)")
        }
        return 0

    case "set":
        if let b = args.double("brightness") {
            let norm = Float(min(max(b / 100.0, 0.0), 1.0))
            if NDSetNativeBrightness(did, norm) {
                print("已设置显示器 \(did) 原生亮度为 \(Int(b))%")
            } else if NDWriteDDC(did, NDVCPCode.brightness.rawValue, UInt16(min(max(Int(b), 0), 100))) {
                print("已通过 DDC 设置显示器 \(did) 硬件亮度为 \(Int(b))%")
            } else {
                fputs("该显示器不支持离线硬件亮度控制，请启动 NovaDisplay.app 使用软件调光。\n", stderr)
                return 1
            }
        }
        if let v = args.double("volume") {
            _ = NDWriteDDC(did, NDVCPCode.audioVolume.rawValue, UInt16(min(max(Int(v), 0), 100)))
            print("已通过 DDC 发送音量 \(Int(v))%")
        }
        if let c = args.double("contrast") {
            _ = NDWriteDDC(did, NDVCPCode.contrast.rawValue, UInt16(min(max(Int(c), 0), 100)))
            print("已通过 DDC 发送对比度 \(Int(c))%")
        }
        if let inputName = args.options["input"], let src = DisplayInputSource.from(name: inputName) {
            _ = NDWriteDDC(did, NDVCPCode.inputSource.rawValue, src.rawValue)
            print("已发送切换输入源指令：\(src.label)")
        }
        return 0

    case "colormodes":
        var curColorID: UInt32 = 0
        var curTimingID: UInt32 = 0
        let rawList = NDCopyAvailableColorModes(did, &curColorID, &curTimingID)
        print("显示器 \(did) 当前模式句柄=\(curTimingID), 激活色彩ID=\(curColorID), 共 \(rawList.count) 种可用信号编码:")
        for m in rawList {
            let enc = (m.pixelEncoding == 0) ? "RGB" : (m.pixelEncoding == 1 ? "YCbCr 4:4:4" : (m.pixelEncoding == 2 ? "YCbCr 4:2:2" : "YCbCr 4:2:0"))
            let rng = (m.dynamicRange == 1) ? "全范围" : "有限范围"
            let eotf = (m.eotf == 0) ? "SDR" : (m.eotf == 2 ? "HDR10" : (m.eotf == 3 ? "HLG" : "HDR Gamma"))
            print(String(format: "  %@ ColorID %-6u  |  %2u-bit · %-5@ · %-11@ · %@",
                         m.isCurrent ? "*" : " ",
                         m.digitalOutColorID,
                         m.depth,
                         (eotf as NSString),
                         (enc as NSString),
                         (rng as NSString)))
        }
        return 0

    case "hdr":
        let sub = args.positionals.count > 1 ? args.positionals[1].lowercased() : "toggle"
        if sub == "off" || sub == "0" || sub == "false" {
            _ = NDSetSystemHDREnabled(did, false)
            var curC: UInt32 = 0, curT: UInt32 = 0
            let list = NDCopyAvailableColorModes(did, &curC, &curT)
            if let sdr = list.first(where: { $0.eotf == 0 && $0.pixelEncoding == 0 && $0.depth >= 10 }) ?? list.first(where: { $0.eotf == 0 }) {
                _ = NDApplyDigitalOutColorMode(did, sdr.digitalOutColorID, curT, false)
            }
            print("已离线关闭显示器 \(did) 的 HDR 信号并恢复 SDR")
            return 0
        } else {
            if NDDisplaySupportsSystemHDR(did) && sub != "force" {
                let ok = NDSetSystemHDREnabled(did, true)
                print(ok ? "已开启显示器 \(did) 的系统原生 HDR" : "开启系统 HDR 失败")
                return ok ? 0 : 1
            } else {
                var curC: UInt32 = 0, curT: UInt32 = 0
                let list = NDCopyAvailableColorModes(did, &curC, &curT)
                if let hdrMode = list.first(where: { $0.eotf == 2 && $0.pixelEncoding == 0 }) ?? list.first(where: { $0.eotf >= 1 }) {
                    let ok = NDApplyDigitalOutColorMode(did, hdrMode.digitalOutColorID, curT, true)
                    print(ok ? "已离线强制开启显示器 \(did) 的硬件 HDR10 PQ 信号 (ColorID \(hdrMode.digitalOutColorID))" : "离线强制切换 HDR 失败")
                    return ok ? 0 : 1
                }
                fputs("当前刷新率下未检测到可用硬件 HDR ColorMode。\n", stderr)
                return 1
            }
        }

    case "reset":
        CGDisplayRestoreColorSyncSettings()
        print("已恢复系统默认 ColorSync 色彩曲线。")
        return 0

    default:
        fputs("提示：当前命令需要 NovaDisplay.app 后台运行中（驻留虚拟屏、XDR激发或画中画）。请先打开 NovaDisplay.app。\n", stderr)
        return 1
    }
}

// MARK: - Main CLI Dispatch

@main
struct NovaDisplayCLIMain {
    static func main() {
        let rawArgs = Array(CommandLine.arguments.dropFirst())
        let parsed = CLIArgs(rawArgs)

        if parsed.flags.contains("help") || parsed.flags.contains("h") || parsed.positionals.first == "help" {
            printUsage()
            exit(0)
        }

        let cmd = (parsed.positionals.first ?? "status").lowercased()
        let wantJSON = parsed.flags.contains("json")
        let targetDisplay = parsed.uint32("display")

        func executeIPC(_ req: IPCRequest) -> IPCResponse? {
            NDIPCClient.send(req)
        }

        func emit(_ resp: IPCResponse) -> Never {
            if wantJSON {
                let enc = JSONEncoder()
                enc.outputFormatting = [.prettyPrinted, .sortedKeys]
                if let data = try? enc.encode(resp), let s = String(data: data, encoding: .utf8) {
                    print(s)
                }
            } else {
                if cmd == "status" || cmd == "list", let st = resp.status {
                    printFormattedStatus(st)
                } else if cmd == "modes", let modes = resp.modes {
                    print(resp.message)
                    for m in modes {
                        print(String(format: "  %@ %4d×%-4d  (%4d×%-4d px)  @ %3.0fHz  %@%@",
                                     m.isCurrent ? "*" : " ",
                                     m.width, m.height,
                                     m.pixelWidth, m.pixelHeight,
                                     m.refreshRate,
                                     m.isHiDPI ? "[HiDPI]" : "[LoDPI]",
                                     m.supportsHDR ? " [HDR]" : ""))
                    }
                } else if cmd == "colormodes", let cmodes = resp.colorModes {
                    print(resp.message)
                    for cm in cmodes {
                        print(String(format: "  %@ ColorID %-6u (Elem %-3u)  |  %-32@  |  色域: %-10@  %@",
                                     cm.isCurrent ? "*" : " ",
                                     cm.digitalOutColorID,
                                     cm.colorElementID,
                                     (cm.summary as NSString),
                                     (cm.colorimetryLabel as NSString),
                                     cm.isHDR ? "[HDR信号]" : "[SDR]"))
                    }
                } else {
                    print(resp.ok ? "✓ \(resp.message)" : "✗ \(resp.message)")
                }
            }
            exit(resp.ok ? 0 : 1)
        }

        switch cmd {
        case "status", "list":
            if let resp = executeIPC(IPCRequest(action: "status")) {
                emit(resp)
            } else {
                exit(runOfflineFallback(command: cmd, args: parsed))
            }

        case "modes":
            if let resp = executeIPC(IPCRequest(action: "modes", displayID: targetDisplay)) {
                emit(resp)
            } else {
                exit(runOfflineFallback(command: cmd, args: parsed))
            }

        case "colormodes":
            if let resp = executeIPC(IPCRequest(action: "colormodes", displayID: targetDisplay)) {
                emit(resp)
            } else {
                exit(runOfflineFallback(command: cmd, args: parsed))
            }

        case "hdr":
            let sub = parsed.positionals.count > 1 ? parsed.positionals[1].lowercased() : "toggle"
            let skipConfirm = parsed.flags.contains("confirm") || parsed.flags.contains("y")
            if sub == "confirm" {
                if let resp = executeIPC(IPCRequest(action: "confirmColorMode", displayID: targetDisplay)) { emit(resp) }
            } else if sub == "revert" {
                if let resp = executeIPC(IPCRequest(action: "revertColorMode", displayID: targetDisplay)) { emit(resp) }
            } else {
                if let resp = executeIPC(IPCRequest(action: "setHDR", displayID: targetDisplay, boolValue2: skipConfirm, stringValue: sub)) {
                    emit(resp)
                }
            }
            exit(runOfflineFallback(command: "hdr", args: parsed))

        case "colormode":
            guard let cid = parsed.int("id") else {
                fputs("请使用 --id <ColorID> 指定底层色彩格式编号（可通过 novadisplay colormodes 查看）\n", stderr)
                exit(1)
            }
            let skipConfirm = parsed.flags.contains("confirm") || parsed.flags.contains("y")
            if let resp = executeIPC(IPCRequest(action: "setColorMode", displayID: targetDisplay, intValue: cid, boolValue: skipConfirm)) {
                emit(resp)
            } else {
                exit(runOfflineFallback(command: "colormode", args: parsed))
            }

        case "set":
            var lastResp: IPCResponse?
            var anyIPC = false

            if let b = parsed.double("brightness") {
                if let r = executeIPC(IPCRequest(action: "setBrightness", displayID: targetDisplay, doubleValue: b / 100.0)) {
                    lastResp = r; anyIPC = true
                }
            }
            if let d = parsed.double("dim") {
                if let r = executeIPC(IPCRequest(action: "setSoftDim", displayID: targetDisplay, doubleValue: d / 100.0)) {
                    lastResp = r; anyIPC = true
                }
            }
            if let w = parsed.double("warmth") {
                if let r = executeIPC(IPCRequest(action: "setWarmth", displayID: targetDisplay, doubleValue: w / 100.0)) {
                    lastResp = r; anyIPC = true
                }
            }
            if let c = parsed.double("contrast") {
                if let r = executeIPC(IPCRequest(action: "setContrast", displayID: targetDisplay, doubleValue: c / 100.0)) {
                    lastResp = r; anyIPC = true
                }
            }
            if let v = parsed.double("volume") {
                if let r = executeIPC(IPCRequest(action: "setVolume", displayID: targetDisplay, doubleValue: v / 100.0)) {
                    lastResp = r; anyIPC = true
                }
            }
            if parsed.flags.contains("mute") {
                if let r = executeIPC(IPCRequest(action: "toggleMute", displayID: targetDisplay)) {
                    lastResp = r; anyIPC = true
                }
            }
            if let inp = parsed.options["input"] {
                if let r = executeIPC(IPCRequest(action: "setInputSource", displayID: targetDisplay, stringValue: inp)) {
                    lastResp = r; anyIPC = true
                }
            }

            if anyIPC, let finalResp = lastResp {
                emit(finalResp)
            } else {
                exit(runOfflineFallback(command: "set", args: parsed))
            }

        case "mode":
            guard let w = parsed.int("width"), let h = parsed.int("height") else {
                fputs("请指定 --width <宽> --height <高>\n", stderr)
                exit(1)
            }
            let preferHiDPI = !parsed.flags.contains("lodpi")
            let hz = parsed.double("hz") ?? 60.0
            if let resp = executeIPC(IPCRequest(action: "setResolution", displayID: targetDisplay, doubleValue: hz, intValue: w, intValue2: h, boolValue: preferHiDPI)) {
                emit(resp)
            } else {
                exit(runOfflineFallback(command: "mode", args: parsed))
            }

        case "hidpi":
            if let resp = executeIPC(IPCRequest(action: "toggleForcedHiDPI", displayID: targetDisplay)) {
                emit(resp)
            } else {
                exit(runOfflineFallback(command: "hidpi", args: parsed))
            }

        case "xdr":
            let sub = parsed.positionals.count > 1 ? parsed.positionals[1].lowercased() : "on"
            let enable = (sub != "off" && sub != "0" && sub != "false")
            let boost = parsed.double("boost") ?? 1.6
            if let resp = executeIPC(IPCRequest(action: "setXDRBoost", displayID: targetDisplay, doubleValue: boost, boolValue: enable)) {
                emit(resp)
            } else {
                exit(runOfflineFallback(command: "xdr", args: parsed))
            }

        case "dummy", "virtual":
            let sub = parsed.positionals.count > 1 ? parsed.positionals[1].lowercased() : "create"
            if sub == "remove" || sub == "delete" {
                if let resp = executeIPC(IPCRequest(action: "removeVirtual", displayID: targetDisplay)) {
                    emit(resp)
                }
            } else {
                let name = parsed.options["name"] ?? "Nova CLI Virtual"
                let w = parsed.int("width") ?? 2560
                let h = parsed.int("height") ?? 1440
                let hz = parsed.double("hz") ?? 60.0
                let hiDPI = !parsed.flags.contains("lodpi")
                let hdr = parsed.flags.contains("hdr")
                if let resp = executeIPC(IPCRequest(action: "createVirtual", doubleValue: hz, intValue: w, intValue2: h, boolValue: hiDPI, boolValue2: hdr, stringValue: name)) {
                    emit(resp)
                }
            }
            exit(runOfflineFallback(command: "dummy", args: parsed))

        case "layout":
            let sub = parsed.positionals.count > 1 ? parsed.positionals[1].lowercased() : "lock"
            let profName = parsed.positionals.count > 2 ? parsed.positionals[2] : (parsed.options["name"] ?? "Default")
            switch sub {
            case "lock":
                if let resp = executeIPC(IPCRequest(action: "setLayoutLock", boolValue: true)) { emit(resp) }
            case "unlock":
                if let resp = executeIPC(IPCRequest(action: "setLayoutLock", boolValue: false)) { emit(resp) }
            case "save":
                if let resp = executeIPC(IPCRequest(action: "saveLayoutProfile", stringValue: profName)) { emit(resp) }
            case "apply", "restore":
                if let resp = executeIPC(IPCRequest(action: "applyLayoutProfile", stringValue: profName)) { emit(resp) }
            default:
                printUsage()
                exit(1)
            }
            exit(runOfflineFallback(command: "layout", args: parsed))

        case "pip":
            let sub = parsed.positionals.count > 1 ? parsed.positionals[1].lowercased() : "start"
            if sub == "stop" {
                if let resp = executeIPC(IPCRequest(action: "stopAllPiP")) { emit(resp) }
            } else {
                let flipH = parsed.flags.contains("flip-h") || parsed.flags.contains("fliph")
                if let resp = executeIPC(IPCRequest(action: "startDisplayPiP", displayID: targetDisplay, boolValue: flipH)) {
                    emit(resp)
                }
            }
            exit(runOfflineFallback(command: "pip", args: parsed))

        case "reset":
            if let resp = executeIPC(IPCRequest(action: "panicReset")) {
                emit(resp)
            } else {
                exit(runOfflineFallback(command: "reset", args: parsed))
            }

        case "install-audio-driver", "audiodriver":
            if let resp = executeIPC(IPCRequest(action: "installAudioDriver")) {
                emit(resp)
            } else {
                fputs("请先启动 NovaDisplay.app 再执行驱动安装。\n", stderr)
                exit(1)
            }

        case "autostart", "loginitem":
            let sub = parsed.positionals.count > 1 ? parsed.positionals[1].lowercased() : "status"
            let wantBool: Bool? = (sub == "on" || sub == "1" || sub == "true") ? true : ((sub == "off" || sub == "0" || sub == "false") ? false : nil)
            if let resp = executeIPC(IPCRequest(action: "setLaunchAtLogin", boolValue: wantBool)) {
                emit(resp)
            } else {
                fputs("请先启动 NovaDisplay.app 再设置开机自启。\n", stderr)
                exit(1)
            }

        default:
            printUsage()
            exit(1)
        }
    }
}
