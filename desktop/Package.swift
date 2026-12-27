// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "AetherFlashApp",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "AetherFlashApp", targets: ["AetherFlashApp"]),
    ],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0"),
    ],
    targets: [
        .target(
            name: "CTermPTY",
            path: "Sources/CTermPTY",
            publicHeadersPath: "include"
        ),
        .executableTarget(
            name: "AetherFlashApp",
            dependencies: [
                "CTermPTY",
                .product(name: "Sparkle", package: "Sparkle"),
            ],
            path: "Sources/AetherFlashApp"
        ),
    ]
)
