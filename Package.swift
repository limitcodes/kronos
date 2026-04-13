// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CounterGlassApp",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "CounterGlassApp", targets: ["CounterGlassApp"])
    ],
    targets: [
        .executableTarget(
            name: "CounterGlassApp",
            path: "Sources/CounterGlassApp"
        )
    ]
)
