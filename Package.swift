// swift-tools-version: 6.2
import PackageDescription

let warnings: [SwiftSetting] = [.treatAllWarnings(as: .error)]

let package = Package(
    name: "Skynoob",
    platforms: [.macOS("26.0")],
    dependencies: [
        // Google's libwebp, unchanged, with a package file around it. macOS cannot write WebP itself.
        .package(url: "https://github.com/SDWebImage/libwebp-Xcode.git", exact: "1.6.0")
    ],
    targets: [
        .target(name: "Agent", dependencies: [.product(name: "libwebp", package: "libwebp-Xcode")], swiftSettings: warnings),
        .executableTarget(name: "Skynoob", dependencies: ["Agent"], swiftSettings: warnings),
        .testTarget(name: "AgentTests", dependencies: ["Agent"], swiftSettings: warnings)
    ]
)
