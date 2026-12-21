// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "HongguoManjuMac",
    defaultLocalization: "zh-Hans",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "HongguoManjuMac", targets: ["HongguoManjuMac"])
    ],
    targets: [
        .executableTarget(
            name: "HongguoManjuMac",
            path: "Sources/HongguoManjuMac",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
