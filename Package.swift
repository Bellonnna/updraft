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
        .target(name: "Overlay", dependencies: ["UpdraftCore", "Geometry"]),
        // Upper modules (Claude)
        .target(name: "Realtime", dependencies: ["UpdraftCore", "Executors"]),
        .target(name: "Executors", dependencies: ["UpdraftCore"]),
        .target(name: "Interaction", dependencies: ["UpdraftCore"]),
        // Executables
        .executableTarget(name: "UpdraftApp",
                          dependencies: ["UpdraftCore", "Capture", "CUA", "Overlay", "Realtime", "Executors", "Interaction"]),
        .executableTarget(name: "UpdraftCUAMCP", dependencies: ["CUA", "UpdraftCore"]),
        .executableTarget(name: "UpdraftDemo",
                          dependencies: ["UpdraftCore", "RingBuffer", "Capture", "CUA", "Overlay", "Executors"]),
        // Tests
        .testTarget(name: "UpdraftCoreTests", dependencies: ["UpdraftCore"]),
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
