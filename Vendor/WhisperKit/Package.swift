// swift-tools-version: 5.9
// WhisperLAN: build only the WhisperKit product at the pinned upstream revision.
import PackageDescription
let package = Package(
    name: "whisperkit",
    platforms: [.iOS("18.0"), .macOS("15.0")],
    products: [.library(name: "WhisperKit", targets: ["WhisperKit"])],
    dependencies: [
        .package(url: "https://github.com/huggingface/swift-transformers.git", exact: "1.1.6"),
        .package(url: "https://github.com/huggingface/swift-jinja.git", exact: "2.1.1"),
        .package(url: "https://github.com/apple/swift-collections.git", exact: "1.3.0")
    ],
    targets: [
        .target(name: "ArgmaxCore", dependencies: [.product(name: "Hub", package: "swift-transformers")]),
        .target(name: "WhisperKit", dependencies: ["ArgmaxCore", .product(name: "Hub", package: "swift-transformers"), .product(name: "Tokenizers", package: "swift-transformers"), .product(name: "Jinja", package: "swift-jinja"), .product(name: "OrderedCollections", package: "swift-collections")]),
        .testTarget(name: "WhisperLANOfflineTests", dependencies: ["WhisperKit"])
    ], swiftLanguageVersions: [.v5]
)
