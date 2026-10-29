// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Squall",
    platforms: [.macOS(.v13)],
    dependencies: [
        // vendor 进仓库的 SwiftTerm fork（设计文档第 2 章）
        .package(path: "../vendor/SwiftTerm"),
    ],
    targets: [
        // Rust 核心静态库（scripts/build-core.sh 产出，勿手工编辑）
        .binaryTarget(name: "SquallCoreLib", path: "Libs/SquallCoreLib.xcframework"),
        .executableTarget(
            name: "Squall",
            dependencies: [
                .product(name: "SwiftTerm", package: "SwiftTerm"),
                "SquallCoreLib",
            ],
            path: "Sources/Squall"
        ),
        .testTarget(
            name: "SquallTests",
            dependencies: ["Squall"],
            path: "Tests/SquallTests"
        ),
    ]
)
