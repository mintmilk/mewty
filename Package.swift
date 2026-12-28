// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Mewty",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(name: "WispCore", targets: ["WispCore"]),
        .executable(name: "Mewty", targets: ["Mewty"]),
        .executable(name: "wisp-hook", targets: ["WispHook"]),
    ],
    dependencies: [
        .package(path: "Vendor/libghostty-spm"),
    ],
    targets: [
        .target(
            name: "WispCore",
            dependencies: [
                .product(name: "GhosttyTerminal", package: "libghostty-spm"),
                .product(name: "GhosttyKit", package: "libghostty-spm"),
            ],
            path: "Sources/WispCore"
        ),
        .executableTarget(
            name: "Mewty",
            dependencies: [
                "WispCore",
            ],
            path: "Sources/Wisp"
        ),
        .executableTarget(
            name: "WispHook",
            path: "Sources/WispHook"
        ),
        .testTarget(
            name: "WispTests",
            dependencies: [
                "WispCore",
            ],
            path: "Tests/WispTests"
        ),
    ],
    swiftLanguageModes: [.v6]
)
