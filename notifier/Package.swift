// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "pkcs11-touch-notifier",
    // 14 for the Testing framework the tests use.
    platforms: [.macOS(.v14)],
    targets: [
        // Works out who asked for the signature and what for. No UI, so it can be tested.
        .target(name: "TouchContext"),
        .executableTarget(name: "pkcs11-touch-notifier", dependencies: ["TouchContext"]),
        .testTarget(name: "TouchContextTests", dependencies: ["TouchContext"]),
    ]
)
