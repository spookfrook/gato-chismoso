// swift-tools-version: 5.8

import PackageDescription

let package = Package(
    name: "GatoChismoso",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(name: "GatoChismosoCore", targets: ["GatoChismosoCore"]),
        .executable(name: "gato-chismoso", targets: ["GatoChismoso"])
    ],
    targets: [
        .target(
            name: "GatoChismosoCore",
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("Security")
            ]
        ),
        .executableTarget(
            name: "GatoChismoso",
            dependencies: ["GatoChismosoCore"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("UserNotifications")
            ]
        ),
        .testTarget(
            name: "GatoChismosoCoreTests",
            dependencies: ["GatoChismosoCore"]
        )
    ]
)
