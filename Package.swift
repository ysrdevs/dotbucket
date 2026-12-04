// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Dotbucket",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "Dotbucket",
            path: "Sources/Dotbucket",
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
