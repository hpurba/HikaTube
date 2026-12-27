// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "HikaTubeCore",
    platforms: [.iOS(.v17), .macOS(.v13)],
    products: [.library(name: "HikaTubeCore", targets: ["HikaTubeCore"])],
    targets: [
        .target(name: "HikaTubeCore", path: "HikaTubeCore"),
        .testTarget(name: "HikaTubeCoreTests", dependencies: ["HikaTubeCore"])
    ]
)
