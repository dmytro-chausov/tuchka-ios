// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CloudCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "CloudCore", targets: ["CloudCore"])],
    targets: [
        .target(name: "CloudCore"),
        .testTarget(name: "CloudCoreTests", dependencies: ["CloudCore"]),
    ]
)
