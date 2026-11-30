// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "LlamaCpp",
    platforms: [.iOS(.v17)],
    products: [.library(name: "LlamaFramework", targets: ["LlamaFramework"])],
    targets: [
        .binaryTarget(
            name: "LlamaFramework",
            url: "https://github.com/ggml-org/llama.cpp/releases/download/b12864/llama-b12864-xcframework.zip",
            checksum: "f2bcb264a1d2996197a84468d128f43a864973f00429f75d21978eeca11f69e9"
        )
    ]
)
