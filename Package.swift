// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Kronos",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "Kronos", targets: ["Kronos"])
    ],
    dependencies: [
        .package(url: "https://github.com/gonzalezreal/swift-markdown-ui", from: "2.4.1")
    ],
    targets: [
        .executableTarget(
            name: "Kronos",
            dependencies: [
                .product(name: "MarkdownUI", package: "swift-markdown-ui")
            ],
            path: "Sources/Kronos"
        )
    ]
)
