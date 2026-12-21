// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Updraft",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "Updraft", targets: ["UpdraftApp"]),
        .executable(name: "updraft-cua-mcp", targets: ["UpdraftCUAMCP"]),
        .executable(name: "updraft-demo", targets: ["UpdraftDemo"]),
    ],
    targets: [
        // Shared types, protocols, TaskHub (Claude)
        .target(name: "UpdraftCore"),
        // Low-level modules (Codex)
        .target(name: "RingBuffer"),
        .target(name: "Geometry"),
        .target(name: "Capture", dependencies: ["RingBuffer", "UpdraftCore", "Geometry"]),
        .target(name: "CUA", dependencies: ["UpdraftCore", "Geometry"]),
        .target(name: "Overlay", dependencies: ["UpdraftCore", "Geometry", "DesignSystem"]),
        // Design tokens shared by Overlay and app windows (docs/DESIGN-SYSTEM.md)
        .target(name: "DesignSystem"),
        // Upper modules (Claude)
        .target(name: "Realtime", dependencies: ["UpdraftCore", "Executors"]),
        .target(name: "Executors", dependencies: ["UpdraftCore"]),
        .target(name: "Interaction", dependencies: ["UpdraftCore"]),
        .target(name: "Triggers", dependencies: ["UpdraftCore"]),
        // Executables
        .executableTarget(name: "UpdraftApp",
                          dependencies: ["UpdraftCore", "Capture", "CUA", "Overlay", "Realtime", "Executors", "Interaction", "Triggers", "DesignSystem"],
                          exclude: ["Info.plist"],
                          // Embed usage descriptions so TCC (mic, speech) works for a bare SwiftPM binary.
                          linkerSettings: [.unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT",
                                                         "-Xlinker", "__info_plist", "-Xlinker", "Sources/UpdraftApp/Info.plist"])]),
        .executableTarget(name: "UpdraftCUAMCP", dependencies: ["CUA", "UpdraftCore", "Triggers"]),
        .executableTarget(name: "UpdraftDemo",
                          dependencies: ["UpdraftCore", "RingBuffer", "Capture", "CUA", "Overlay", "Executors", "Realtime", "Triggers"]),
        // Tests
        .testTarget(name: "UpdraftCoreTests", dependencies: ["UpdraftCore"]),
        .testTarget(name: "TriggersTests", dependencies: ["Triggers", "UpdraftCore"]),
        .testTarget(name: "RingBufferTests", dependencies: ["RingBuffer"]),
        .testTarget(name: "CaptureTests", dependencies: ["Capture", "RingBuffer", "UpdraftCore", "Geometry"]),
        .testTarget(name: "ExecutorsTests", dependencies: ["Executors", "UpdraftCore"]),
        .testTarget(name: "CUATests", dependencies: ["CUA", "UpdraftCore", "Geometry"]),
        .testTarget(name: "GeometryTests", dependencies: ["Geometry"]),
        .testTarget(name: "OverlayTests", dependencies: ["Overlay"]),
        .testTarget(name: "InteractionTests", dependencies: ["Interaction", "UpdraftCore"]),
        .testTarget(name: "RealtimeTests", dependencies: ["Realtime", "UpdraftCore"]),
    ]
)
