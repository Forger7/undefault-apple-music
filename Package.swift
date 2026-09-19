// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "undefault-apple-music",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "undefault-apple-music", targets: ["UndefaultAppleMusic"])
    ],
    targets: [
        .executableTarget(name: "UndefaultAppleMusic", path: "Sources/UndefaultAppleMusic")
    ]
)
