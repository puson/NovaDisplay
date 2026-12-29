// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "NovaDisplay",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "NovaDisplay", targets: ["NovaDisplay"]),
        .executable(name: "novadisplay-cli", targets: ["NovaDisplayCLI"])
    ],
    targets: [
        .target(
            name: "CNovaDisplayBridge",
            path: "Sources/CNovaDisplayBridge",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags(["-fobjc-arc"])
            ],
            linkerSettings: [
                .linkedFramework("Foundation"),
                .linkedFramework("AppKit"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("IOKit"),
                .linkedFramework("ColorSync"),
                .linkedFramework("CoreAudio")
            ]
        ),
        .target(
            name: "NovaDisplayShared",
            dependencies: ["CNovaDisplayBridge"],
            path: "Sources/NovaDisplayShared"
        ),
        .executableTarget(
            name: "NovaDisplay",
            dependencies: [
                "CNovaDisplayBridge",
                "NovaDisplayShared"
            ],
            path: "Sources/NovaDisplay",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("Metal"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("IOKit"),
                .linkedFramework("ColorSync"),
                .linkedFramework("Carbon"),
                .linkedFramework("ServiceManagement")
            ]
        ),
        .executableTarget(
            name: "NovaDisplayCLI",
            dependencies: [
                "CNovaDisplayBridge",
                "NovaDisplayShared"
            ],
            path: "Sources/NovaDisplayCLI",
            linkerSettings: [
                .linkedFramework("Foundation"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("IOKit"),
                .linkedFramework("ColorSync")
            ]
        )
    ]
)
