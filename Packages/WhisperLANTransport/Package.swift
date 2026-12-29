// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "WhisperLANTransport",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [.library(name: "WhisperLANTransport", targets: ["WhisperLANTransport"])],
    dependencies: [
        .package(path: "../WhisperLANCore"),
        .package(url: "https://github.com/apple/swift-certificates.git", exact: "1.18.0"),
        .package(url: "https://github.com/apple/swift-asn1.git", exact: "1.7.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "4.5.0")
    ],
    targets: [
        .target(name: "WhisperLANTransport", dependencies: ["WhisperLANCore", .product(name: "X509", package: "swift-certificates"),
            .product(name: "SwiftASN1", package: "swift-asn1"), .product(name: "Crypto", package: "swift-crypto")]),
        .testTarget(name: "WhisperLANTransportTests", dependencies: ["WhisperLANTransport"])
    ]
)
