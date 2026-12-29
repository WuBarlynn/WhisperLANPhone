// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "WhisperLANCore",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [.library(name: "WhisperLANCore", targets: ["WhisperLANCore"])],
    targets: [
        .target(name: "WhisperLANCore"),
        .testTarget(name: "WhisperLANCoreTests", dependencies: ["WhisperLANCore"])
    ]
)
