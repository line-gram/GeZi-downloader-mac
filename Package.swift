// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "GeZi",
    defaultLocalization: "zh-Hans",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "GeZiCore", targets: ["GeZiCore"]),
        .library(name: "GeZiProviders", targets: ["GeZiProviders"]),
        .library(name: "GeZiDownloadEngine", targets: ["GeZiDownloadEngine"]),
        .executable(name: "GeZiApp", targets: ["GeZiApp"])
    ],
    targets: [
        .target(
            name: "GeZiCore",
            path: "Sources/GeZiCore",
            linkerSettings: [
                .linkedFramework("Foundation"),
                .linkedFramework("CryptoKit"),
                .linkedFramework("Security"),
                .linkedFramework("Vision"),
                .linkedFramework("CoreImage"),
                .linkedFramework("IOKit")
            ]
        ),
        .target(
            name: "GeZiProviders",
            dependencies: ["GeZiCore"],
            path: "Sources/GeZiProviders",
            linkerSettings: [
                .linkedFramework("Foundation"),
                .linkedFramework("Security")
            ]
        ),
        .target(
            name: "GeZiDownloadEngine",
            dependencies: ["GeZiCore"],
            path: "Sources/GeZiDownloadEngine",
            linkerSettings: [
                .linkedFramework("Foundation"),
                .linkedFramework("CryptoKit")
            ]
        ),
        .executableTarget(
            name: "GeZiApp",
            dependencies: ["GeZiCore", "GeZiProviders", "GeZiDownloadEngine"],
            path: "Sources/GeZiApp",
            resources: [
                .process("Resources")
            ],
            linkerSettings: [
                .linkedFramework("SwiftUI"),
                .linkedFramework("AppKit"),
                .linkedFramework("WebKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("UserNotifications"),
                .linkedFramework("IOKit")
            ]
        ),
        .testTarget(
            name: "GeZiTests",
            dependencies: ["GeZiCore", "GeZiProviders", "GeZiDownloadEngine"],
            path: "Tests/GeZiTests"
        )
    ]
)
