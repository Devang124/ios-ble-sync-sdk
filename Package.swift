// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "BLESyncSDK",
    platforms: [.iOS(.v15)],
    products: [
        .library(name: "BLESyncSDK", targets: ["BLESyncSDK"])
    ],
    targets: [
        .target(name: "BLESyncSDK"),
        .target(name: "BLESyncSimulator", dependencies: ["BLESyncSDK"]),
        .executableTarget(name: "BLESyncDemo", dependencies: ["BLESyncSDK", "BLESyncSimulator"]),
        .testTarget(name: "BLESyncSDKTests", dependencies: ["BLESyncSDK", "BLESyncSimulator"])
    ]
)
