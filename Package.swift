// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "ZoomChatArchive",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "ArchiveCore", targets: ["ArchiveCore"]),
        .executable(name: "ZoomChatArchive", targets: ["ZoomChatArchive"]),
        .executable(name: "zca", targets: ["zca"]),
    ],
    targets: [
        .target(
            name: "ArchiveCore",
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .executableTarget(
            name: "ZoomChatArchive",
            dependencies: ["ArchiveCore"]
        ),
        .executableTarget(
            name: "zca",
            dependencies: ["ArchiveCore"]
        ),
        .testTarget(
            name: "ArchiveCoreTests",
            dependencies: ["ArchiveCore"]
        ),
    ]
)
