// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "IrodoriSpeechCpp",
    platforms: [.iOS(.v17)],
    products: [.library(name: "IrodoriSpeechCpp", targets: ["IrodoriSpeechCpp"])],
    targets: [
        .binaryTarget(
            name: "IrodoriSpeechCpp",
            path: "IrodoriSpeechCpp.xcframework"
        )
    ]
)
