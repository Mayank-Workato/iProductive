// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "PersonalCoach",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "PersonalCoachLib",
            targets: ["PersonalCoachLib"]
        ),
    ],
    targets: [
        .target(
            name: "PersonalCoachLib",
            path: "Sources/PersonalCoachLib",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("Speech"),
            ]
        ),
        .executableTarget(
            name: "PersonalCoachApp",
            dependencies: ["PersonalCoachLib"],
            path: "Sources/PersonalCoachApp"
        ),
        .executableTarget(
            name: "PersonalCoachTests",
            dependencies: ["PersonalCoachLib"],
            path: "Tests/PersonalCoachTests",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("Speech"),
            ]
        ),
    ]
)
