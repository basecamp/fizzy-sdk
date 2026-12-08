// swift-tools-version: 6.0
// The one-operation app the size budget measures (scripts/check-swift-size-budget).
// It links one service product, the way an app that imports only what it uses
// does, so its size is FizzySDKCore plus one service and the shared-model
// modules its models live in: the number that grows when a change drags a
// service's models into core.
//
// Depends on swift/ by path. The two directories' last components differ
// (SizeBudget, swift), so SwiftPM gives them distinct package identities.
import PackageDescription

let package = Package(
    name: "SwiftSizeBudget",
    platforms: [.iOS(.v17)],
    products: [
        .executable(name: "OneOperation", targets: ["OneOperation"]),
        // A second product so Xcode gives each target its own scheme.
        .executable(name: "NoSDK", targets: ["NoSDK"]),
    ],
    dependencies: [
        .package(name: "Fizzy", path: ".."),
    ],
    targets: [
        .executableTarget(
            name: "OneOperation",
            dependencies: [.product(name: "FizzyPins", package: "Fizzy")],
            path: "Sources/OneOperation"
        ),
        .executableTarget(name: "NoSDK", path: "Sources/NoSDK"),
    ]
)
