// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Wisp",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(name: "WispCore", targets: ["WispCore"]),
        .executable(name: "Wisp", targets: ["Wisp"]),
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
            name: "Wisp",
            dependencies: [
                "WispCore",
            ],
            path: "Sources/Wisp"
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
