// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ChromeMCPAllow",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "ChromeMCPAllowCore", targets: ["ChromeMCPAllowCore"]),
        .executable(name: "ChromeMCPAllow", targets: ["ChromeMCPAllow"]),
    ],
    targets: [
        .target(
            name: "ChromeMCPAllowCore",
            path: "Sources/ChromeMCPAllowCore"
        ),
        .executableTarget(
            name: "ChromeMCPAllow",
            dependencies: ["ChromeMCPAllowCore"],
            path: "Sources/ChromeMCPAllow"
        ),
        .testTarget(
            name: "ChromeMCPAllowCoreTests",
            dependencies: ["ChromeMCPAllowCore"],
            path: "Tests/ChromeMCPAllowCoreTests"
        ),
    ]
)
