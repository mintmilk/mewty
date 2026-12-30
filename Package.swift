// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Mewty",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(name: "MewtyCore", targets: ["MewtyCore"]),
        .executable(name: "Mewty", targets: ["Mewty"]),
    ],
    dependencies: [
        .package(url: "https://github.com/mintmilk/libghostty-spm.git", from: "1.0.3"),
    ],
    targets: [
        .target(
            name: "MewtyCore",
            dependencies: [
                .product(name: "GhosttyTerminal", package: "libghostty-spm"),
                .product(name: "GhosttyKit", package: "libghostty-spm"),
            ],
            path: "Sources/MewtyCore"
        ),
        .executableTarget(
            name: "Mewty",
            dependencies: [
                "MewtyCore",
            ],
            path: "Sources/Mewty"
        ),
        .testTarget(
            name: "MewtyTests",
            dependencies: [
                "MewtyCore",
            ],
            path: "Tests/MewtyTests"
        ),
    ],
    swiftLanguageModes: [.v6]
)
