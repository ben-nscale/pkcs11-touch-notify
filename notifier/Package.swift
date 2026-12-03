// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "pkcs11-touch-notifier",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(name: "pkcs11-touch-notifier")
    ]
)
