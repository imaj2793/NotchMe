// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "NotchMe",
    platforms: [.macOS(.v13)],
    products: [.executable(name: "NotchMe", targets: ["NotchMe"])],
    targets: [
        .executableTarget(name: "NotchMe")
    ]
)
