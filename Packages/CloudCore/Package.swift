// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CloudCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "CloudCore", targets: ["CloudCore"]),
        // Отдельно, чтобы расширения приложения не тянули за собой архиватор.
        .library(name: "CloudArchive", targets: ["CloudArchive"]),
    ],
    targets: [
        .target(name: "CloudCore"),
        // Сама библиотека libarchive есть в iOS и в Linux, здесь только описание её функций.
        .target(name: "CArchive", linkerSettings: [.linkedLibrary("archive")]),
        .target(name: "CloudArchive", dependencies: ["CArchive", "CloudCore"]),
        .testTarget(name: "CloudArchiveTests", dependencies: ["CloudArchive"], resources: [.copy("Samples")]),
        .testTarget(name: "CloudCoreTests", dependencies: ["CloudCore"]),
    ]
)
