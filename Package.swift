// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Ferry",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "FerryApp", targets: ["FerryApp"]),
        .executable(name: "ferry", targets: ["ferry"]),
    ],
    targets: [
        .target(name: "FerryCore"),
        .executableTarget(name: "ferry", dependencies: ["FerryCore"]),
        .executableTarget(name: "FerryApp", dependencies: ["FerryCore"]),
        .testTarget(name: "FerryCoreTests", dependencies: ["FerryCore"]),
    ],
    swiftLanguageModes: [.v5]
)
