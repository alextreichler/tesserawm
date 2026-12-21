// swift-tools-version: 6.0
import PackageDescription

let v5: [SwiftSetting] = [.swiftLanguageMode(.v5)]

let package = Package(
    name: "Tessera",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "TesseraCore", targets: ["TesseraCore"]),
        .library(name: "Tessera", targets: ["Tessera"]),
        .executable(name: "tessera", targets: ["TesseraApp"]),
        .executable(name: "tessera-bench", targets: ["TesseraBench"]),
    ],
    targets: [
        // Pure, platform-free model: stacks, workspaces, layouts. Fully unit tested.
        .target(name: "TesseraCore", swiftSettings: v5),
        // macOS backend: Accessibility, hotkeys, event loop.
        .target(
            name: "Tessera",
            dependencies: ["TesseraCore"],
            swiftSettings: v5,
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
            ]
        ),
        // Your window manager: config lives in code, penrose-style.
        .executableTarget(name: "TesseraApp", dependencies: ["Tessera"], swiftSettings: v5),
        .executableTarget(name: "TesseraBench", dependencies: ["TesseraCore"], swiftSettings: v5),
        .testTarget(name: "TesseraCoreTests", dependencies: ["TesseraCore"], swiftSettings: v5),
        .testTarget(name: "TesseraTests", dependencies: ["Tessera"], swiftSettings: v5),
    ]
)
