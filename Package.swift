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
    targets: [
        .executableTarget(
            name: "Kronos",
            path: "Sources/Kronos"
        )
    ]
)
