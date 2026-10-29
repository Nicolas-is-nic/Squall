// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Squall",
    platforms: [.macOS(.v13)],
    dependencies: [
        // vendor 进仓库的 SwiftTerm fork（设计文档第 2 章）
        .package(path: "../vendor/SwiftTerm"),
        // SQLite 存储（设计文档第 2 章：GRDB）
        .package(url: "https://github.com/groue/GRDB.swift", from: "7.0.0"),
    ],
    targets: [
        // Rust 核心静态库（scripts/build-core.sh 产出，勿手工编辑）
        .binaryTarget(name: "SquallCoreLib", path: "Libs/SquallCoreLib.xcframework"),
        .executableTarget(
            name: "Squall",
            dependencies: [
                .product(name: "SwiftTerm", package: "SwiftTerm"),
                .product(name: "GRDB", package: "GRDB.swift"),
                "SquallCoreLib",
            ],
            path: "Sources/Squall",
            resources: [
                // 字体资产（Maple Mono / IBM Plex Mono，SIL OFL）与 UI 资源
                .process("Resources")
            ]
        ),
        .testTarget(
            name: "SquallTests",
            dependencies: ["Squall"],
            path: "Tests/SquallTests"
        ),
    ]
)
