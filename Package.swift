// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LongRun",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "LongRun", targets: ["LongRun"]),
        .executable(name: "LongRunHost", targets: ["LongRunHost"])
    ],
    targets: [
        .target(name: "LongRunCore"),
        .target(name: "LongRunCodex", dependencies: ["LongRunCore"]),
        .target(name: "LongRunAPI", dependencies: ["LongRunCore"]),
        .executableTarget(name: "LongRunHost", dependencies: ["LongRunCodex"]),
        .executableTarget(
            name: "LongRun",
            dependencies: ["LongRunCore", "LongRunCodex", "LongRunAPI"],
            resources: [.process("Assets")]
        ),
        .testTarget(name: "LongRunCoreTests", dependencies: ["LongRunCore"]),
        .testTarget(name: "LongRunCodexTests", dependencies: ["LongRunCodex"]),
        .testTarget(name: "LongRunAPITests", dependencies: ["LongRunAPI"])
    ]
)
