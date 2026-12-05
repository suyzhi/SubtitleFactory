// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SubtitleFactoryMac",
    platforms: [
        .macOS("26.0")
    ],
    products: [
        .executable(name: "SubtitleFactoryMac", targets: ["SubtitleFactoryMac"])
    ],
    targets: [
        .executableTarget(
            name: "SubtitleFactoryMac",
            path: "Sources/SubtitleFactoryMac",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
