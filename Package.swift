// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "UnlimitedSVG",
    platforms: [.macOS(.v15)],
    products: [.library(name: "UnlimitedSVGCore", targets: ["UnlimitedSVGCore"])],
    targets: [
        .target(name: "UnlimitedSVGCore", path: "UnlimitedSVG/Core"),
        .testTarget(name: "UnlimitedSVGTests", dependencies: ["UnlimitedSVGCore"], path: "UnlimitedSVGTests")
    ]
)
