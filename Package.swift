// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "roost",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "Roost", targets: ["Roost"]),
        .executable(name: "roost", targets: ["RoostCLI"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-system", from: "1.9.0"),
        .package(url: "https://github.com/swiftlang/swift-subprocess", from: "1.0.0", traits: []),
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.7.0"),
    ],
    targets: [
        .target(
            name: "SlotJSON",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "SlotCore",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "SlotIO",
            dependencies: [
                "SlotCore",
                "SlotJSON",
                .product(name: "SystemPackage", package: "swift-system"),
                .product(name: "Subprocess", package: "swift-subprocess"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "SlotHook",
            dependencies: [
                "SlotCore",
                "SlotJSON",
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "Roost",
            dependencies: [
                "SlotCore",
                "SlotIO",
                "SlotHook",
                "SlotJSON",
                .product(name: "SystemPackage", package: "swift-system"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .executableTarget(
            name: "RoostCLI",
            dependencies: [
                "Roost",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "SlotJSONTests",
            dependencies: ["SlotJSON"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "SlotCoreTests",
            dependencies: ["SlotCore"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "SlotIOTests",
            dependencies: [
                "SlotIO",
                .product(name: "Subprocess", package: "swift-subprocess"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "SlotHookTests",
            dependencies: ["SlotHook", "SlotCore", "SlotJSON"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "RoostCLITests",
            dependencies: [
                "RoostCLI",
                "SlotIO",
                "SlotJSON",
                .product(name: "Subprocess", package: "swift-subprocess"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
