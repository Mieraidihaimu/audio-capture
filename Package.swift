// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "AudioCapture",
    platforms: [.macOS(.v26)],
    dependencies: [
        .package(url: "https://github.com/cayde-6/TinyASRSwift.git", exact: "0.3.0"),
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.7.0")
    ],
    targets: [
        .executableTarget(
            name: "AudioCapture",
            dependencies: [
                .product(name: "TinyASR", package: "TinyASRSwift"),
                .product(name: "Sparkle", package: "Sparkle")
            ],
            path: "Sources",
            resources: [
                .process("PrivacyInfo.xcprivacy"),
                .process("Assets.xcassets"),
                .process("AppIcon.icns")
            ]
        ),
        .testTarget(
            name: "AudioCaptureTests",
            dependencies: [
                "AudioCapture",
                .product(name: "TinyASR", package: "TinyASRSwift")
            ],
            path: "Tests"
        )
    ]
)
