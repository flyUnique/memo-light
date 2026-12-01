// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MemolightBackup",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "BackupCore", targets: ["BackupCore"]),
        .library(name: "BackupSources", targets: ["BackupSources"]),
        .library(name: "BackupStorage", targets: ["BackupStorage"]),
        .library(name: "BackupLAN", targets: ["BackupLAN"])
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-certificates.git", from: "1.13.0")
    ],
    targets: [
        .target(name: "BackupCore"),
        .target(name: "BackupSources", dependencies: ["BackupCore"]),
        .target(name: "BackupStorage", dependencies: ["BackupCore"]),
        .target(name: "BackupLAN", dependencies: [
            "BackupCore",
            .product(name: "X509", package: "swift-certificates", condition: .when(platforms: [.macOS]))
        ]),
        .target(
            name: "BackupAppModel", dependencies: ["BackupCore", "BackupLAN", "BackupStorage"], path: "Apps/Backup"
        ),
        .testTarget(name: "BackupAppModelTests", dependencies: ["BackupAppModel", "BackupCore", "BackupLAN", "BackupSources", "BackupStorage"]),
        .testTarget(name: "BackupCoreTests", dependencies: ["BackupCore"]),
        .testTarget(name: "BackupSourcesTests", dependencies: ["BackupCore", "BackupSources"]),
        .testTarget(name: "BackupStorageTests", dependencies: ["BackupCore", "BackupSources", "BackupStorage"]),
        .testTarget(name: "BackupLANTests", dependencies: ["BackupCore", "BackupLAN"]),
        .testTarget(
            name: "BackupIntegrationTests",
            dependencies: ["BackupCore", "BackupSources", "BackupStorage", "BackupLAN"]
        )
    ]
)
