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
        .library(name: "PCChannel", targets: ["PCChannel"]),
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
        .target(
            name: "PCChannel",
            path: "Sources/PCChannel"
        ),
        .executableTarget(
            name: "iOSService",
            dependencies: ["PCChannel", "PersonalCoachLib"],
            path: "Sources/iOSService",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("Speech"),
                .linkedFramework("EventKit"),
                .linkedFramework("UserNotifications"),
                .linkedFramework("ApplicationServices"),
            ]
        ),
        .executableTarget(
            name: "iShow",
            dependencies: ["PCChannel"],
            path: "Sources/iShow",
            linkerSettings: [.linkedFramework("ServiceManagement")]
        ),
        .executableTarget(
            name: "PersonalCoachApp",
            dependencies: ["PersonalCoachLib"],
            path: "Sources/PersonalCoachApp"
        ),
        .executableTarget(
            name: "PersonalCoachTests",
            dependencies: ["PersonalCoachLib", "PCChannel"],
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
