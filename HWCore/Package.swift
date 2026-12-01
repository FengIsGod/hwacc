// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "HWCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "HWCore", targets: ["HWCore"])],
    targets: [
        .target(name: "HWCore"),
        .testTarget(name: "HWCoreTests", dependencies: ["HWCore"], resources: [.copy("Fixtures")]),
    ]
)
