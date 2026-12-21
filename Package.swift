// swift-tools-version: 5.7

import PackageDescription

let package = Package(
    name: "ChatGPTProxy",
    platforms: [
        .macOS(.v12)
    ],
    products: [
        .executable(name: "ChatGPTProxy", targets: ["ChatGPTProxy"])
    ],
    targets: [
        .executableTarget(
            name: "ChatGPTProxy",
            path: "Sources/ChatGPTProxy"
        )
    ]
)
