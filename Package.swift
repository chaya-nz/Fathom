// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Fathom",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Fathom", targets: ["Fathom"]),
        .executable(name: "fathom-bench", targets: ["fathom-bench"]),
        .library(name: "FathomCore", targets: ["FathomCore"]),
    ],
    targets: [
        .target(name: "FathomCore"),
        .executableTarget(name: "Fathom", dependencies: ["FathomCore"]),
        .executableTarget(name: "fathom-bench", dependencies: ["FathomCore"]),
        .testTarget(name: "FathomCoreTests", dependencies: ["FathomCore"]),
    ]
)
