// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Nearglass",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "Nearglass", targets: ["Nearglass"]),
        .executable(name: "nearglass-bench", targets: ["nearglass-bench"]),
    ],
    targets: [
        .target(name: "Nearglass"),
        .executableTarget(name: "nearglass-bench", dependencies: ["Nearglass"]),
        .testTarget(name: "NearglassTests", dependencies: ["Nearglass"]),
    ]
)
