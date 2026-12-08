// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Fizzy",
    platforms: [
        .iOS(.v16),
        .macOS(.v12),
    ],
    products: [
        .library(name: "Fizzy", targets: ["Fizzy"]),
        // The request executor conformance suite, for an app's RequestExecutor:
        // ExecutorConformance.run(_:), framework-free.
        .library(name: "FizzyExecutorConformance", targets: ["FizzyExecutorConformance"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", from: "4.3.1"),
    ],
    targets: [
        .target(
            name: "Fizzy",
            dependencies: [
                .product(name: "Crypto", package: "swift-crypto"),
            ],
            path: "Sources/Fizzy",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .target(
            name: "FizzyExecutorConformance",
            dependencies: ["Fizzy"],
            path: "Sources/FizzyExecutorConformance",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .executableTarget(
            name: "FizzyGenerator",
            path: "Sources/FizzyGenerator",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "FizzyTests",
            dependencies: ["Fizzy", "FizzyExecutorConformance", "FizzyGenerator"],
            path: "Tests/FizzyTests",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        // The public surface as an app's test target sees it: no @testable
        // import, so a missing `public` fails to compile here.
        .testTarget(
            name: "FizzyPublicAPITests",
            dependencies: ["Fizzy"],
            path: "Tests/FizzyPublicAPITests",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ]
)
