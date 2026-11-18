// swift-tools-version: 5.9
// Phase 1 spike: benchmark streaming transcription backends. Throwaway code, kept for the record.
import PackageDescription

let package = Package(
    name: "Phase1Spike",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "spike",
            path: "Sources/spike",
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("Speech"),
            ]
        ),
    ]
)
