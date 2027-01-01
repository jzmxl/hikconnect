// swift-tools-version:5.9
// Lets the streaming engine be tested without Xcode. The app compiles Core directly.
import PackageDescription

let package = Package(
    name: "Core",
    targets: [
        .target(name: "Core", path: "Core"),
        .testTarget(name: "CoreTests", dependencies: ["Core"], path: "CoreTests"),
    ]
)
