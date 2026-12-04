// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Dots3",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "Dots3",
            path: "Sources/Dots3",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Quartz"),
                .linkedFramework("Security"),
                .linkedFramework("CryptoKit"),
                .linkedFramework("UniformTypeIdentifiers"),
            ]
        ),
    ]
)
