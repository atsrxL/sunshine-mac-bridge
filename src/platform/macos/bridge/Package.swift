// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "SunshineBridge",
    platforms: [.macOS("15.0")],
    products: [.library(name: "SunshineBridge", type: .static, targets: ["SunshineBridge"])],
    targets: [
        .target(name: "DisplayNative", linkerSettings: [
            .linkedFramework("CoreGraphics"), .linkedFramework("ColorSync")
        ]),
        .target(name: "BridgeCore", dependencies: ["DisplayNative"]),
        .target(name: "SunshineBridge", dependencies: ["BridgeCore"]),
        .testTarget(name: "BridgeCoreTests", dependencies: ["BridgeCore"])
    ]
)
