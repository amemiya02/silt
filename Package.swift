// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Silt",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "SiltCore",
            targets: ["SiltCore"]
        ),
        .executable(
            name: "silt",
            targets: ["SiltCLI"]
        ),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
        .package(url: "https://github.com/jpsim/Yams.git", from: "6.0.0"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.5.0"),
    ],
    targets: [
        .target(
            name: "CSiltDarwin",
            path: "Sources/CSiltDarwin",
            publicHeadersPath: "include"
        ),
        .target(
            name: "SiltCore",
            dependencies: [
                "CSiltDarwin",
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "Yams", package: "Yams"),
            ],
            path: "Sources/SiltCore",
            resources: [
                .copy("BundledRules"),
            ]
        ),
        .executableTarget(
            name: "SiltCLI",
            dependencies: [
                "SiltCore",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Sources/SiltCLI"
        ),
        .testTarget(
            name: "SiltCoreTests",
            dependencies: [
                "CSiltDarwin",
                "SiltCore",
            ],
            path: "Tests/SiltCoreTests"
        ),
    ],
    swiftLanguageModes: [.v6],
    cLanguageStandard: .c11
)
