// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MinimalDisplay",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "MinimalDisplay", targets: ["MinimalDisplay"]),
        .executable(name: "minimal-display", targets: ["MinimalDisplayCLIExecutable"]),
        .executable(name: "minimal-display-mcp", targets: ["MinimalDisplayMCPExecutable"]),
    ],
    targets: [
        .target(name: "DisplayBridge", cSettings: [.unsafeFlags(["-fobjc-arc"])],
                linkerSettings: [.linkedFramework("CoreGraphics")]),
        .target(name: "DisplayCore", dependencies: ["DisplayBridge"],
                linkerSettings: [.linkedFramework("Carbon")]),
        .target(name: "DisplayCLI", dependencies: ["DisplayCore"]),
        .executableTarget(name: "MinimalDisplay", dependencies: ["DisplayCore", "DisplayCLI"],
                          linkerSettings: [.linkedFramework("AppKit"), .linkedFramework("Carbon")]),
        .executableTarget(name: "MinimalDisplayCLIExecutable", dependencies: ["DisplayCore", "DisplayCLI"]),
        .executableTarget(name: "MinimalDisplayMCPExecutable", dependencies: ["DisplayCore", "DisplayCLI"]),
        .testTarget(name: "DisplayCoreTests", dependencies: ["DisplayCore", "DisplayCLI"]),
    ]
)
