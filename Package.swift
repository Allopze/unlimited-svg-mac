// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "UnlimitedSVG",
    platforms: [.macOS(.v27)],
    products: [
        .library(name: "UnlimitedSVGCore", targets: ["UnlimitedSVGCore"]),
        .executable(name: "unlimited-svg", targets: ["unlimited-svg"]),
    ],
    dependencies: [
        .package(url: "https://github.com/ml-explore/mlx-swift", exact: "0.33.0"),
        .package(url: "https://github.com/apple/swift-numerics", exact: "1.1.1"),
    ],
    targets: [
        .target(
            name: "UnlimitedSVGCore",
            dependencies: [.product(name: "MLX", package: "mlx-swift")],
            path: "UnlimitedSVG",
            exclude: ["App", "Info.plist", "Resources"]
        ),
        .executableTarget(
            name: "unlimited-svg",
            dependencies: ["UnlimitedSVGCore"],
            path: "Sources/UnlimitedSVGCLI"
        ),
        .testTarget(
            name: "UnlimitedSVGTests",
            dependencies: ["UnlimitedSVGCore", .product(name: "MLX", package: "mlx-swift")],
            path: "UnlimitedSVGTests",
            resources: [.copy("Fixtures")]
        ),
    ]
)
