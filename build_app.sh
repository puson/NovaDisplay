#!/usr/bin/env zsh
set -euo pipefail

SCRIPT_DIR="${0:A:h}"
cd "$SCRIPT_DIR"

echo "==> [1/4] Building Release binaries (NovaDisplay + novadisplay CLI)..."
swift build -c release

BIN_DIR="$(swift build -c release --show-bin-path)"
DIST_DIR="$SCRIPT_DIR/dist"
APP_BUNDLE="$DIST_DIR/NovaDisplay.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

echo "==> [2/5] Building NovaDisplayAudio.driver CoreAudio HAL Plug-In..."
DRIVER_BUNDLE="$DIST_DIR/NovaDisplayAudio.driver"
rm -rf "$DRIVER_BUNDLE"
mkdir -p "$DRIVER_BUNDLE/Contents/MacOS"
cp "$SCRIPT_DIR/Driver/Info.plist" "$DRIVER_BUNDLE/Contents/Info.plist"
clang -bundle -O2 -Wall -Wextra -arch arm64 -arch x86_64 \
    -mmacosx-version-min=14.0 \
    -framework CoreAudio -framework CoreFoundation \
    "$SCRIPT_DIR/Driver/NovaDisplayAudio.c" \
    -o "$DRIVER_BUNDLE/Contents/MacOS/NovaDisplayAudio"

echo "==> [3/5] Assembling NovaDisplay.app bundle & Info.plist..."
cp "$BIN_DIR/NovaDisplay" "$MACOS_DIR/NovaDisplay"
cp "$BIN_DIR/novadisplay-cli" "$MACOS_DIR/novadisplay-cli"
cp "$BIN_DIR/novadisplay-cli" "$DIST_DIR/novadisplay"
chmod +x "$MACOS_DIR/NovaDisplay" "$MACOS_DIR/novadisplay-cli" "$DIST_DIR/novadisplay"

cat > "$CONTENTS_DIR/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>NovaDisplay</string>
    <key>CFBundleExecutable</key>
    <string>NovaDisplay</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.puson.novadisplay</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>NovaDisplay</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.1.0</string>
    <key>CFBundleVersion</key>
    <string>110</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSScreenCaptureUsageDescription</key>
    <string>NovaDisplay 需要录屏权限以开启显示器或应用窗口的实时悬浮画中画（PiP）功能。</string>
    <key>NSAudioCaptureUsageDescription</key>
    <string>NovaDisplay 需要系统音频捕获权限，以便为不支持 DDC 硬件调音的 DP/HDMI 显示器（如 32X3A）提供免驱动软件数字音量与静音控制。</string>
</dict>
</plist>
EOF

echo "==> [4/5] Generating AppIcon.icns..."
ICONSET_DIR="$DIST_DIR/AppIcon.iconset"
rm -rf "$ICONSET_DIR"
mkdir -p "$ICONSET_DIR"

swift - "$ICONSET_DIR" <<'SWIFT_ICON'
import AppKit
import SwiftUI

struct CurvedNovaStar: Shape {
    let waist: CGFloat
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let cx = rect.midX
        let cy = rect.midY
        let r = min(rect.width, rect.height) * 0.5
        let c = r * waist
        p.move(to: CGPoint(x: cx, y: cy - r))
        p.addQuadCurve(to: CGPoint(x: cx + r, y: cy), control: CGPoint(x: cx + c, y: cy - c))
        p.addQuadCurve(to: CGPoint(x: cx, y: cy + r), control: CGPoint(x: cx + c, y: cy + c))
        p.addQuadCurve(to: CGPoint(x: cx - r, y: cy), control: CGPoint(x: cx - c, y: cy + c))
        p.addQuadCurve(to: CGPoint(x: cx, y: cy - r), control: CGPoint(x: cx - c, y: cy - c))
        p.closeSubpath()
        return p
    }
}

struct TrapezoidNeck: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let topInset = rect.width * 0.17
        p.move(to: CGPoint(x: topInset, y: 0))
        p.addLine(to: CGPoint(x: rect.width - topInset, y: 0))
        p.addLine(to: CGPoint(x: rect.width, y: rect.height))
        p.addLine(to: CGPoint(x: 0, y: rect.height))
        p.closeSubpath()
        return p
    }
}

struct NovaAppIconView: View {
    let size: CGFloat

    var body: some View {
        let s = size
        let pad = s * (100.0 / 1024.0)
        let bodySize = s - pad * 2.0
        let cornerR = bodySize * 0.225
        let squircle = RoundedRectangle(cornerRadius: cornerR, style: .continuous)

        ZStack {
            ZStack {
                squircle
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.04, green: 0.06, blue: 0.16),
                                Color(red: 0.07, green: 0.16, blue: 0.42),
                                Color(red: 0.12, green: 0.34, blue: 0.78)
                            ],
                            startPoint: .bottomLeading,
                            endPoint: .topTrailing
                        )
                    )

                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                Color(red: 0.20, green: 0.82, blue: 1.0).opacity(0.46),
                                Color.clear
                            ],
                            center: .center,
                            startRadius: 0,
                            endRadius: bodySize * 0.52
                        )
                    )
                    .frame(width: bodySize * 1.05, height: bodySize * 1.05)
                    .offset(x: bodySize * 0.25, y: -bodySize * 0.26)

                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                Color(red: 0.68, green: 0.20, blue: 0.92).opacity(0.38),
                                Color.clear
                            ],
                            center: .center,
                            startRadius: 0,
                            endRadius: bodySize * 0.48
                        )
                    )
                    .frame(width: bodySize, height: bodySize)
                    .offset(x: -bodySize * 0.25, y: bodySize * 0.22)

                VStack(spacing: 0) {
                    let dispW = bodySize * 0.74
                    let dispH = bodySize * 0.50
                    let outerR = bodySize * 0.060
                    let bezelT = max(1.0, bodySize * 0.016)
                    let screenW = dispW - bezelT * 2
                    let screenH = dispH - bezelT * 2
                    let screenR = max(1.5, outerR - bezelT * 0.75)

                    ZStack {
                        RoundedRectangle(cornerRadius: outerR, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [
                                        Color(white: 0.97),
                                        Color(white: 0.75),
                                        Color(white: 0.88)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: dispW, height: dispH)
                            .shadow(color: Color.black.opacity(0.45), radius: bodySize * 0.038, x: 0, y: bodySize * 0.024)

                        ZStack {
                            LinearGradient(
                                colors: [
                                    Color(red: 0.04, green: 0.09, blue: 0.26),
                                    Color(red: 0.11, green: 0.27, blue: 0.68),
                                    Color(red: 0.44, green: 0.20, blue: 0.78),
                                    Color(red: 0.94, green: 0.38, blue: 0.58)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )

                            Circle()
                                .fill(
                                    RadialGradient(
                                        colors: [
                                            Color(red: 1.0, green: 0.84, blue: 0.44).opacity(0.62),
                                            Color(red: 0.98, green: 0.42, blue: 0.64).opacity(0.24),
                                            Color.clear
                                        ],
                                        center: .center,
                                        startRadius: 0,
                                        endRadius: screenH * 0.48
                                    )
                                )
                                .frame(width: screenH * 0.96, height: screenH * 0.96)
                                .offset(y: -screenH * 0.04)

                            GeometryReader { g in
                                Path { p in
                                    p.move(to: CGPoint(x: 0, y: 0))
                                    p.addLine(to: CGPoint(x: g.size.width * 0.50, y: 0))
                                    p.addLine(to: CGPoint(x: g.size.width * 0.22, y: g.size.height))
                                    p.addLine(to: CGPoint(x: 0, y: g.size.height))
                                    p.closeSubpath()
                                }
                                .fill(
                                    LinearGradient(
                                        colors: [
                                            Color.white.opacity(0.20),
                                            Color.white.opacity(0.02)
                                        ],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    )
                                )
                            }

                            VStack(spacing: bodySize * 0.036) {
                                ZStack {
                                    CurvedNovaStar(waist: 0.14)
                                        .fill(Color.white)
                                        .frame(
                                            width: bodySize * (s >= 48 ? 0.205 : 0.26),
                                            height: bodySize * (s >= 48 ? 0.205 : 0.26)
                                        )
                                        .shadow(color: Color(red: 1.0, green: 0.88, blue: 0.52).opacity(0.85), radius: bodySize * 0.028, x: 0, y: 0)

                                    if s >= 64 {
                                        CurvedNovaStar(waist: 0.18)
                                            .fill(Color.white.opacity(0.92))
                                            .frame(width: bodySize * 0.056, height: bodySize * 0.056)
                                            .offset(x: bodySize * 0.115, y: -bodySize * 0.075)
                                    }
                                }

                                if s >= 48 {
                                    let barW = screenW * 0.54
                                    let barH = bodySize * 0.048
                                    ZStack(alignment: .leading) {
                                        Capsule()
                                            .fill(Color.black.opacity(0.34))
                                            .frame(width: barW, height: barH)
                                            .overlay(
                                                Capsule().strokeBorder(Color.white.opacity(0.28), lineWidth: max(0.5, bodySize * 0.003))
                                            )

                                        Capsule()
                                            .fill(Color.white)
                                            .frame(width: barW * 0.72, height: barH)
                                            .shadow(color: Color.black.opacity(0.22), radius: bodySize * 0.006, x: 0, y: bodySize * 0.002)
                                    }
                                }
                            }
                            .offset(y: s >= 48 ? bodySize * 0.008 : 0)
                        }
                        .frame(width: screenW, height: screenH)
                        .clipShape(RoundedRectangle(cornerRadius: screenR, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: screenR, style: .continuous)
                                .strokeBorder(Color.black.opacity(0.60), lineWidth: max(0.5, bodySize * 0.006))
                        )
                    }

                    ZStack(alignment: .bottom) {
                        TrapezoidNeck()
                            .fill(
                                LinearGradient(
                                    colors: [
                                        Color(white: 0.58),
                                        Color(white: 0.92),
                                        Color(white: 0.78)
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            .frame(width: bodySize * 0.155, height: bodySize * 0.105)

                        Capsule()
                            .fill(
                                LinearGradient(
                                    colors: [
                                        Color(white: 0.98),
                                        Color(white: 0.74)
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            .frame(width: bodySize * 0.29, height: bodySize * 0.025)
                            .shadow(color: Color.black.opacity(0.40), radius: bodySize * 0.012, x: 0, y: bodySize * 0.008)
                    }
                    .offset(y: -bodySize * 0.003)
                }
                .offset(y: bodySize * 0.012)
            }
            .frame(width: bodySize, height: bodySize)
            .clipShape(squircle)
            .overlay(
                squircle
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(0.45),
                                Color.white.opacity(0.10)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: max(0.6, s * 0.006)
                    )
            )
            .shadow(color: Color.black.opacity(0.32), radius: s * 0.026, x: 0, y: s * 0.012)
        }
        .frame(width: s, height: s)
    }
}

let outDir = CommandLine.arguments[1]
let sizes: [(Int, String)] = [
    (16, "icon_16x16.png"),
    (32, "icon_16x16@2x.png"),
    (32, "icon_32x32.png"),
    (64, "icon_32x32@2x.png"),
    (128, "icon_128x128.png"),
    (256, "icon_128x128@2x.png"),
    (256, "icon_256x256.png"),
    (512, "icon_256x256@2x.png"),
    (512, "icon_512x512.png"),
    (1024, "icon_512x512@2x.png")
]

@MainActor func generateAll() {
    for (px, filename) in sizes {
        let renderer = ImageRenderer(content: NovaAppIconView(size: CGFloat(px)))
        renderer.scale = 1.0
        if let cg = renderer.cgImage {
            let rep = NSBitmapImageRep(cgImage: cg)
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: "\(outDir)/\(filename)"))
            }
        }
    }
}

MainActor.assumeIsolated { generateAll() }
SWIFT_ICON

iconutil -c icns "$ICONSET_DIR" -o "$RESOURCES_DIR/AppIcon.icns"
rm -rf "$ICONSET_DIR"

echo "==> [5/5] Code-signing NovaDisplayAudio.driver, NovaDisplay.app & novadisplay CLI..."
if [[ -n "${NOVADISPLAY_SIGN_ID:-}" ]]; then
    SIGN_ID="$NOVADISPLAY_SIGN_ID"
    echo "   Using configured signing identity: $SIGN_ID"
else
    SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | awk '/"Apple Development:/ {print $2; exit}')"
    if [[ -z "$SIGN_ID" ]]; then
        SIGN_ID="-"
        echo "   Using ad-hoc signature (-)"
    else
        echo "   Using Apple Development identity: $SIGN_ID"
    fi
fi
codesign --force --deep --sign "$SIGN_ID" "$DRIVER_BUNDLE"
cp -R "$DRIVER_BUNDLE" "$RESOURCES_DIR/NovaDisplayAudio.driver"
codesign --force --deep --sign "$SIGN_ID" "$APP_BUNDLE"
codesign --force --sign "$SIGN_ID" "$DIST_DIR/novadisplay"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP_BUNDLE" 2>/dev/null || true

echo ""
echo "✅ Build Complete!"
echo "   App Bundle : $APP_BUNDLE"
echo "   HAL Driver : $DRIVER_BUNDLE"
echo "   CLI Binary : $DIST_DIR/novadisplay"
