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
        .executable(name: "mewty-hook", targets: ["MewtyHook"]),
    ],
    dependencies: [
        .package(path: "Vendor/libghostty-spm"),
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
        .executableTarget(
            name: "MewtyHook",
            path: "Sources/MewtyHook"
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
