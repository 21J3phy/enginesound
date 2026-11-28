// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "EngineSound",
    platforms: [.macOS(.v14)],
    targets: [
        // The simulation core: plain C, no allocation or locks while rendering.
        .target(name: "EngineCore", path: "Sources/EngineCore",
                cSettings: [.unsafeFlags(["-O3", "-ffast-math", "-fno-finite-math-only"])]),
        // Engine definitions (JSON) and a thin Swift wrapper around the core.
        .target(name: "EngineKit", dependencies: ["EngineCore"], path: "Sources/EngineKit"),
        // The app.
        .executableTarget(name: "EngineSound", dependencies: ["EngineKit"], path: "Sources/EngineSound"),
        // Offline renderer: engine definition in, WAV file out. Used to measure and to test.
        .executableTarget(name: "esrender", dependencies: ["EngineKit"], path: "Sources/esrender"),
    ]
)
