// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "TokPulse",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "TokPulse", targets: ["TokPulse"]),
        .executable(name: "tokpulse-statusline", targets: ["tokpulse-statusline"]),
        .executable(name: "tokpulse-cli", targets: ["tokpulse-cli"]),
        .library(name: "TokPulseCore", targets: ["TokPulseCore"]),
    ],
    targets: [
        // Pure logic: auth detection, quota sources, usage parsing, pricing, storage.
        // No AppKit/SwiftUI so it can be unit-tested headless.
        .target(
            name: "TokPulseCore",
            resources: [.copy("Resources/pricing.json"), .copy("Resources/dsh-history.mjs"), .copy("Resources/client-quota.mjs")],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        // Menu bar app (AppKit + SwiftUI).
        .executableTarget(
            name: "TokPulse",
            dependencies: ["TokPulseCore"],
            resources: [.copy("Resources/logo-mark.png"), .copy("Resources/ProviderIcons")]
        ),
        // Tiny Claude Code status line helper. Foundation only, no Core dependency,
        // so it starts in a few milliseconds every time Claude Code refreshes its status line.
        .executableTarget(name: "tokpulse-statusline"),
        // Diagnostics CLI: prints the same snapshot the panel shows (used for verification).
        .executableTarget(
            name: "tokpulse-cli",
            dependencies: ["TokPulseCore"]
        ),
        .testTarget(
            name: "TokPulseCoreTests",
            dependencies: ["TokPulseCore"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
